import AVFoundation
import Foundation
import PocketCastsDataModel
import PocketCastsUtils
import UIKit

/// Gets episodes ready before they're played: as soon as one finishes downloading, checks
/// whether its file has dynamically inserted ads (the podcast's own timed transcript is a
/// different length from it, or the generated one's audio doesn't fingerprint-match it), and
/// if so queues an on-device transcript, then places the show notes chapters on it, so both
/// are cached by the time the episode plays. When the podcast's transcript matches, the
/// chapters are placed on that; when the file is only missing the generated transcript's
/// pre-roll (and perhaps post-roll), on that transcript moved onto the file.
///
/// An episode with no transcript at all (neither the podcast's nor a generated one) isn't
/// transcribed on download, since the server may still generate one. It's transcribed on
/// device when it starts playing, if there's still none by then.
///
/// Work only happens while the app runs, which includes the background while audio plays.
/// The checks after a download also get the background time the system gives, but an
/// on-device transcription doesn't. An episode whose transcription is cut short is picked up
/// again when it plays.
final class LocalTranscriptPrefetcher: NSObject {
    static let shared = LocalTranscriptPrefetcher()

    private var isStarted = false
    /// The episode last checked when playback started, so resuming it doesn't check again.
    private var lastPlayedEpisodeUUID: String?

    func start() {
        guard !isStarted, LocalTranscripts.isSupported else { return }
        isStarted = true
        LocalTranscripts.loadIndex()
        NotificationCenter.default.addObserver(self, selector: #selector(episodeDownloaded(_:)), name: Constants.Notifications.episodeDownloaded, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(playbackStarted), name: Constants.Notifications.playbackStarted, object: nil)
    }

    @objc private func playbackStarted() {
        // Posted on the main queue.
        guard let episode = PlaybackManager.shared.currentEpisode,
              episode.uuid != lastPlayedEpisodeUUID else {
            return
        }
        lastPlayedEpisodeUUID = episode.uuid
        let episodeUUID = episode.uuid
        Task.detached(priority: .utility) {
            await Self.transcribeIfNoTranscript(episodeUUID: episodeUUID)
        }
    }

    /// Starts an on-device transcript of the episode that started playing, when it has no
    /// transcript at all. One with a transcript is handled where it's used: the player's
    /// chapters and the transcript view compare it with the file.
    private static func transcribeIfNoTranscript(episodeUUID: String) async {
        guard let episode = DataManager.shared.findBaseEpisode(uuid: episodeUUID),
              LocalTranscripts.localAudioURL(for: episode) != nil,
              LocalTranscripts.cachedTranscript(for: episode) == nil else {
            return
        }
        let transcriptManager = TranscriptManager(episodeUUID: episodeUUID, podcastUUID: episode.parentIdentifier())
        guard (try? await transcriptManager.loadTranscript()) == nil else { return }

        if case .transcribing = LocalTranscripts.onDeviceSource(for: episode) {
            log("\(episodeUUID) started playing with no transcript, transcribing it on device")
        }
    }

    @objc private func episodeDownloaded(_ notification: Notification) {
        guard let episodeUUID = notification.object as? String else { return }
        // A download often finishes in the background, where the app is suspended within
        // seconds: ask for the time to finish the placement check, which otherwise stops
        // partway with nothing saved, and has to run again when the episode plays.
        let backgroundTask = BackgroundTask(name: "Prepare \(episodeUUID)")
        Task.detached(priority: .utility) {
            await Self.prepare(episodeUUID: episodeUUID)
            backgroundTask.end()
        }
    }

    /// Background time from the system, ended once, by whichever comes first: the work
    /// finishing or the time running out.
    private final class BackgroundTask: @unchecked Sendable {
        private let lock = NSLock()
        private var identifier = UIBackgroundTaskIdentifier.invalid

        init(name: String) {
            let identifier = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
                LocalTranscriptPrefetcher.log("ran out of background time for \(name)")
                self?.end()
            }
            lock.withLock { self.identifier = identifier }
        }

        func end() {
            let identifier = lock.withLock {
                let identifier = self.identifier
                self.identifier = .invalid
                return identifier
            }
            guard identifier != .invalid else { return }
            UIApplication.shared.endBackgroundTask(identifier)
        }
    }

