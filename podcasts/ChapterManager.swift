import Foundation
import PocketCastsServer
import PocketCastsDataModel
import PocketCastsUtils
import CoreMedia

enum ChapterOrigin {
    case podcastIndex
    case nativeMedia
    case generated
    case showNotes
    case llmShowNotes
    /// Topics listed in the show notes without timestamps, placed on the generated
    /// transcript's timeline by the LLM.
    case llmTranscriptAligned
    /// Topics listed in the show notes without timestamps, placed by the LLM on an
    /// on-device transcript of the listener's own file, made because the generated
    /// transcript didn't match it (dynamic ads).
    case llmLocalTranscriptAligned
    /// Topics listed in the show notes without timestamps, placed by the LLM on the generated
    /// transcript moved onto the listener's file: the file is the reference audio without a
    /// pre-roll ad (and perhaps a post-roll), so every time in it is off by the same amount.
    case llmShiftedTranscriptAligned
    /// Topics listed in the show notes without timestamps, placed by the LLM on the
    /// podcast's own timed transcript, which matched the length of the listener's file.
    case llmPodcastTranscriptAligned
    /// Made by the LLM from a transcript alone, because the show notes don't list the
    /// episode's topics. Always on the playback timeline: the transcript is an on-device one,
    /// the podcast's own that matches the file, or the generated one moved onto the file.
    case llmTranscriptGenerated
    case unknown

    /// Whether start times are on the generated transcript's reference timeline, which the
    /// listener's different inserted ads can shift, so seeking should resolve the real
    /// position by fingerprinting.
    var usesReferenceTimeline: Bool {
        self == .generated || self == .llmTranscriptAligned
    }

    /// Whether the LLM made the chapters, from the show notes, a transcript, or both.
    var isFromLLM: Bool {
        isFromShowNotes || self == .llmTranscriptGenerated
    }

    /// Whether the chapters came from the LLM reading the show notes.
    var isFromShowNotes: Bool {
        self == .llmShowNotes || isFromShowNotesTopics
    }

    /// Whether the chapters are show notes topics the LLM placed on a transcript, rather
    /// than timestamps written in the show notes.
    var isFromShowNotesTopics: Bool {
        self == .llmTranscriptAligned || self == .llmLocalTranscriptAligned || self == .llmShiftedTranscriptAligned || self == .llmPodcastTranscriptAligned
    }

    /// The transcript topics were placed on, for the LLM debug log.
    var transcriptDescription: String {
        switch self {
        case .llmLocalTranscriptAligned: "on-device"
        case .llmShiftedTranscriptAligned: "shifted server-generated"
        case .llmPodcastTranscriptAligned: "podcast's own"
        default: "server-generated"
        }
    }

    var analyticsDescription: String {
        switch self {
        case .generated:
            "generated"
        case .nativeMedia:
            "native_media"
        case .showNotes:
            "show_notes"
        case .llmShowNotes:
            "llm_show_notes"
        case .llmTranscriptAligned:
            "llm_transcript_aligned"
        case .llmLocalTranscriptAligned:
            "llm_local_transcript_aligned"
        case .llmShiftedTranscriptAligned:
            "llm_shifted_transcript_aligned"
        case .llmPodcastTranscriptAligned:
            "llm_podcast_transcript_aligned"
        case .llmTranscriptGenerated:
            "llm_transcript_generated"
        case .podcastIndex:
            "podcast_index"
        case .unknown:
            "unknown"
        }
    }
}

/// `@unchecked Sendable` because it already crosses threads: chapters load in a detached task,
/// and the on-device transcriber's completion reloads them.
class ChapterManager: @unchecked Sendable {
    private var chapterParser = PodcastChapterParser()
    private var showInfoCoordinator: ShowInfoCoordinating
    private var chapters = [ChapterInfo]() {
        didSet {
            visibleChapters = chapters.filter { !$0.isHidden }
        }
    }
    private var visibleChapters = [ChapterInfo]()

    private var lastEpisodeUuid = ""
    /// Whether this instance is making chapters ahead of playback, not for the player.
    private var isPrecomputing = false

    var currentChapters = Chapters()

    var chaptersOrigin: ChapterOrigin = .unknown

    var chaptersFromShowNotes: Bool {
        chaptersOrigin.isFromShowNotes
    }

    private var playableChapters: [ChapterInfo] {
        visibleChapters.filter { $0.isPlayable() }
    }

    init(
        chapterParser: PodcastChapterParser = PodcastChapterParser(),
        showInfoCoordinator: ShowInfoCoordinating = ShowInfoCoordinator.shared) {
        self.chapterParser = chapterParser
        self.showInfoCoordinator = showInfoCoordinator
    }

    func visibleChapterCount() -> Int {
        visibleChapters.count
    }

    #if !os(watchOS) && !os(tvOS) && !APPCLIP
    /// The visible chapters as headings for an on-device transcript, which is on the playback
    /// timeline. Empty when the chapters are on a reference timeline instead, since their
    /// times wouldn't line up with the transcript's.
    func chapterBreaksOnPlaybackTimeline() -> [LocalTranscripts.ChapterBreak] {
        guard !chaptersOrigin.usesReferenceTimeline else { return [] }
        return visibleChapters
            .filter { !$0.title.isEmpty }
            .map { LocalTranscripts.ChapterBreak(time: $0.startTime.seconds, title: $0.title) }
    }
    #endif

    func playableChapterCount() -> Int {
        playableChapters.count
    }

    func haveTriedToParseChaptersFor(episodeUuid: String?) -> Bool {
        lastEpisodeUuid == episodeUuid
    }

