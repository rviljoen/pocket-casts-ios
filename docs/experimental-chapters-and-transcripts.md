# Chapters and Transcripts: Upstream and This Branch

This document describes how chapters and transcripts work in upstream Pocket Casts iOS (`Automattic/pocket-casts-ios`, `trunk`), and what the `experimental/llm-chapters-local-transcripts` branch adds on top.

For the audio fingerprinting that syncs Pocket Casts generated transcripts to playback, see [transcripts.md](transcripts.md). This document only touches on it where the branch builds on it.

---

## Part 1: Upstream

### 1.1 Two timelines

Most of what follows is about which timeline a time is on.

- **Playback timeline:** the audio file playing on the device. It can include **dynamically inserted ads (DAI)**, stitched in per listener, which shift everything after them.
- **Reference timeline:** the copy of the audio the Pocket Casts server processed to make its generated transcript and chapters. It usually has different ads, or none.

Times on the reference timeline can't be used directly for playback. Upstream bridges the two with audio fingerprinting (see [transcripts.md](transcripts.md)).

### 1.2 Chapters

`ChapterManager.parseLocalAndRemoteChapters` loads chapters from each source, then uses the first one that has any:

| Priority | Source | Origin | Timeline |
|---|---|---|---|
| 1 | Chapters embedded in the audio file (ID3 or MP4) | `.nativeMedia` | Playback |
| 2 | Podcast Index chapters (`podcast:chapters` URL in the feed) | `.podcastIndex` | Playback |
| 3 | Chapters in the episode metadata (Podlove) | `.showNotes` | Playback (publisher's audio) |
| 4 | **Server generated chapters** (AI, made from the generated transcript) | `.generated` | **Reference** |

Notes:
- `ShowInfoCoordinator.loadChapters` returns the remote sources. Generated chapters need `FeatureFlag.generatedChapters`, and are skipped when the listener turns off AI chapters (`Settings.disableAiChapters`).
- Generated chapters are on the reference timeline. Seeking to one goes through `GeneratedChapterSeeker`, which uses fingerprinting to find the matching playback position. That works from both the chapters list and the player's previous and next buttons. The chapters header shows a "generated" warning.
- Upstream never reads chapters out of the show notes text.

### 1.3 Transcripts

`TranscriptManager.loadTranscript` asks `ShowInfoCoordinator.loadTranscriptsMetadata` for the available transcripts. It then picks the best format with `TranscriptFormat.bestTranscript`:

- **Podcast transcripts** (`podcast:transcript` in the feed) **always win** over a Pocket Casts generated one when the feed has any.
- **Generated transcripts** (VTT, from `shownotes.pocketcasts.com/generated_transcripts/…`) are used only when the feed has none. They need `FeatureFlag.generatedTranscripts`, and they're behind the Plus paywall.
- Formats, in order of preference: VTT, Podcast Index JSON, SRT (all timed), then HTML and plain text (untimed). An untimed transcript parses into a model with **no cues**, so it's only text.
- `Episode.hasGeneratedTranscript` (true, false or unknown) comes from the server's podcast update, and says whether a generated transcript exists.

**Syncing with playback** (highlighting the current line, auto-scroll, tap to seek) needs `FeatureFlag.syncedTranscripts` and Plus. It works only for **generated** transcripts:
- The server publishes a reference fingerprint for the generated transcript.
- `FingerprintTimingManager` matches the device's audio against it, giving a mapping between playback time and reference time.
- Highlighting looks up the current reference time in that mapping, and only highlights while playback is on matched content, not during ads.
- Tap to seek maps the cue's reference time back to a playback time.

**Podcast transcripts never sync**, even timed ones: there's no reference fingerprint for them. Upstream shows them as static text.

### 1.4 Limitations this branch addresses

1. Episodes with no chapters in the file or feed get either server generated chapters (on the reference timeline) or no chapters at all. Show notes often contain a perfectly good chapter list, and upstream ignores it.
2. Generated chapters don't mark ads, and need fingerprinting to seek.
3. With DAI, a generated or podcast transcript's times don't match the file. Generated ones survive through fingerprinting; podcast ones are unusable for syncing.
4. Timed podcast transcripts that *do* match the file still don't sync.
5. There's no way to tell from the transcript view or the episode lists which transcript you'll get.

---

## Part 2: What this branch adds

### 2.1 Overview

```
                         ┌─────────────────────────────┐
  show notes ──────────► │ LLM: extract chapters/topics│
                         └──────────────┬──────────────┘
                 timestamps │           │ topics          │ neither
                            ▼           ▼                 ▼
                     use timestamps   place topics     make chapters
                     (re-place if     on a transcript  from a transcript
                      the file has DAI)    │                 │
                                           ▼                 ▼
                         which transcript? (2.4): podcast's (matches file)
                                                  generated (reference timeline)
                                                  generated, moved (file lacks only its pre-roll and post-roll)
                                                  on-device (file doesn't match, or no transcript)
                                                         │
                                                         ▼
                                        quote placement + AD chapters
```

For every combination of transcript and show notes, see the summary in 2.1.1.

New chapter priority in `ChapterManager.parseLocalAndRemoteChapters`:

| Priority | Source | Origin |
|---|---|---|
| 1 | Embedded in the file | `.nativeMedia` |
| 2 | Podcast Index / Podlove | `.podcastIndex` / `.showNotes` |
| 3 | **LLM chapters**: from show notes timestamps, show notes topics, or the transcript | `.llm*` (below) |
| 4 | Server generated chapters | `.generated` |

LLM chapter origins (`ChapterOrigin`):

| Origin | Meaning | Timeline |
|---|---|---|
| `.llmShowNotes` | Timestamps written in the show notes | Playback |
| `.llmTranscriptAligned` | Show notes topics placed on the generated transcript | **Reference** (seeks through fingerprinting) |
| `.llmPodcastTranscriptAligned` | Show notes topics placed on the podcast's own transcript, which matches the file | Playback |
| `.llmShiftedTranscriptAligned` | Show notes topics (or re-placed timestamps) placed on the generated transcript, moved onto a file that only lacks the reference audio's pre-roll (and perhaps post-roll) | Playback |
| `.llmLocalTranscriptAligned` | Show notes topics (or show notes timestamps, re-placed because of DAI or because there's no other transcript) placed on the on-device transcript | Playback |
| `.llmTranscriptGenerated` | Chapters made from a transcript alone | Playback |

`usesReferenceTimeline` is true only for `.generated` and `.llmTranscriptAligned`; those seek through `GeneratedChapterSeeker`. The chapters header shows a different AI note for each kind, and the chapter counter shows a sparkles icon for all LLM chapters.

### 2.1.1 Summary: what happens in each case

Chapters in the file win, then Podlove or Podcast Index chapters from the feed. The tables below apply only when neither exists. Whatever they give no chapters for falls back to the server's generated chapters, if there are any, and otherwise to no chapters.

**The transcript, and whether it matches the file** (2.4):

| # | Transcript | Matches the file? |
|---|---|---|
| P1 | Podcast's, timed | Yes (lengths within 45s) |
| P2 | Podcast's, timed | No, on-device transcript ready |
| P3 | Podcast's, timed | No, on-device transcript being made |
| P4 | Podcast's, timed | No, and can't transcribe (not downloaded, or before iOS 26) |
| G1 | Generated | Yes (placement check; with no verdict, the file within 6s of the reference audio's length) |
| G2 | Generated | No, but the file only lacks the reference's pre-roll (and perhaps post-roll), and there's no on-device transcript yet |
| G3 | Generated | No, on-device transcript ready |
| G4 | Generated | No, on-device transcript being made |
| G5 | Generated | No, and can't transcribe |
| N1 | None (no timed transcript at all) | n/a, on-device transcript ready |
| N2 | None | n/a, on-device transcript being made (only once the episode plays) |
| N3 | None | n/a, and not transcribed (precomputing, can't transcribe, or AI chapters off) |

A podcast transcript that's only HTML or plain text counts as none, and the generated one is used if there is one.

**Action, by what the show notes have** (2.3, 2.5):

| # | Show notes timestamps | Show notes topics (3 or more) | Neither, or no show notes |
|---|---|---|---|
| P1 | Keep the timestamps, add ads found in the podcast's transcript → `.llmShowNotes` | Place the topics on the podcast's transcript → `.llmPodcastTranscriptAligned` ¹ | Chapters from the podcast's transcript → `.llmTranscriptGenerated` |
| P2 | Place again on the on-device transcript → `.llmLocalTranscriptAligned` ² | Place on the on-device transcript → `.llmLocalTranscriptAligned` ¹ | Chapters from the on-device transcript |
| P3 | Keep the timestamps, no ads; becomes P2 when ready ³ | No AI chapters; becomes P2 when ready ³ | No AI chapters; becomes P2 when ready ³ |
| P4 | Keep the timestamps, no ads | No AI chapters | No AI chapters |
| G1 | Keep the timestamps, no ads | Place on the generated transcript → `.llmTranscriptAligned` ⁴ | No AI chapters: the server's generated chapters are made from the same transcript |
| G2 | Place again on the moved generated transcript → `.llmShiftedTranscriptAligned` ² | Place on the moved generated transcript → `.llmShiftedTranscriptAligned` ¹ | Chapters from the moved generated transcript |
| G3 | Place again on the on-device transcript ² | Place on the on-device transcript ¹ | Chapters from the on-device transcript |
| G4 | Keep the timestamps, no ads; becomes G3 when ready ³ | As G1 meanwhile; becomes G3 when ready ³ | No AI chapters; becomes G3 when ready ³ |
| G5 | Keep the timestamps, no ads | As G1 | No AI chapters |
| N1 | Place again on the on-device transcript ² | Place on the on-device transcript ¹ | Chapters from the on-device transcript |
| N2 | Keep the timestamps, no ads; becomes N1 when ready ³ | No AI chapters; becomes N1 when ready ³ | No AI chapters; becomes N1 when ready ³ |
| N3 | Keep the timestamps, no ads | No AI chapters | No AI chapters |

Notes:
1. If too few topics can be placed, chapters are made from that same transcript instead (`.llmTranscriptGenerated`), so the ads are still marked.
2. Placed by title, with the timestamps as hints, which also finds the ads. With fewer than 3 timestamped chapters, or if placing fails, the timestamps are kept as they are.
3. Only the player reloads the chapters when the on-device transcript is ready. The download prefetcher queues the transcription for P3 and G4 and precomputes once it's done. It never starts one for N2.
4. Seeks through fingerprinting. Ads that the placement check shows are only in the server's audio are dropped. If the topics can't be placed, the server's generated chapters are used.

**Conditions on these:**
- **Topics on the generated transcript** (G rows, middle column) need the server to have generated chapters for the episode. Without them, there are no AI chapters from the topics.
- **Chapters from a transcript alone** (last column) need the episode to be at least 10 minutes long.
- **AI chapters turned off:** the podcast's transcript isn't used for topics, and nothing is placed on a generated one, since there are no generated chapters. No transcript-only chapters are made, no ads are added to P1 timestamps, and nothing is transcribed for N rows. What remains is show notes timestamps, handled as in the first column for the P and G rows: P3 and G4 still transcribe on device, then place them again.

### 2.2 LLM settings and requests

- **Settings → LLM Chapters** (`LLMChapterSettingsViewController`): the Anthropic API key, stored in the Keychain, and the model, which defaults to `claude-opus-5-5`. The screen can run a test extraction.
- **Requests** (`LLMChapterService`, an actor) use structured outputs with a JSON schema, and a server-side fallback model where supported.

| Request | Effort | Prompt version |
|---|---|---|
| Show notes extraction | Low | `showNotesPromptVersion` |
| Topic placement | Medium | `alignmentPromptVersion` |
| Transcript chapters | Medium | `generationPromptVersion` |
| Ads only | Medium | `adsPromptVersion` |

- **Cache** (`LLMChapterCache`): one file per episode per kind in `Application Support/PocketCasts/LLMChapters/`. The file suffixes are none (show notes), `-aligned`, `-generated` and `-ads`.
  - The key hashes the model, the prompt version and the inputs, so a change to any of them makes a new request.
  - Only the model's raw response is cached. Turning it into chapters happens on every load, so tuning the placement code takes effect without new requests.
  - A failed request isn't retried for 10 minutes.
  - Identical requests made at the same time (the player and the download prefetcher, say) share one in-flight request.

### 2.3 From show notes

**Extraction** (`extractChapters`): the model reads the show notes and returns either:
- **Timestamped chapters**, when the notes have timestamps. These ignore links, so a show with several links per story doesn't get a chapter for each link.
- **An untimed topic list**, when they don't. It's taken from numbered or bulleted topics, or from a prose summary. `topicsInOrder` is false for prose, since a summary may not follow the episode's order.

**Timestamped chapters** (`realignShowNotesChapters`): show notes timestamps are for the publisher's audio, and the show notes rarely list the ads. What happens depends on the reference transcript (2.4):
- **The file doesn't match the reference transcript (inserted ads, 2.4):** the chapters are placed again on the on-device transcript, by title, with the original timestamps as hints. This also finds the ads. It needs at least 3 chapters. When the file only lacks the generated transcript's pre-roll, they're placed on that transcript moved onto the file instead.
- **No transcript at all:** there's nothing to compare the file with, so the chapters are placed on an on-device transcript the same way, which finds the ads whether or not any were inserted. The episode being played gets one started (2.6).
- **The podcast's own timed transcript matches the file:** the timestamps are right, so they stay. An **ads-only request** (`addAds`) finds the ads built into the episode in that transcript. They're added as `AD:` chapters with the same placement code. A show notes chapter starting less than 30 seconds after an ad moves to the ad's end, and only the slivers between back-to-back ads are removed; short show notes chapters are kept.
- **Only the generated transcript matches:** the timestamps stay, with no ads. The generated transcript is on the reference timeline, so ad times from it could be a few seconds off from the show notes' playback times.

**Topics** (`alignTopics`): needs at least `minimumTopicCount` (3) topics.
1. The condensed transcript and the numbered topics go to the model. The transcript is merged into lines of about 10 seconds, each starting with `[H:MM:SS]`, with music marker lines when available.
2. For each topic, the model returns the line where it starts, plus a **start quote** of 5 to 8 words. It also lists every ad, with start and end quotes and the sponsor. When the file has inserted ads, the prompt says about how many seconds of them (from the placement check's probes, or else file length minus transcript end), as a lower bound. The prompt has rules for back-to-back spots, a sponsor heard more than once, and music beds under speech.
   - **Ads are also searched separately**, every time: the same transcript goes to the ads-only request, and its ads are merged with the alignment's. One request was found to miss whole ad breaks, such as a mid-roll whose sponsor was already listed for the pre-roll.
3. **Placement** turns the model's answer into chapters (all in `LLMChapterService`):
   - **`QuoteLocator`** finds each quote in the transcript text, with time interpolated within the cue. That's more precise than the 10-second line, and fixes ads that start mid-line.
   - **Order filter:** for ordered topics, it keeps the longest run of increasing start times, so one misplaced topic only costs its own chapter. This is skipped for prose topics.
   - At least half the topics must be placed, or the result is discarded.
   - The first chapter is moved to 0:00 when it starts within 30 seconds; otherwise an "Intro" chapter is added.
4. **Ad placement** checks the model's ads before they become chapters:
   - An entry with no start quote and no sponsor is dropped: the model sometimes returns one placeholder instead of an empty list.
   - An ad with no end runs to the end of the episode. One starting more than 5 minutes before the last line is dropped, since it would hide everything after it.
   - Overlapping ads are merged, and ads shorter than 10 seconds are dropped.
   - **On the generated transcript only**, an ad is dropped when the placement check (2.4) shows the file falling further behind the reference across it: that ad is only in the server's audio, not in the file.
5. **`insertAds`** adds `AD: <sponsor>` chapters. An ad starting in the first 5 seconds is moved to 0:00. If a topic resumes less than 30 seconds after an ad, that topic is moved to the ad's end rather than getting a sliver of a chapter. The fixed `AD:` prefix lets one chapter-filter keyword deselect every ad (2.10).
6. **`removeShortChapters`** folds topic chapters shorter than 45 seconds (30 seconds before an ad) into the previous chapter.

If the topics still can't be placed (the show notes may describe a different cut of the episode), the ads found with them would be lost too. On a transcript on the file's timeline, chapters are then made from the transcript alone (2.5), which still marks the ads. On the generated transcript, there are no AI chapters, and the server's generated chapters are used.

### 2.4 Which transcript chapters are placed on

`ChapterManager.loadAlignmentReference` picks the **reference transcript**:
1. **The podcast's own timed transcript**, the same one the transcript view shows.
2. Otherwise, **the Pocket Casts generated transcript** (`ShowInfoCoordinator.loadGeneratedTranscriptText`). For topic placement, this is only used when the server generated chapters for the episode.

`ChapterManager.transcriptForAlignment` then decides whether that transcript matches the file.

**Podcast's transcript: lengths.** `LocalTranscripts.isOutOfSync` compares lengths. If the transcript's last cue ends more than **45 seconds** from the file's length, the file has inserted ads.

**Generated transcript: the placement check.** Lengths can't be trusted here: in one episode the server's copy had a 58-second pre-roll the file didn't, and the file had 83 seconds of mid-rolls the server's copy didn't, so the lengths differed by only 12.6 seconds. Instead, `FingerprintTimingManager.placementCheck` fingerprints short probes spread across the downloaded file and matches each against the server's reference fingerprint (fetched if needed):
- **Probes:** 30 seconds of audio each, about every 2 minutes, between 3 and 16 of them. Each records `offset = playback time − reference time`, or no match.
- **Misplaced:** at least 2 probes are more than **6 seconds** off. Then the transcript doesn't match the file. With fewer than half the probes matched, there's no verdict. The same happens when there's no downloaded file, no reference fingerprint, or the check runs over 30 seconds (counting only time the app is running). Then the file's length is compared with the reference audio's (`ChapterManager.generatedTranscriptOutOfSync`): without inserted ads they're within about a second, so more than 6 seconds apart means they don't match. Only with no reference fingerprint either does the transcript's end decide, as for the podcast's transcript.
- **Inserted ad time:** the sum of the rises in offset from one probe to the next. Falls (audio only the server's copy has) aren't subtracted, so they can't cancel ads in the file out. This goes to the model (2.3).
- **Missing from the file:** a fall in offset across a stretch of the reference means that audio isn't in the file. Ads found there on the generated transcript are dropped (2.3).
- **Constant offset:** when it's misplaced but every matched probe agrees on one offset (within 6 seconds), everything that differs is before the first probe.
- **Storage:** the result is kept in memory and saved next to the audio file (`.place.fp.json`) with the file's size and modification time, so a file is only checked once. It's deleted with the file. The check looks the episode up again first, so a download that finished after the episode was loaded counts.

**Generated transcript moved onto the file.** When the constant offset is negative and the file is shorter than the reference audio by at least that much (within 6 seconds), the file is the reference audio without its pre-roll ad. Any more it lacks must fit in the reference audio after the last matched probe, and is taken to be a post-roll: Tech Brew Ride Home episodes lack a 31-second pre-roll and a 13 to 29-second post-roll. The generated transcript is then moved by the offset (`ChapterManager.shifted`), dropping cues that would start more than 2 seconds before 0:00 or after the file's end, and used as `.llmShiftedTranscriptAligned` instead of transcribing on device. This only happens while there's no cached on-device transcript, which is still preferred since it has the music. A file with an ad the reference lacks (a positive offset) is still transcribed on device, so that ad gets found.

| Reference | Matches the file | Only lacks the pre-roll (and post-roll) | Doesn't match, on-device transcript cached | Doesn't match, still transcribing |
|---|---|---|---|---|
| Podcast's | Use it (`.llmPodcastTranscriptAligned`) | n/a | Use on-device (`.llmLocalTranscriptAligned`) | No AI chapters yet; reload when done |
| Generated | Use it (`.llmTranscriptAligned`) | Move it (`.llmShiftedTranscriptAligned`) | Use on-device | Use generated meanwhile (fingerprint seeking); reload when done |

For generated transcripts, chapter loading also logs the file's length, the reference audio's length and where the transcript ends, to calibrate these checks.

### 2.5 From the transcript alone

`ChapterManager.transcriptChapters` and `LLMChapterService.generateChapters` run when the show notes have no timestamps and fewer than 3 topics, or aren't usable at all. They also run when show notes topics couldn't be placed on a transcript on the file's timeline (2.3). They also require:
- the episode to be at least 10 minutes long;
- AI chapters to be on;
- a transcript **on the playback timeline**: the podcast's own that matches the file, the generated one moved onto the file, or an on-device one. The on-device one may also be made because the episode has no transcript at all (2.6). When only the generated transcript is available and it matches, the server's generated chapters already come from it, so no request is made.

The model splits the episode at the main changes of topic, aiming for 4 to 10 minute chapters with specific titles, and lists the ads. As with topics, the ads-only request also runs and its ads are merged in. Placement is the same as for topics (2.3). The music and ad rules in the prompt are shared word for word with topic placement (`transcriptRules`).

### 2.6 On-device transcripts (`podcasts/Fingerprint/LocalTranscripts.swift`)

These fix DAI: a transcript made from the listener's own file is on the playback timeline whatever ads the file has.

- **Engine:** iOS 26 `SpeechAnalyzer` with `SpeechTranscriber`, which gives a time range per run. Segments end at a sentence or after 5 seconds. Unavailable before iOS 26 (`LocalTranscripts.isSupported`).
- **When:** `LocalTranscripts.source(replacing:…)` is given a reference transcript and the file's length. It returns:
  - `.server` when the transcript matches the file (for a generated transcript by the placement check's verdict, or else the reference audio's length, passed as `outOfSync`; otherwise by the transcript's end), or the file can't be transcribed;
  - `.local(model)` when a cached on-device transcript exists;
  - `.transcribing` after queuing a transcription.
- **No transcript at all:** when an episode has neither the podcast's transcript nor a generated one, there's no length to compare with, so it can't be checked for inserted ads. It's transcribed anyway, but only once it's wanted, with `LocalTranscripts.onDeviceSource`. It isn't transcribed on download, because the server often generates a transcript later. Three places start it, and all share the same queued job:
  - `LocalTranscriptPrefetcher` when the episode starts playing (`Constants.Notifications.playbackStarted`, once per episode);
  - `ChapterManager` when it needs a transcript for chapters (2.5, or topic placement), which then reloads the chapters when the transcription is done. Precomputing never starts one;
  - the transcript view, which shows progress in place of the "no transcript" message, then loads the transcript (2.8).

  If the server generates a transcript later and it matches the file, it's used, and the on-device one is left unused.
- **Queue:** `LocalTranscriber` is an actor that runs one job at a time. Urgent jobs (the episode is playing, or its transcript is open) go to the front; prefetch jobs go to the back. A completion handler fires when a job finishes, which is how chapters and the transcript view reload.
- **Music detection** (`MusicDetector`, SoundAnalysis `SNClassifySoundRequest`, 1.5-second windows): this takes about 10% of the progress bar. It finds two kinds of music:
  - **Music:** jingles, intros and stings, from a smoothed confidence.
  - **Beds:** quiet music under speech, usually ads, from how many windows have some music.

  These become `[music until …]` and `[music bed under speech until …]` lines in the condensed transcript, as hints for the model. A `musicVersion` bump re-runs detection on cached transcripts.
- **Cache** (`LocalTranscriptCache`): `Application Support/PocketCasts/LocalTranscripts/<episode>.json`. Each entry is keyed by the file's identity (size and modification time), since a new download can carry different ads. `LocalTranscriptIndex` keeps an in-memory map of episodes to file identities, so the episode rows can check quickly. A transcript is deleted with its file (`EpisodeManager.deleteFiles`, which archiving and removing a download go through), and when the index loads, entries whose file is gone or was replaced are deleted too.
- **Progress:** `LocalTranscriptProgress` tracks the queue and the current job. `LocalTranscripts.stateChangedNotification` is posted on the main queue when a job is queued, makes progress or finishes.
- **The model** (`makeModel`) groups segments into paragraphs, at pauses of 1.5 seconds or more, aiming for about 30 seconds and at most 90. It adds chapter headings at the current chapters' start times, in a larger bold font.

### 2.7 Prefetching after download (`LocalTranscriptPrefetcher`)

Started from `AppDelegate`, it observes `Constants.Notifications.episodeDownloaded`. For each download:
1. It reads the file's real length with `AVURLAsset`.
2. It loads the reference transcript (2.4). For a generated one, it runs the placement check, and saves the result for when the episode plays.
   - **The file only lacks the generated transcript's pre-roll (and perhaps post-roll):** no on-device transcript is needed. It precomputes the chapters on the moved transcript.
3. Otherwise it runs `LocalTranscripts.source(…, urgent: false)`, with the placement check's verdict when there is one:
   - **Matches, podcast transcript:** precompute the chapters now.
   - **Doesn't match:** queue an on-device transcription, then precompute the chapters when it finishes.
   - **Already transcribed:** precompute the chapters.
4. To precompute chapters, it calls `ChapterManager().precomputeLLMChapters` on a throwaway `ChapterManager`. That makes and caches the AI requests without touching what's playing. It's skipped when the file or feed has its own chapters. It's also skipped for the episode in the player, whose own `ChapterManager` loads (or reloads) the same chapters: running both would repeat the placement check and the placing.

An episode with no transcript at all isn't transcribed here: that waits until it starts playing (2.6).

This only runs while the app is running. With the audio background mode, that includes the background while something is playing. A transcription that's cut short is picked up again when the episode plays.

### 2.8 Transcript view (`TranscriptViewController`)

**Source.** `TranscriptSource` decides how the view syncs:

| Source | When | Highlight and tap to seek |
|---|---|---|
| `.server` | Generated transcript | Fingerprinting (upstream behaviour) |
| `.local` | On-device transcript replacing a generated or podcast one whose length differs | Playback time directly |
| `.publisherOnFile` | Podcast's timed transcript that matches the file | Playback time directly (**new: upstream never syncs these**) |
| `.publisher` | Podcast's transcript that's untimed, or timed but doesn't match | None |

**Other behaviour:**
- When an on-device transcription finishes, a `.server` view or a timed `.publisher` view reloads with it.
- An on-device transcript is rebuilt when its chapter headings change, which happens after chapters are placed on it.
- Bookmarks on `.local` and `.publisherOnFile` use the cue's time directly. On a timed `.publisher` transcript that doesn't match, the "Bookmark" menu item is hidden, since there's no correct time to save.

**Source pill.** A capsule at the bottom says which transcript you're reading:

| Pill | Meaning |
|---|---|
| Podcast's transcript | Timed, from the feed, synced |
| Podcast's transcript, not synced to this file | Timed, from the feed, but for audio without the file's ads |
| Podcast's transcript, text only | HTML or plain text |
| Server transcript | Pocket Casts generated |
| Waiting to transcribe on device | Queued |
| Transcribing on device 42% | In progress, with a progress bar |
| On-device transcript | Made from the downloaded file |

### 2.9 Episode row indicator

`LocalTranscriptIndicatorView` is a small captions icon after the status icons. It appears in:
- `EpisodeCell`: the podcast page, playlists, downloads and the other episode lists;
- `PlayerCell`: Up Next;
- `UpNextNowPlayingCell`: the Now Playing row in Up Next.

| Icon | Meaning |
|---|---|
| Green outline | On-device transcript queued or in progress |
| Green filled | On-device transcript done |
| Purple filled | The podcast's own timed transcript has been downloaded |
| Purple text bubble | The podcast's own transcript has been downloaded, but it's untimed text (HTML or plain) |
| Blue filled | Pocket Casts generated transcript downloaded |
| Blue outline | Pocket Casts generated transcript on the server, not downloaded yet (or downloading) |
| Grey filled | The server says there's no generated transcript (`hasGeneratedTranscript == false`) |
| Hidden | Unknown |

The server state comes from `ServerTranscriptStatus`:
- It reads `Episode.hasGeneratedTranscript`, so there are no network calls.
- It tracks downloads through `TranscriptsDataRetriever.loadStateChangedNotification`. The retriever's URL cache is now shared, so the status can check it.
- It checks the cache once per episode in the background, to pick up downloads from earlier launches.
- Podcast transcripts are recorded when `TranscriptManager` loads one (`transcriptLoadedNotification`), in the transcript view or by the download prefetcher. They're remembered in `UserDefaults` and take precedence over the generated state, since they're the ones the transcript view shows. A podcast transcript that hasn't been downloaded since this was added isn't known about, because finding it would mean fetching each episode's show info.

### 2.10 Chapter filter keywords

**Settings → Chapter Filter Keywords** (`ChapterFilterKeywordsViewController`). Chapters whose title contains any of the keywords are deselected automatically when an episode's chapters load. With `AD:` as a keyword, every LLM ad chapter is skipped during playback.

- **Whole words** (`ChapterManager.title(_:containsKeyword:)`): ignoring case, a keyword must stand as a word of its own, so "Ad" no longer hides "Longread", "Headlines" or "Broadcast". It may take a common ending (s, es, ed, ing, ship), so "Sponsor" still matches "Sponsored by" and "Sponsorship". A keyword can span words ("Brought to you") or end in punctuation ("AD:").
- **Reset on each AI load:** deselected chapters are stored by position, and AI or server generated chapters change between loads (another transcript, a new download with other ads). So when those load, deselection starts again from the keywords, and earlier positions don't hide content chapters.
- **Already playing:** playback only skipped a deselected chapter when it moved into one. Now a deselected chapter that's playing when chapters load (the AI chapters, or the reload once the on-device transcript is ready) is skipped too. So is one deselected by hand while it plays.

### 2.11 Debugging

Everything logs to `FileLog`. Useful prefixes:

| Prefix | Covers |
|---|---|
| `ChapterManager [debug]:` | Which chapter path ran, the transcript used, length checks, the timeline comparison (file, reference audio and transcript end), moving the generated transcript, and the "precomputed" summary |
| `LLMChapterService:` and its debug lines | What was sent to the model and what came back, which model responded (and server fallbacks), cache hits, each placement decision (`ok` / `DROP` / `MERGE`), ads checked against the placement check, and the final chapters |
| `FingerprintTimingManager:` | The placement check: each probe's offset, or why there was none |
| `LocalTranscripts [debug]:` | Length differences, the queue, transcription timing, the app state, and the music timeline |
| `LocalTranscriptPrefetcher [debug]:` | What happened after each download |
| `TranscriptViewController [debug]:` | Which source the view picked, and reloads |

### 2.12 Files

| File | Status | Role |
|---|---|---|
| `podcasts/ChapterManager.swift` | Changed | Chapter priority, the LLM paths, transcript selection, precomputing |
| `podcasts/LLMChapterService.swift` | New | Prompts, requests, condensing, placement, ads |
| `podcasts/LLMChapterCache.swift` | New | Cache of model responses |
| `podcasts/LLMChapterSettingsViewController.swift` | New | API key and model settings |
| `podcasts/ChapterFilterKeywordsViewController.swift` | New | Keyword filter settings |
| `podcasts/Fingerprint/FingerprintTimingManager.swift`, `FingerprintConstants.swift` | Changed | The placement check and its constants; fingerprint files deleted with the episode's file |
| `podcasts/Fingerprint/LocalTranscripts.swift` | New | On-device transcription, queue, music detection, cache, index |
| `podcasts/Fingerprint/LocalTranscriptPrefetcher.swift` | New | Work after a download |
| `podcasts/Fingerprint/LocalTranscriptIndicatorView.swift` | New | Episode row icon |
| `podcasts/Fingerprint/ServerTranscriptStatus.swift` | New | Generated transcript availability and download state |
| `podcasts/TranscriptViewController.swift` | Changed | Sources, syncing, the pill, chapter headings |
| `podcasts/TranscriptModel.swift` | Changed | Music ranges, the chapter heading attribute |
| `podcasts/TranscriptsDataRetriever.swift` | Changed | Shared cache, load notifications |
| `podcasts/Episode Info Coordinator/ShowInfoCoordinator.swift` | Changed | `loadGeneratedTranscriptText` |
| `podcasts/PlaybackManager.swift` | Changed | Chapter origin accessors, chapter breaks for transcripts |
| `podcasts/ChaptersHeader.swift`, `NowPlayingPlayerItemViewController+Update.swift` | Changed | AI notes, sparkles |
| `podcasts/Episode Cells/EpisodeCell.swift`, `PlayerCell.swift`, `UpNextNowPlayingCell.swift` | Changed | Row indicator |

### 2.13 Known limitations

- **API key:** LLM chapters need your own Anthropic API key, and each request is billed to it. Topic placement and transcript chapters send the whole condensed transcript, about 50k characters per hour of audio.
- **iOS 26:** on-device transcripts need iOS 26 and a downloaded (or fully stream-cached) file. They only run while the app is running.
- **Length check:** the 45-second check catches inserted ads, but not ads swapped for ones of about the same length, nor different ads in different places whose lengths cancel out. Generated transcripts use the placement check instead, when the file is downloaded. The podcast's own transcript has no fingerprint, so it still relies on lengths.
- **Placement check:** probes are about 2 minutes apart, so it only knows an ad is between two of them. Ads only in the server's audio are dropped from the chapters, which only works for ads that come before the last matched probe. A file whose audio is mostly different from the reference gets no verdict, and its length is compared with the reference audio's.
- **Moving the generated transcript:** this assumes everything the file lacks is a pre-roll at 0:00 and a post-roll at the end, since the probes can't tell where before the first probe, or after the last, the difference is. If the audio missing after the last probe is in fact mid-roll, the transcript after it is early by up to that much, for at most the last couple of minutes. It's only used for files that lack audio; a file with an extra ad is still transcribed on device. The moved transcript has no music markers. The transcript view doesn't use it: it compares lengths, and transcribes on device when they differ.
- **Grey icon:** `hasGeneratedTranscript == false` can't tell "not generated yet" from "never will be".
- **No transcript at all:** these are transcribed on device when played, whether or not the file has inserted ads, since there's nothing to compare with. Show notes timestamps are then always placed again on that transcript, which costs a request even when they were right. Offline, an episode can look as if it has no transcript, so it's transcribed.
- **Podcast transcripts in the rows:** the episode row icon only knows about a podcast transcript once one has been downloaded.
- **Web pages:** show notes pages on the web, such as a "full show notes" link, aren't followed. That was decided against as brittle; transcript chapters (2.5) cover those episodes.