    private static func prepare(episodeUUID: String) async {
        // Only podcast episodes have a generated transcript to compare with.
        guard let episode = DataManager.shared.findEpisode(uuid: episodeUUID),
              let audioURL = LocalTranscripts.localAudioURL(for: episode) else {
            return
        }

        // The file's own length, which includes any inserted ads; the feed's doesn't.
        guard let duration = try? await AVURLAsset(url: audioURL).load(.duration).seconds,
              duration.isFinite, duration > 0 else {
            log("couldn't read the length of \(episodeUUID)'s file")
            return
        }

        // A new episode may not have a generated transcript yet; then the check happens when
        // it plays.
        guard let reference = await ChapterManager.loadAlignmentReference(for: episode) else {
            log("no timed transcript for \(episodeUUID) yet, leaving it until it plays")
            return
        }
        let referenceName = reference.kind == .podcast ? "the podcast's transcript" : "its generated transcript"

        // The generated transcript is made from the reference audio, so the fingerprint shows
        // whether the file lines up with it, as when chapters load. A file that's only missing
        // the reference's pre-roll (and perhaps post-roll) gets the transcript moved onto it
        // instead of a new one.
        var placement: FingerprintTimingManager.PlacementCheck?
        if reference.kind == .generated {
            placement = await FingerprintTimingManager.shared.placementCheck(for: episode)
            if LocalTranscripts.cachedTranscript(for: episode) == nil,
               let shift = await ChapterManager.missingPreRollShift(for: episode, placement: placement, audioDuration: duration) {
                log("\(episodeUUID) is its generated transcript's audio without the first \(Int(-shift))s, no on-device transcript needed")
                await precomputeChapters(episodeUUID: episodeUUID, duration: duration)
                return
            }
        }

        let outOfSync = reference.kind == .generated
            ? await ChapterManager.generatedTranscriptOutOfSync(for: episode, placement: placement, audioDuration: duration)
            : nil
        let needsMusic = LocalTranscripts.cachedTranscriptNeedsMusic(for: episode)
        let source = LocalTranscripts.source(replacing: reference.transcript, for: episode, audioDuration: duration, urgent: false, outOfSync: outOfSync) { succeeded in
            guard succeeded else { return }
            Task.detached(priority: .utility) {
                await precomputeChapters(episodeUUID: episodeUUID, duration: duration)
            }
        }

        switch source {
        case .server:
            log("\(episodeUUID) matches \(referenceName), no on-device transcript needed")
            // Topics placed on the podcast's transcript need no on-device one.
            if reference.kind == .podcast {
                await precomputeChapters(episodeUUID: episodeUUID, duration: duration)
            }
        case .transcribing:
            log("\(episodeUUID) has inserted ads, queued for on-device transcription")
        case .local:
            // When its music still needs detecting, that's queued and the chapters follow it.
            if !needsMusic {
                log("\(episodeUUID) already has an on-device transcript")
                await precomputeChapters(episodeUUID: episodeUUID, duration: duration)
            }
        }
    }

    /// Runs the chapter pipeline for the episode on a chapter manager of its own, which makes
    /// and caches the AI requests without touching what's playing. Skipped for the episode in
    /// the player, whose chapter manager loads (or reloads) the same chapters itself: running
    /// both repeats the placement check and the placing, and the requests are shared anyway.
    private static func precomputeChapters(episodeUUID: String, duration: TimeInterval) async {
        if await MainActor.run(body: { PlaybackManager.shared.isCurrentEpisode(uuid: episodeUUID) }) {
            log("\(episodeUUID) is in the player, leaving its chapters to the player")
            return
        }
        guard let episode = DataManager.shared.findEpisode(uuid: episodeUUID) else { return }
        log("precomputing chapters for \(episodeUUID)")
        await ChapterManager().precomputeLLMChapters(for: episode, duration: duration)
    }

    private static func log(_ message: String) {
        FileLog.shared.addMessage("LocalTranscriptPrefetcher [debug]: \(message)")
    }
}