    func previousVisibleChapter() -> ChapterInfo? {
        guard let visibleChapter = currentChapters.visibleChapter else {
            return nil
        }
        let previousChapter: ChapterInfo?

        if let index = visibleChapters.firstIndex(of: visibleChapter) {
            previousChapter = visibleChapters.enumerated().filter { $0.offset < index && $0.element.isPlayable() }.map { $0.element }.last
        } else {
            previousChapter = nil
        }
        return previousChapter
    }

    func nextVisiblePlayableChapter() -> ChapterInfo? {
        guard let visibleChapter = currentChapters.visibleChapter else {
            return nil
        }
        let nextChapter: ChapterInfo?

        if let index = visibleChapters.firstIndex(of: visibleChapter) {
            nextChapter = visibleChapters.enumerated().first { $0.offset > index && $0.element.isPlayable() }.map { $0.element }
        } else {
            nextChapter = nil
        }
        return nextChapter
    }

    var lastChapter: ChapterInfo? {
        visibleChapters.last
    }

    func chapterAt(index: Int) -> ChapterInfo? {
        visibleChapters[safe: index]
    }

    func playableChapterAt(index: Int) -> ChapterInfo? {
        visibleChapters.filter({ $0.isPlayable() })[safe: index]
    }

    func index(for chapter: Chapters) -> Int? {
        guard let visibleChapter = chapter.visibleChapter else {
            return nil
        }

        return playableChapters.firstIndex(of: visibleChapter)
    }

    @discardableResult
    func updateCurrentChapter(time: TimeInterval) -> Bool {
        if chapters.isEmpty { return false }

        let chapters = chaptersForTime(time)
        let hasChanged = currentChapters != chapters

        if hasChanged {
            currentChapters = chapters
        }

        return hasChanged
    }

    func parseChapters(episode: BaseEpisode, duration: TimeInterval) {
        Task.detached { [weak self] in
            await self?.parseChapters(episode: episode, duration: duration)
        }
    }

    func parseChapters(episode: BaseEpisode, duration: TimeInterval) async {
        // store the last episode uuid we were asked to check chapters for, we use that below in case this method is called multiple times to not return old results
        await MainActor.run {
            lastEpisodeUuid = episode.uuid
        }

        // Clear the previous episode's origin up front: the loads below are async, and
        // until one of the branches sets a new value anything reading the origin (the
        // fingerprint seek gate, the header warning) would answer for the old episode.
        await MainActor.run {
            chaptersOrigin = .unknown
        }

        let (chapters, origin) = await parseLocalAndRemoteChapters(for: episode, duration: duration)

        await MainActor.run {
            guard lastEpisodeUuid == episode.uuid else { return }

            if let origin {
                chaptersOrigin = origin
            }
            handleChaptersLoaded(chapters, for: episode)
        }
    }

    private func parseLocalAndRemoteChapters(for episode: BaseEpisode, duration: TimeInterval) async -> (chapters: [ChapterInfo], origin: ChapterOrigin?) {
        // Parse chapters from the file and request external chapters
        async let fileChaptersAsync = loadChapters(for: episode, duration: duration)

        async let (podloveChaptersAsync, podcastIndexChaptersAsync, generatedChaptersAsync) = await
        showInfoCoordinator.loadChapters(podcastUuid: episode.parentIdentifier(), episodeUuid: episode.uuid)

        do {
            let (fileChapters, podloveChapters, podcastIndexChapters, generatedChapters) = try await (fileChaptersAsync, podloveChaptersAsync, podcastIndexChaptersAsync, generatedChaptersAsync)

            // Prioritize embedded chapters, given for some shows it will take
            // into account dynamic ads
            if !fileChapters.isEmpty {
                FileLog.shared.addMessage("ChapterManager: using file chapters")
                return (fileChapters, .nativeMedia)
            }

            let (explicitChapters, explicitOrigin) = parseExplicitChapters(podlove: podloveChapters, podcastIndex: podcastIndexChapters, duration: duration)
            if let explicitChapters, !explicitChapters.isEmpty {
                FileLog.shared.addMessage("ChapterManager: using explicit chapters")
                return (explicitChapters, explicitOrigin)
            }

            if let llmChapters = await loadLLMChaptersLogged(for: episode, duration: duration, generatedChapters: generatedChapters), !llmChapters.chapters.isEmpty {
                // The creator's own show notes text takes priority over server-generated
                // chapters, since it's a first-party source rather than an inference.
                FileLog.shared.addMessage("ChapterManager: using LLM chapters from show notes (\(llmChapters.origin.analyticsDescription))")
                return (llmChapters.chapters, llmChapters.origin)
            }

            if let generatedChapters {
                let parsedGeneratedChapters = chapterParser.parseGeneratedChapters(generatedChapters, episodeDuration: duration)
                if !parsedGeneratedChapters.isEmpty {
                    FileLog.shared.addMessage("ChapterManager: using server-generated chapters")
                    return (parsedGeneratedChapters, .generated)
                }
            }

            FileLog.shared.addMessage("ChapterManager: failed. Displaying no chapters.")
            return ([], .unknown)
        } catch {
            let chapters = await fileChaptersAsync
            FileLog.shared.addMessage("ChapterManager: using file chapters because there was an error retrieving external sources")
            return (chapters, chapters.isEmpty ? .unknown : .nativeMedia)
        }
    }

    private typealias LLMChapters = (chapters: [ChapterInfo], origin: ChapterOrigin)

    /// Wraps `loadLLMChapters` so every way it can come back empty (no show notes,
    /// a thrown error, or a zero-chapter extraction) leaves a trace in the log —
    /// otherwise falling back to server-generated chapters looks identical to a bug.
    private func loadLLMChaptersLogged(for episode: BaseEpisode, duration: TimeInterval, generatedChapters: [GeneratedChapter]?) async -> LLMChapters? {
        #if !os(watchOS) && !os(tvOS) && !APPCLIP
        do {
            let chapters = try await loadLLMChapters(for: episode, duration: duration, generatedChapters: generatedChapters)
            if chapters == nil {
                FileLog.shared.addMessage("ChapterManager: no LLM chapters for \(episode.uuid)")
            }
            return chapters
        } catch {
            FileLog.shared.addMessage("ChapterManager: LLM chapter extraction threw - \(error.localizedDescription)")
            return nil
        }
        #else
        // LLM extraction is only compiled into the main app.
        return nil
        #endif
    }

    #if !os(watchOS) && !os(tvOS) && !APPCLIP
    /// Makes the AI chapter requests for an episode ahead of playback, so they're cached when
    /// it plays. Follows `parseLocalAndRemoteChapters`: chapters in the file or provided by the
    /// creator win over AI ones, so then nothing is requested. The result isn't shown.
    ///
    /// Call it on a chapter manager of its own, not the player's: it sets this instance's
    /// state as it goes.
    func precomputeLLMChapters(for episode: BaseEpisode, duration: TimeInterval) async {
        let started = Date()
        isPrecomputing = true
        let remote: (podlove: [Episode.Metadata.EpisodeChapter]?, podcastIndex: [PodcastIndexChapter]?, generated: [GeneratedChapter]?)
        do {
            remote = try await showInfoCoordinator.loadChapters(podcastUuid: episode.parentIdentifier(), episodeUuid: episode.uuid)
        } catch {
            FileLog.shared.addMessage("ChapterManager [debug]: couldn't load chapters to precompute for \(episode.uuid) - \(error.localizedDescription)")
            return
        }

        if !(await loadChapters(for: episode, duration: duration)).isEmpty {
            FileLog.shared.addMessage("ChapterManager [debug]: \(episode.uuid) has chapters in its file, nothing to precompute")
            return
        }
        if let explicit = parseExplicitChapters(podlove: remote.podlove, podcastIndex: remote.podcastIndex, duration: duration).chapters, !explicit.isEmpty {
            FileLog.shared.addMessage("ChapterManager [debug]: \(episode.uuid) has creator chapters, nothing to precompute")
            return
        }

        let llmChapters = await loadLLMChaptersLogged(for: episode, duration: duration, generatedChapters: remote.generated)
        let outcome = llmChapters.map { "\($0.chapters.count) chapters (\($0.origin.analyticsDescription))" } ?? "no AI chapters"
        FileLog.shared.addMessage("ChapterManager [debug]: precomputed \(outcome) for \(episode.uuid) in \(Int(Date().timeIntervalSince(started)))s")
    }

    /// Timestamped chapters from the show notes when there are any. Otherwise, when the
    /// show notes list the episode's topics, the topics placed on a timed transcript (the
    /// podcast's own, or the generated one when the server generated chapters for it). When
    /// they don't, or the topics can't be placed on a transcript of the file's own timeline,
    /// chapters made from that transcript alone.
    private func loadLLMChapters(for episode: BaseEpisode, duration: TimeInterval, generatedChapters: [GeneratedChapter]?) async throws -> LLMChapters? {
        let podcastUuid = episode.parentIdentifier()
        let showNotes = (try? await showInfoCoordinator.loadShowNotes(podcastUuid: podcastUuid, episodeUuid: episode.uuid)) ?? ""
        guard !showNotes.isEmpty, showNotes != CacheServerHandler.noShowNotesMessage else {
            FileLog.shared.addMessage("ChapterManager: no usable show notes for \(episode.uuid)")
            return await transcriptChapters(for: episode, duration: duration)
        }

        let extraction = await LLMChapterService.shared.extractChapters(
            episodeUUID: episode.uuid,
            showNotes: showNotes,
            episodeTitle: episode.title,
            duration: duration
        )
        if !extraction.chapters.isEmpty {
            if let realigned = await realignShowNotesChapters(extraction.chapters, for: episode, duration: duration) {
                return realigned
            }
            return (extraction.chapters, .llmShowNotes)
        }

        guard extraction.topics.count >= LLMChapterService.minimumTopicCount else {
            FileLog.shared.addMessage("ChapterManager [debug]: show notes of \(episode.uuid) have no timestamps and \(extraction.topics.count) topics (need \(LLMChapterService.minimumTopicCount)), making chapters from the transcript")
            return await transcriptChapters(for: episode, duration: duration)
        }

        // The generated transcript only replaces generated chapters: their existence means the
        // server has a transcript on the same reference timeline, and that AI chapters weren't
        // turned off. The podcast's own transcript needs AI chapters to be on.
        let hasGeneratedChapters = !(generatedChapters ?? []).isEmpty
        let transcript: TranscriptModel
        let origin: ChapterOrigin
        var insertedAdDuration: TimeInterval?
        var placement: FingerprintTimingManager.PlacementCheck?
        if let reference = await Self.loadAlignmentReference(for: episode, includePodcasts: !Settings.disableAiChapters, includeGenerated: hasGeneratedChapters, showInfoCoordinator: showInfoCoordinator) {
            guard let alignment = await transcriptForAlignment(reference, episode: episode, duration: duration) else {
                return nil
            }
            transcript = alignment.transcript
            origin = alignment.origin
            insertedAdDuration = alignment.insertedAdDuration
            // On the generated transcript, it shows which of its ads are only in the server's
            // audio, which the file doesn't have.
            placement = origin == .llmTranscriptAligned ? alignment.placement : nil
        } else if let onDeviceTranscript = await onDeviceTranscriptWithoutServerOne(for: episode, duration: duration) {
            transcript = onDeviceTranscript
            origin = .llmLocalTranscriptAligned
        } else {
            FileLog.shared.addMessage("ChapterManager [debug]: no timed transcript to align \(extraction.topics.count) show notes topics against (generated chapters: \(generatedChapters?.count ?? 0))")
            return nil
        }
        let aligned = await LLMChapterService.shared.alignTopics(
            episodeUUID: episode.uuid,
            topics: extraction.topics,
            topicsInOrder: extraction.topicsInOrder,
            transcript: transcript,
            transcriptSource: origin.transcriptDescription,
            insertedAdDuration: insertedAdDuration,
            placement: placement,
            episodeTitle: episode.title,
            duration: duration
        )
        guard aligned.isEmpty else { return (aligned, origin) }

        // The topics couldn't be placed (the show notes may describe a different cut of the
        // episode), which would also lose the ads found with them. On a transcript of the file's
        // own timeline, chapters made from the transcript alone still mark the ads. On the
        // generated transcript, the server's chapters are made from it already.
        let audioDuration = duration > 0 ? duration : episode.duration
        guard origin != .llmTranscriptAligned, !Settings.disableAiChapters, audioDuration >= LLMChapterService.minimumGenerationDuration else {
            return nil
        }
        FileLog.shared.addMessage("ChapterManager [debug]: couldn't place the show notes topics of \(episode.uuid), making chapters from the \(origin.transcriptDescription) transcript instead")
        let generated = await LLMChapterService.shared.generateChapters(
            episodeUUID: episode.uuid,
            transcript: transcript,
            transcriptSource: origin.transcriptDescription,
            episodeTitle: episode.title,
            duration: duration
        )
        return generated.isEmpty ? nil : (generated, .llmTranscriptGenerated)
    }

    /// Chapters made from the episode's transcript alone, for show notes that don't list its
    /// topics. Only from a transcript on the file's timeline: the podcast's own that matches
    /// the file, or an on-device one (also made when the episode has no transcript at all).
    /// When there's only the generated transcript and it matches, the server's generated
    /// chapters are already made from it. While an on-device transcript is being made, there
    /// are none, and the chapters reload once it's ready.
    private func transcriptChapters(for episode: BaseEpisode, duration: TimeInterval) async -> LLMChapters? {
        guard !Settings.disableAiChapters else { return nil }
        let audioDuration = duration > 0 ? duration : episode.duration
        guard audioDuration >= LLMChapterService.minimumGenerationDuration else {
            FileLog.shared.addMessage("ChapterManager [debug]: \(episode.uuid) is too short to make chapters from its transcript (\(Int(audioDuration))s)")
            return nil
        }

        let transcript: TranscriptModel
        let origin: ChapterOrigin
        if let reference = await Self.loadAlignmentReference(for: episode, showInfoCoordinator: showInfoCoordinator) {
            guard let alignment = await transcriptForAlignment(reference, episode: episode, duration: duration),
                  alignment.origin != .llmTranscriptAligned else {
                FileLog.shared.addMessage("ChapterManager [debug]: no transcript on the timeline of \(episode.uuid)'s file to make chapters from")
                return nil
            }
            transcript = alignment.transcript
            origin = alignment.origin
        } else if let onDeviceTranscript = await onDeviceTranscriptWithoutServerOne(for: episode, duration: duration) {
            transcript = onDeviceTranscript
            origin = .llmLocalTranscriptAligned
        } else {
            FileLog.shared.addMessage("ChapterManager [debug]: no timed transcript of \(episode.uuid) to make chapters from")
            return nil
        }

        let chapters = await LLMChapterService.shared.generateChapters(
            episodeUUID: episode.uuid,
            transcript: transcript,
            transcriptSource: origin.transcriptDescription,
            episodeTitle: episode.title,
            duration: duration
        )
        return chapters.isEmpty ? nil : (chapters, .llmTranscriptGenerated)
    }

    /// Show notes timestamps are for the episode without dynamically inserted ads. When the
    /// listener's file has them (the reference transcript is a different length from it),
    /// every timestamp after an inserted ad is early, and the ads aren't chapters. Then the
    /// chapters are placed again on an on-device transcript of the file, or on the generated
    /// transcript moved onto the file when it only lacks a pre-roll and post-roll, by title with the
    /// timestamps as hints, which also finds the ads.
    ///
    /// When the file matches the podcast's own timed transcript, the timestamps are right, but
    /// the ads built into the episode aren't chapters either: they're found in that transcript
    /// and added, leaving the show notes chapters where they are.
    ///
    /// When the episode has no transcript at all, there's nothing to compare the file with, so
    /// the chapters are placed on an on-device transcript of the file the same way, which
    /// finds the ads whether or not any were inserted. The episode being played gets one
    /// started when there isn't one yet.
    ///
    /// Returns nil to keep the show notes timestamps as they are: when the file matches the
    /// generated transcript, when there's no timed transcript to compare with or place them
    /// on, or while the on-device transcript is being made (the chapters reload once it's
    /// ready).
    private func realignShowNotesChapters(_ chapters: [ChapterInfo], for episode: BaseEpisode, duration: TimeInterval) async -> LLMChapters? {
        guard let reference = await Self.loadAlignmentReference(for: episode, showInfoCoordinator: showInfoCoordinator) else {
            guard let onDeviceTranscript = await onDeviceTranscriptWithoutServerOne(for: episode, duration: duration) else {
                FileLog.shared.addMessage("ChapterManager [debug]: no timed transcript to check \(episode.uuid)'s show notes timestamps for inserted ads yet")
                return nil
            }
            return await placeShowNotesChapters(chapters, transcript: onDeviceTranscript, origin: .llmLocalTranscriptAligned, insertedAdDuration: nil, for: episode, duration: duration)
        }

        guard let alignment = await transcriptForAlignment(reference, episode: episode, duration: duration) else {
            return nil
        }
        let (transcript, origin) = (alignment.transcript, alignment.origin)

        if origin == .llmPodcastTranscriptAligned {
            guard !Settings.disableAiChapters else { return nil }
            FileLog.shared.addMessage("ChapterManager [debug]: finding the ads in the podcast's transcript of \(episode.uuid) to add to its \(chapters.count) show notes chapters")
            let withAds = await LLMChapterService.shared.addAds(
                to: chapters,
                episodeUUID: episode.uuid,
                transcript: transcript,
                transcriptSource: origin.transcriptDescription,
                episodeTitle: episode.title,
                duration: duration
            )
            return (withAds, .llmShowNotes)
        }

        guard origin == .llmLocalTranscriptAligned || origin == .llmShiftedTranscriptAligned else { return nil }
        return await placeShowNotesChapters(chapters, transcript: transcript, origin: origin, insertedAdDuration: alignment.insertedAdDuration, for: episode, duration: duration)
    }

    /// Places the show notes chapters on a transcript on the file's timeline (an on-device one,
    /// or the generated one moved onto the file), by title with their timestamps as hints,
    /// finding the ads as it goes.
    private func placeShowNotesChapters(_ chapters: [ChapterInfo], transcript: TranscriptModel, origin: ChapterOrigin, insertedAdDuration: TimeInterval?, for episode: BaseEpisode, duration: TimeInterval) async -> LLMChapters? {
        guard chapters.count >= LLMChapterService.minimumTopicCount else { return nil }

        FileLog.shared.addMessage("ChapterManager [debug]: placing \(chapters.count) show notes chapters on the \(origin.transcriptDescription) transcript of \(episode.uuid)")
        let aligned = await LLMChapterService.shared.alignTopics(
            episodeUUID: episode.uuid,
            topics: chapters.map(\.title),
            topicHints: chapters.map(\.startTime.seconds),
            transcript: transcript,
            transcriptSource: origin.transcriptDescription,
            insertedAdDuration: insertedAdDuration,
            episodeTitle: episode.title,
            duration: duration
        )
        return aligned.isEmpty ? nil : (aligned, origin)
    }

    /// A timed transcript of the episode to place show notes topics on, or to compare with
    /// the file's length to find inserted ads.
    struct AlignmentReference {
        enum Kind {
            /// The podcast's own, from its feed: cued against the publisher's audio, usually
            /// before any ads were inserted.
            case podcast
            /// Generated by Pocket Casts from the server's copy of the audio, which can have
            /// inserted ads of its own, different from the listener's.
            case generated
        }

        let transcript: TranscriptModel
        let kind: Kind
    }

    /// The podcast's own timed transcript, which is the one the transcript view shows, or
    /// else the Pocket Casts generated one. Either is cued against audio whose inserted ads
    /// can differ from the listener's file (see `LocalTranscripts`).
    static func loadAlignmentReference(for episode: BaseEpisode,
                                       includePodcasts: Bool = true,
                                       includeGenerated: Bool = true,
                                       showInfoCoordinator: ShowInfoCoordinating = ShowInfoCoordinator.shared) async -> AlignmentReference? {
        let podcastUuid = episode.parentIdentifier()

        if includePodcasts {
            let manager = TranscriptManager(episodeUUID: episode.uuid, podcastUUID: podcastUuid, showCoordinator: showInfoCoordinator)
            if let transcript = try? await manager.loadTranscript(),
               !manager.isDisplayingGeneratedTranscript,
               !transcript.cues.isEmpty {
                return AlignmentReference(transcript: transcript, kind: .podcast)
            }
        }

        guard includeGenerated,
              let transcriptText = try? await showInfoCoordinator.loadGeneratedTranscriptText(podcastUuid: podcastUuid, episodeUuid: episode.uuid),
              let transcript = TranscriptModel.makeModel(from: transcriptText, format: .vtt),
              !transcript.cues.isEmpty else {
            return nil
        }
        return AlignmentReference(transcript: transcript, kind: .generated)
    }

    /// The transcript to place show notes topics on, and the origin of chapters placed on it.
    /// The reference transcript is cued against audio whose inserted ads can differ from the
    /// listener's file. For a generated transcript, a fingerprint placement check of the
    /// file against the reference audio shows whether they do; otherwise, or when that
    /// can't tell, a file of a different length is taken to have different ads. When they
    /// differ, the reference's times drift from the file. Then an on-device transcript of the
    /// file is used instead, once one exists, and until then a transcription starts in the
    /// background that reloads the chapters when it finishes. Except when the file is the
    /// reference audio without a pre-roll ad, and perhaps a post-roll (see
    /// `missingPreRollShift`): then the generated
    /// transcript is moved onto the file, with no on-device transcript needed. Meanwhile:
    /// - A generated transcript is used as it is: seeking maps its times onto the file by
    ///   fingerprinting.
    /// - A podcast's transcript can't be mapped, so this returns nil and there are no AI
    ///   chapters until the on-device transcript is ready.
    /// `insertedAdDuration` is how much more inserted ad time the file has than the reference,
    /// when the transcript is an on-device one of a file longer than it: a lower bound on the
    /// file's inserted ads, since the reference's audio can have some too. `placement` is the
    /// fingerprint placement check, for a generated transcript when it could be made.
    private func transcriptForAlignment(_ reference: AlignmentReference, episode: BaseEpisode, duration: TimeInterval) async -> (transcript: TranscriptModel, origin: ChapterOrigin, insertedAdDuration: TimeInterval?, placement: FingerprintTimingManager.PlacementCheck?)? {
        let audioDuration = duration > 0 ? duration : episode.duration
        let referenceName = reference.kind == .podcast ? "podcast's transcript" : "generated transcript"

        // The generated transcript was made from the reference audio, so the fingerprint
        // shows whether it lines up with the file, which durations can't when ads in
        // different places balance out. Without a verdict, durations decide.
        var placement: FingerprintTimingManager.PlacementCheck?
        if reference.kind == .generated {
            await logTimelineComparison(reference.transcript, episode: episode, duration: duration)
            placement = await FingerprintTimingManager.shared.placementCheck(for: episode)
        }

        if reference.kind == .podcast,
           !LocalTranscripts.isOutOfSync(serverTranscript: reference.transcript, audioDuration: audioDuration) {
            FileLog.shared.addMessage("ChapterManager [debug]: podcast's transcript matches the audio of \(episode.uuid), using it")
            return (reference.transcript, .llmPodcastTranscriptAligned, nil, nil)
        }

        // An on-device transcript, once there is one, is still preferred: it has the music.
        if reference.kind == .generated,
           LocalTranscripts.cachedTranscript(for: episode) == nil,
           let shift = await Self.missingPreRollShift(for: episode, placement: placement, audioDuration: audioDuration) {
            let referenceDuration = await FingerprintTimingManager.shared.referenceAudioDuration(for: episode) ?? 0
            let missingAtEnd = max(0, referenceDuration + shift - audioDuration)
            FileLog.shared.addMessage("ChapterManager [debug]: \(episode.uuid)'s file is the reference audio without its first \(Self.seconds(-shift)) and its last \(Self.seconds(missingAtEnd)), moving the generated transcript onto it instead of transcribing on device")
            return (Self.shifted(reference.transcript, by: shift, audioDuration: audioDuration), .llmShiftedTranscriptAligned, nil, nil)
        }

        let outOfSync = reference.kind == .generated
            ? await Self.generatedTranscriptOutOfSync(for: episode, placement: placement, audioDuration: audioDuration)
            : nil
        let source = LocalTranscripts.source(replacing: reference.transcript, for: episode, audioDuration: audioDuration, outOfSync: outOfSync, completion: reloadWhenTranscribed(episode, duration: audioDuration))

        switch source {
        case .local(let localTranscript):
            FileLog.shared.addMessage("ChapterManager [debug]: \(referenceName) doesn't match the audio, using the on-device transcript for \(episode.uuid)")
            let insertedAdDuration = placement?.isMisplaced == true
                ? placement?.insertedAdDuration
                : LocalTranscripts.insertedAdDuration(serverTranscript: reference.transcript, audioDuration: audioDuration)
            return (localTranscript, .llmLocalTranscriptAligned, insertedAdDuration, placement)
        case .server, .transcribing:
            if case .transcribing = source {
                FileLog.shared.addMessage("ChapterManager [debug]: \(referenceName) doesn't match the audio, transcribing \(episode.uuid) on device")
            }
            guard reference.kind == .generated else {
                FileLog.shared.addMessage("ChapterManager [debug]: no transcript on the timeline of \(episode.uuid)'s file to place topics on yet")
                return nil
            }
            return (reference.transcript, .llmTranscriptAligned, nil, placement)
        }
    }

    /// Logs the listener's file duration next to the reference audio's and the generated
    /// transcript's end, to measure how closely the reference audio's length matches the file
    /// when no ads were inserted: the outro the transcript doesn't cover makes its end a noisy
    /// stand-in. Fetches the reference fingerprint when it isn't on disk yet.
    private func logTimelineComparison(_ transcript: TranscriptModel, episode: BaseEpisode, duration: TimeInterval) async {
        let audioDuration = duration > 0 ? duration : episode.duration
        let durationSource = duration > 0 ? "loaded audio" : "feed"
        let transcriptEnd = transcript.cues.map(\.endTime).max() ?? 0
        let referenceDuration = await FingerprintTimingManager.shared.referenceAudioDuration(for: episode)
        let referenceComparison = referenceDuration.map { "reference audio \(Self.seconds($0)), file − reference \(Self.seconds(audioDuration - $0))" } ?? "no reference fingerprint"
        FileLog.shared.addMessage("ChapterManager [debug]: timeline of \(episode.uuid): file \(Self.seconds(audioDuration)) (from \(durationSource)), \(referenceComparison), transcript ends \(Self.seconds(transcriptEnd)), file − transcript end \(Self.seconds(audioDuration - transcriptEnd))")
    }

    private static func seconds(_ value: TimeInterval) -> String {
        String(format: "%.1fs", value)
    }

    /// Whether the generated transcript is off from `episode`'s file: the placement check's
    /// verdict when it has one, or else whether the file's length differs from the reference
    /// audio's by more than the check's tolerance. Without inserted ads they're within about a
    /// second, so that's far closer than the transcript's end, which can stop well short of an
    /// untranscribed outro. Nil when neither is known: the transcript's end decides.
    static func generatedTranscriptOutOfSync(for episode: BaseEpisode, placement: FingerprintTimingManager.PlacementCheck?, audioDuration: TimeInterval) async -> Bool? {
        if let verdict = placement?.isMisplaced {
            return verdict
        }
        guard audioDuration > 0,
              let referenceDuration = await FingerprintTimingManager.shared.referenceAudioDuration(for: episode) else {
            return nil
        }
        let outOfSync = abs(audioDuration - referenceDuration) > FingerprintConstants.placementOffsetToleranceSeconds
        FileLog.shared.addMessage("ChapterManager [debug]: no placement verdict for \(episode.uuid), its file is \(seconds(audioDuration - referenceDuration)) from the reference audio's length, so the generated transcript \(outOfSync ? "doesn't match" : "matches")")
        return outOfSync
    }

    /// How far to move the generated transcript's times to put it on the timeline of
    /// `episode`'s file, when the file is the reference audio without a pre-roll ad, and
    /// perhaps without a post-roll too: every matched probe of the placement check is behind
    /// by the same amount, so nothing differs between the first probe and the last. The file
    /// is shorter than the reference by at least that much; any more is missing after the
    /// last probe, as long as the reference has that much audio after it. Negative. Nil
    /// otherwise.
    ///
    /// Only for a file without audio the reference has: one with an inserted ad the reference
    /// lacks has audio the transcript doesn't cover, which an on-device transcript finds as an
    /// ad. The probes can't tell where before the first one, or after the last, the difference
    /// is, so it's taken to be a pre-roll and a post-roll, the usual places for them.
    static func missingPreRollShift(for episode: BaseEpisode, placement: FingerprintTimingManager.PlacementCheck?, audioDuration: TimeInterval) async -> TimeInterval? {
        let tolerance = FingerprintConstants.placementOffsetToleranceSeconds
        guard let placement, let offset = placement.constantOffset, offset < 0,
              let lastProbeEnd = placement.lastMatchedReferenceEnd,
              let referenceDuration = await FingerprintTimingManager.shared.referenceAudioDuration(for: episode) else {
            return nil
        }
        // What the file lacks at its end, beyond the pre-roll.
        let missingAtEnd = referenceDuration + offset - audioDuration
        guard missingAtEnd >= -tolerance, missingAtEnd <= referenceDuration - lastProbeEnd + tolerance else {
            return nil
        }
        return offset
    }

    /// How far before the file's start, or after its end, a moved cue may begin and still be
    /// kept: about the fingerprint's accuracy. A cue beyond that is from the pre-roll or
    /// post-roll the file doesn't have.
    private static let shiftedCueSlack: TimeInterval = 2

    /// `transcript` with every cue moved by `offset`, dropping the ones that then start before
    /// the file does or after it ends (`audioDuration`). A generated transcript has no music
    /// markers to move.
    static func shifted(_ transcript: TranscriptModel, by offset: TimeInterval, audioDuration: TimeInterval) -> TranscriptModel {
        let cues = transcript.cues.compactMap { cue -> TranscriptCue? in
            let start = cue.startTime + offset
            guard start >= -shiftedCueSlack, start <= audioDuration - shiftedCueSlack else { return nil }
            let end = min(max(0, cue.endTime + offset), audioDuration)
            return TranscriptCue(startTime: max(0, start), endTime: end, characterRange: cue.characterRange)
        }
        return TranscriptModel(attributedText: transcript.attributedText, cues: cues, type: transcript.type, hasJavascript: transcript.hasJavascript)
    }

    /// An on-device transcript to make the chapters from, when the episode has no transcript
    /// at all: neither the podcast's nor a generated one. Starts one when there isn't one yet,
    /// and the chapters reload once it's ready. Only for the episode being played, never when
    /// precomputing: the server may still generate a transcript.
    private func onDeviceTranscriptWithoutServerOne(for episode: BaseEpisode, duration: TimeInterval) async -> TranscriptModel? {
        guard !isPrecomputing, !Settings.disableAiChapters, LocalTranscripts.isSupported else { return nil }
        // Any transcript the transcript view would show, timed or not.
        let transcriptManager = TranscriptManager(episodeUUID: episode.uuid, podcastUUID: episode.parentIdentifier(), showCoordinator: showInfoCoordinator)
        guard (try? await transcriptManager.loadTranscript()) == nil else { return nil }

        let audioDuration = duration > 0 ? duration : episode.duration
        switch LocalTranscripts.onDeviceSource(for: episode, completion: reloadWhenTranscribed(episode, duration: audioDuration)) {
        case .local(let transcript):
            FileLog.shared.addMessage("ChapterManager [debug]: \(episode.uuid) has no transcript, using its on-device one")
            return transcript
        case .transcribing:
            FileLog.shared.addMessage("ChapterManager [debug]: \(episode.uuid) has no transcript, transcribing it on device")
            return nil
        case .server:
            FileLog.shared.addMessage("ChapterManager [debug]: \(episode.uuid) has no transcript, and can't be transcribed on device")
            return nil
        }
    }

    /// Reloads the chapters once an on-device transcript of `episode` is ready, if it's still
    /// the episode they're for.
    private func reloadWhenTranscribed(_ episode: BaseEpisode, duration: TimeInterval) -> @Sendable (Bool) -> Void {
        // The episode isn't Sendable, so the closure holds its uuid and looks it up again.
        let episodeUuid = episode.uuid
        return { [weak self] succeeded in
            guard succeeded else { return }
            DispatchQueue.main.async {
                // The player's own copy when it's playing: the keyword filter sets the deselected
                // chapters on the episode it's given, and the player saves its copy whole (when the
                // episode finishes, say), which would put back the positions from the chapters
                // before the reload.
                let playing = PlaybackManager.shared.currentEpisode.flatMap { $0.uuid == episodeUuid ? $0 : nil }
                guard let self, self.lastEpisodeUuid == episodeUuid,
                      let episode = playing ?? DataManager.shared.findBaseEpisode(uuid: episodeUuid) else { return }
                FileLog.shared.addMessage("ChapterManager [debug]: on-device transcript ready, reloading chapters for \(episodeUuid)")
                self.parseChapters(episode: episode, duration: duration)
            }
        }
    }
    #endif

    private func loadChapters(for episode: BaseEpisode, duration: TimeInterval) async -> [ChapterInfo] {
        if episode.downloaded(pathFinder: DownloadManager.shared) {
            return await chapterParser.parseLocalFile(episode.pathToDownloadedFile(pathFinder: DownloadManager.shared), episodeDuration: duration)
        } else if let url = EpisodeManager.url(for: episode) {
            return await chapterParser.parseRemoteFile(url.absoluteString, episodeDuration: duration)
        }

        return []
    }

    private func parseExplicitChapters(podlove: [Episode.Metadata.EpisodeChapter]?, podcastIndex: [PodcastIndexChapter]?, duration: TimeInterval) -> (chapters: [ChapterInfo]?, origin: ChapterOrigin) {
        if let podcastIndex {
            return (chapterParser.parsePodcastIndexChapters(podcastIndex, episodeDuration: duration), .podcastIndex)
        }

        if let podlove {
            return (chapterParser.parsePodloveChapters(podlove, episodeDuration: duration), .showNotes)
        }

        return (nil, .unknown)
    }

    func clearChapterInfo() {
        lastEpisodeUuid = ""
        chapters.removeAll()
        chaptersOrigin = .unknown
        currentChapters = Chapters()

        NotificationCenter.postOnMainThread(notification: Constants.Notifications.podcastChaptersDidUpdate)
    }

    func chaptersForTime(_ time: TimeInterval) -> Chapters {
        Chapters(chapters: chapters.filter { $0.startTime.seconds <= time && ($0.startTime.seconds + $0.duration) > time })
    }

    /// How much of the episode after `time` falls in deselected chapters, which playback skips.
    func deselectedDuration(after time: TimeInterval) -> TimeInterval {
        #if APPCLIP
        // The App Clip treats every chapter as unplayable, so it has nothing to subtract.
        return 0
        #else
        let ranges = visibleChapters
            .filter { !$0.isPlayable() }
            .map { (start: max(time, $0.startTime.seconds), end: $0.startTime.seconds + $0.duration) }
            .filter { $0.end > $0.start }
            .sorted { $0.start < $1.start }

        // Chapters can overlap, so count time shared by deselected chapters once.
        var total: TimeInterval = 0
        var coveredUntil = time
        for range in ranges where range.end > max(range.start, coveredUntil) {
            total += range.end - max(range.start, coveredUntil)
            coveredUntil = range.end
        }

        return total
        #endif
    }

    var chaptersAnalyticsProperties: [String: Any] {
        return ["origin": chaptersOrigin.analyticsDescription]
    }

    /// Whether `title` contains `keyword` as a word of its own, ignoring case: "Ad" matches
    /// "AD: Cohesity" and "Ads", but not "Longread" or "Adobe". The word can take a common
    /// ending, so "Sponsor" still matches "Sponsored by" and "Sponsorship". A keyword can span
    /// words ("Brought to you") or end in punctuation ("AD:").
    static func title(_ title: String, containsKeyword keyword: String) -> Bool {
        let keyword = keyword.trimmingCharacters(in: .whitespaces)
        guard !keyword.isEmpty else { return false }
        let pattern = "(?<![\\p{L}\\p{N}])\(NSRegularExpression.escapedPattern(for: keyword))(?:s|es|ed|ing|ship|ships)?(?![\\p{L}\\p{N}])"
        return title.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Identifies a set of chapters and filter keywords. Start times are rounded to the second
    /// so tiny differences in timing don't count as new chapters.
    private static func filterFingerprint(chapters: [ChapterInfo], keywords: [String]) -> String {
        let chapterLines = chapters.map { chapter in
            // A start time that was never set has no seconds, and Int(NaN) would crash.
            let seconds = chapter.startTime.seconds
            let start = seconds.isFinite ? String(Int(seconds.rounded())) : "-"
            return "\(chapter.index)|\(start)|\(chapter.title)"
        }
        let keywordLines = keywords.map { $0.lowercased() }.sorted()
        return (chapterLines + ["--"] + keywordLines).joined(separator: "\n").sha256
    }

    @MainActor
    private func handleChaptersLoaded(_ chapters: [ChapterInfo], for episode: BaseEpisode) {
        self.chapters = chapters

        // Auto-deselect chapters containing any of the configured filter keywords as a whole
        // word (case insensitive)
        let keywords = Settings.chapterFilterKeywords()
        let previouslyDeselected = episode.deselectedChapters

        // The filter runs only when the chapters or keywords differ from the last time it ran
        // for this episode. Otherwise a chapter the listener reselected by hand would be
        // deselected again every time the episode loads.
        let fingerprint = Self.filterFingerprint(chapters: self.chapters, keywords: keywords)
        if Settings.chapterFilterFingerprint(episodeUuid: episode.uuid) != fingerprint {
            // Deselected chapters are stored by position, and AI and server-generated chapters
            // change between loads (another transcript, a new download with different ads, or a
            // fallback from one to the other), so positions from an earlier set would hide the
            // wrong chapters. Start again from the keyword filter, which drops chapters the
            // listener deselected by hand.
            if chaptersOrigin.isFromLLM || chaptersOrigin == .generated {
                episode.deselectedChapters = nil
            }

            for chapter in self.chapters where keywords.contains(where: { Self.title(chapter.title, containsKeyword: $0) }) {
                episode.deselect(chapterIndex: chapter.index)
            }

            Settings.setChapterFilterFingerprint(fingerprint, episodeUuid: episode.uuid)
        }

        // Only save when the filter actually deselected something new, otherwise every
        // chapter load would bump the modified date and trigger another sync write.
        if episode.deselectedChapters != previouslyDeselected {
            episode.deselectedChaptersModified = TimeFormatter.currentUTCTimeInMillis()
            DataManager.shared.save(episode: episode)
        }

        episode.deselectedChapters?
            .split(separator: ",")
            .compactMap { Int($0) }
            .forEach { self.chapters[safe: $0]?.shouldPlay = false }

        updateCurrentChapter(time: PlaybackManager.shared.currentTime)

        NotificationCenter.default.post(name: Constants.Notifications.podcastChaptersDidUpdate, object: nil)

        // Playback only skips a deselected chapter when it moves into one, and the line above
        // already made the chapter at the current time the current one. Chapters often load
        // after playback started (AI chapters, or a reload once the on-device transcript is
        // ready), so check it here, or a deselected ad that's already playing plays through.
        DispatchQueue.main.async {
            guard PlaybackManager.shared.currentEpisode?.uuid == episode.uuid else { return }
            PlaybackManager.shared.playableChaptersUpdated()
        }
    }
}
