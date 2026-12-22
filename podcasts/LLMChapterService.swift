import AVFoundation
import Foundation
import PocketCastsUtils

/// Builds chapters with the Anthropic Messages API, called directly. Requires an API key,
/// entered in the LLM Chapters settings screen and stored in the Keychain.
///
/// Two requests are involved:
/// - `extractChapters` reads the show notes. It returns timestamped chapters when the show
///   notes have them, or else the episode's topic list when the show notes have one without
///   timestamps.
/// - `alignTopics` places such a topic list on the timeline of the server-generated
///   transcript, so the resulting chapters share the generated chapters' reference timeline.
actor LLMChapterService {
    static let shared = LLMChapterService()

    /// What `extractChapters` found in the show notes.
    struct ShowNotesExtraction {
        /// Timestamped chapters, when the show notes have them.
        let chapters: [ChapterInfo]
        /// The episode's topics, when the show notes list or describe them without
        /// timestamps. Empty whenever `chapters` isn't.
        let topics: [String]
        /// Whether `topics` follow the episode's running order. True for a list of topics;
        /// false for topics drawn from a prose summary, which may mention them in any order.
        var topicsInOrder = true

        static let empty = ShowNotesExtraction(chapters: [], topics: [])
    }

    private static let baseURL = URL(string: "https://api.anthropic.com/v1")!
    private static let apiVersion = "2023-06-01"
    private static let fallbackBeta = "server-side-fallback-2026-07-01"

    /// Models that accept `fallbacks: "default"`. Other models either reject it or ignore it.
    private static let serverSideFallbackModels: Set<String> = ["claude-fable-5-1", "claude-opus-5-5", "claude-opus-5", "claude-sonnet-5-5"]

    // MARK: - Show notes extraction

    /// Bump when `showNotesPrompt` or `showNotesSchema` changes, so cached results are requested again.
    private static let showNotesPromptVersion = 4

    private static let showNotesPrompt = """
    You are a podcast chapter extractor. Given podcast show notes (which may be HTML or plain text), extract any chapter/timestamp information.

    For each chapter return:
    - "start_time": the timestamp exactly as written in the show notes, in HH:MM:SS or MM:SS format
    - "title": the chapter title
    - "url": a URL associated with the chapter, or null if there is none

    Rules:
    - Only include entries that have both a timestamp AND a title.
    - Ignore sponsor mentions, links, or social media handles that don't have timestamps.
    - Return an empty chapters array if no chapter timestamps are found.
    - If chapters are found but the first one does not start at 00:00, prepend {"start_time": "00:00", "title": "Intro", "url": null}.
    - Do not add a 00:00 Intro entry if no chapters were found.

    Topics:
    - Only when no chapter timestamps are found: if the show notes list the topics or segments discussed in the episode, in the order they come up (for example a bulleted rundown, or a "Topics" / "In this episode" / "We discuss" list), return them in "topics", in that order.
    - Write each topic as a short chapter title, keeping the show notes' own wording where possible.
    - A topic is a story or segment, not a list item. News rundowns often list several links or headlines about the same story (for example the same company's announcement reported by different outlets, or a launch and the reaction to it); combine those into one topic named for the story, rather than one topic per link.
    - Leave out sponsors, ads, promo codes, links, credits, calls to action, social handles, and guest bios.
    - A prose summary can also give the topics, when it names at least 3 distinct, concrete things the episode discusses (for example "we discuss why X, how Y, and whether Z; we also cover W"). Then make each one a topic, in the order the summary mentions them. Leave out the guest's bio, the umbrella theme of the whole episode, and calls to action like "tune in" or "hit play". A vague teaser that doesn't name specific discussion points gives no topics.
    - "topics_in_order": true when the topics come from a list laid out in running order, false when they come from a prose summary, whose order may not follow the episode.
    - Return an empty topics array if chapters were found, or if the show notes neither list nor describe the topics.
    """

    private static let showNotesSchema: [String: Any] = [
        "type": "object",
        "properties": [
            "chapters": [
                "type": "array",
                "items": [
                    "type": "object",
                    "properties": [
                        "start_time": ["type": "string"],
                        "title": ["type": "string"],
                        "url": ["anyOf": [["type": "string"], ["type": "null"]]]
                    ],
                    "required": ["start_time", "title", "url"],
                    "additionalProperties": false
                ]
            ],
            "topics": [
                "type": "array",
                "items": ["type": "string"]
            ],
            "topics_in_order": ["type": "boolean"]
        ],
        "required": ["chapters", "topics", "topics_in_order"],
        "additionalProperties": false
    ]

    private struct ShowNotesOutput: Decodable {
        struct Chapter: Decodable {
            let startTime: String
            let title: String
            let url: String?

            enum CodingKeys: String, CodingKey {
                case startTime = "start_time"
                case title
                case url
            }
        }

        let chapters: [Chapter]
        let topics: [String]
        let topicsInOrder: Bool?

        enum CodingKeys: String, CodingKey {
            case chapters
            case topics
            case topicsInOrder = "topics_in_order"
        }
    }

    // MARK: - Transcript alignment

    /// Bump when `alignmentPrompt`, `alignmentSchema` or the transcript formatting changes.
    private static let alignmentPromptVersion = 10

    /// Show notes need at least this many topics before they're worth aligning.
    static let minimumTopicCount = 3

    /// Consecutive transcript cues are merged into one timestamped line covering about this long.
    /// Chapter and ad boundaries snap to line starts, so this is also their precision. Each
    /// extra line only adds a timestamp, so going finer costs little.
    private static let transcriptLineInterval: TimeInterval = 10

    /// Ads shorter than this are treated as noise and dropped.
    private static let minimumAdDuration: TimeInterval = 10
    /// The longest an ad the model says runs to the end of the episode can be: a post-roll
    /// break. One starting earlier is a mistake, which would otherwise hide everything after
    /// it, so it's dropped.
    private static let maximumTrailingAdDuration: TimeInterval = 300
    /// The longest an ad can be when one of its edges wasn't found by its quote. The model
    /// sometimes gets a digit of a timestamp wrong (0:02:07 for 0:22:07), which would make
    /// an ad that hides everything between the wrong time and the right one. Such an edge is
    /// looked for this far from the other one instead, and the ad is dropped if it isn't there.
    private static let maximumUnconfirmedAdDuration: TimeInterval = 300

    /// A topic chapter shorter than this before the next chapter is folded into the one before
    /// it: it's a passing mention, or several show notes items covering one story.
    private static let minimumTopicDuration: TimeInterval = 45

    /// When the next topic starts within this long after an ad, it's moved to the end of the
    /// ad instead of the interrupted topic getting a chapter that short where it resumes.
    private static let minimumResumedDuration: TimeInterval = 30

    /// An ad starting this close to the start of the episode starts at 0:00, so the first topic
    /// doesn't keep a chapter of a second or so before it (the ad's quote is rarely at exactly 0).
    private static let leadingAdSnap: TimeInterval = 5

    /// Prefix for ad chapter titles. Keeping it fixed lets the chapter filter keywords
    /// setting deselect every ad chapter with one keyword.
    private static let adTitlePrefix = "AD:"

    /// A condensed transcript longer than this is skipped rather than sent. An hour of
    /// speech condenses to roughly 50k characters, so this only rules out extreme cases.
    private static let maxTranscriptCharacters = 600_000

    /// When the first aligned topic starts within this many seconds of the beginning, it's
    /// moved to 0:00 rather than getting an "Intro" chapter in front of it.
    private static let introThreshold: TimeInterval = 30

    private static let alignmentPrompt = """
    You place chapter markers in a podcast episode. You are given the episode's topics, numbered in the order the show notes list them, and a transcript of the episode in which every line starts with a [H:MM:SS] timestamp.

    For each topic, find the transcript line where the discussion of that topic begins, and return:
    - "topic_index": the topic's number from the list
    - "start_time": the timestamp of that transcript line, copied exactly as written without the brackets
    - "start_quote": the first 5 to 8 words of the discussion of the topic, copied exactly from the transcript, including any transcription mistakes
    - "title": a short chapter title for the topic, based on the show notes wording; don't invent new topics

    Rules:
    - Topics are usually discussed in the order listed, so start times should increase with topic_index. When the topics are marked as coming from a summary, they can come up in any order; place each where it's mainly discussed.
    - A chapter starts where the topic itself is introduced, not at an ad break, sponsor read, or housekeeping that comes before it.
    - If a topic isn't discussed, or you can't locate where it begins with reasonable confidence, leave it out rather than guessing.
    - Each topic appears at most once.
    - A topic may end with "(show notes time H:MM:SS)": where the show notes say it starts, in a version of the episode that can differ from this transcript (inserted ads shift everything after them). Use it as a hint to find the right place, but go by where the transcript shows the topic begins, and leave the time out of the title.
    """ + "\n\n" + transcriptRules

    /// How to read the music lines in a condensed transcript, and how to list its ads. Shared by
    /// the alignment and generation prompts.
    private static let transcriptRules = """
    Music:
    - The transcript may contain lines marking music detected in the audio, with how sure the detection is:
      - "[0:12:41] [music until 0:12:47, confidence 62%]": music in its own right, possibly with someone talking over it, like a show's intro, a jingle between segments, or a sting going into or out of an ad break.
      - "[0:09:37] [music bed under speech until 0:10:26, confidence 30%]": quiet background music under talking, which in podcasts usually means an ad or promo is being read. Plain conversation and news reading normally have none.
    - Use them as hints for where topics and ads start and end, together with what's being said; music alone doesn't make a topic or an ad.
    - Never use a music line's timestamp as a start_time or end_time, and never quote a music line: use the timestamp of the transcript line with the words.

    Ads:
    - Also list every ad break in "ads": sponsor reads, ad spots, and promos for other podcasts, including ones the hosts read themselves.
    - "start_time": the timestamp of the transcript line where the ad starts.
    - "start_quote": the first 5 to 8 words of the ad, copied exactly from the transcript. A line often holds the end of the episode's content and the start of the ad, so quote where the ad itself begins (for example "This episode is brought to you by").
    - "end_time": the timestamp of the first transcript line after the ad, where the episode's content resumes, or null if the ad runs to the end of the episode.
    - "end_quote": the last 5 to 8 words of the ad, copied exactly from the transcript, ending where the episode's content resumes, or null if the ad runs to the end of the episode.
    - "sponsor": the brand, product, or show being advertised, as a short name (for example "Squarespace"), or null if it isn't clear.
    - Back-to-back ads for different sponsors are separate entries. An ad break often holds two or more spots in a row.
    - The same sponsor can advertise more than once, for example before the episode and again in a break later on. List every one, even when it repeats a sponsor you've already listed.
    - Check what's said during every stretch marked as a music bed under speech: it often holds an ad.
    - The request may say how many seconds of ads were inserted into this recording. Then its ads add up to at least that long, so keep looking until you've found them.
    - Don't count the hosts' own calls to action (rate the show, join our Patreon, follow us) as ads.
    - Return an empty ads array if there are none.
    """

    private static let alignmentSchema: [String: Any] = [
        "type": "object",
        "properties": [
            "chapters": [
                "type": "array",
                "items": [
                    "type": "object",
                    "properties": [
                        "topic_index": ["type": "integer"],
                        "start_time": ["type": "string"],
                        "start_quote": ["type": "string"],
                        "title": ["type": "string"]
                    ],
                    "required": ["topic_index", "start_time", "start_quote", "title"],
                    "additionalProperties": false
                ]
            ],
            "ads": adsSchema
        ],
        "required": ["chapters", "ads"],
        "additionalProperties": false
    ]

    private static let adsSchema: [String: Any] = [
        "type": "array",
        "items": [
            "type": "object",
            "properties": [
                "start_time": ["type": "string"],
                "start_quote": ["type": "string"],
                "end_time": ["anyOf": [["type": "string"], ["type": "null"]]],
                "end_quote": ["anyOf": [["type": "string"], ["type": "null"]]],
                "sponsor": ["anyOf": [["type": "string"], ["type": "null"]]]
            ],
            "required": ["start_time", "start_quote", "end_time", "end_quote", "sponsor"],
            "additionalProperties": false
        ]
    ]

    private struct AlignmentOutput: Decodable {
        struct Chapter: Decodable {
            let topicIndex: Int
            let startTime: String
            /// Optional so responses cached before quotes were asked for still decode.
            let startQuote: String?
            let title: String

            enum CodingKeys: String, CodingKey {
                case topicIndex = "topic_index"
                case startTime = "start_time"
                case startQuote = "start_quote"
                case title
            }
        }

        struct Ad: Decodable {
            let startTime: String
            let startQuote: String?
            let endTime: String?
            let endQuote: String?
            let sponsor: String?

            enum CodingKeys: String, CodingKey {
                case startTime = "start_time"
                case startQuote = "start_quote"
                case endTime = "end_time"
                case endQuote = "end_quote"
                case sponsor
            }
        }

        let chapters: [Chapter]
        let ads: [Ad]
    }

    // MARK: - Transcript chapters

    /// Bump when `generationPrompt`, `generationSchema` or the transcript formatting changes.
    private static let generationPromptVersion = 2

    /// Episodes shorter than this don't get chapters made from their transcript.
    static let minimumGenerationDuration: TimeInterval = 10 * 60

    private static let generationPrompt = """
    You divide a podcast episode into chapters. You are given a transcript of the episode in which every line starts with a [H:MM:SS] timestamp.

    Split the episode into chapters at the main changes of topic, and return them in order. For each chapter:
    - "start_time": the timestamp of the transcript line where the chapter begins, copied exactly as written without the brackets
    - "start_quote": the first 5 to 8 words of the chapter, copied exactly from the transcript, including any transcription mistakes
    - "title": a short, specific title for what's discussed (for example "Why the enterprise roadmap was scrapped", not "Discussion" or "Part 2"), in the episode's language

    Rules:
    - Aim for chapters of about 4 to 10 minutes. A segment that stands on its own, like a listener question, can be shorter, but don't split one conversation thread into pieces.
    - The first chapter starts at the beginning and covers the introduction; title it for what it introduces, or "Intro" if it's only a greeting.
    - A chapter starts where the topic itself is introduced, not at an ad break, sponsor read, or housekeeping that comes before it.
    - Ads are not chapters: list them in "ads" instead, and don't start a chapter at one.
    - The transcript may misspell names; spell the guest's and other names as in the episode title.
    """ + "\n\n" + transcriptRules

    private static let generationSchema: [String: Any] = [
        "type": "object",
        "properties": [
            "chapters": [
                "type": "array",
                "items": [
                    "type": "object",
                    "properties": [
                        "start_time": ["type": "string"],
                        "start_quote": ["type": "string"],
                        "title": ["type": "string"]
                    ],
                    "required": ["start_time", "start_quote", "title"],
                    "additionalProperties": false
                ]
            ],
            "ads": adsSchema
        ],
        "required": ["chapters", "ads"],
        "additionalProperties": false
    ]

    private struct GenerationOutput: Decodable {
        struct Chapter: Decodable {
            let startTime: String
            let startQuote: String?
            let title: String

            enum CodingKeys: String, CodingKey {
                case startTime = "start_time"
                case startQuote = "start_quote"
                case title
            }
        }

        let chapters: [Chapter]
        let ads: [AlignmentOutput.Ad]
    }

    // MARK: - Ads

    /// Bump when `adsPrompt`, `adsOnlySchema` or the transcript formatting changes.
    private static let adsPromptVersion = 2

    private static let adsPrompt = """
    You find the ad breaks in a podcast episode. You are given a transcript of the episode in which every line starts with a [H:MM:SS] timestamp. The episode's chapters are already known, so return only its ads, as described below.
    """ + "\n\n" + transcriptRules

    private static let adsOnlySchema: [String: Any] = [
        "type": "object",
        "properties": [
            "ads": adsSchema
        ],
        "required": ["ads"],
        "additionalProperties": false
    ]

    private struct AdsOutput: Decodable {
        let ads: [AlignmentOutput.Ad]
    }

    /// One line of the condensed transcript sent for alignment.
    private struct TranscriptLine {
        let startTime: TimeInterval
        let text: String
        /// A music marker rather than words, which boundaries never snap to.
        var isMarker = false
    }

    // MARK: - Shared

    private struct MessagesResponse: Decodable {
        struct Block: Decodable {
            let type: String
            let text: String?
        }

        struct Usage: Decodable {
            let inputTokens: Int?
            let outputTokens: Int?

            enum CodingKeys: String, CodingKey {
                case inputTokens = "input_tokens"
                case outputTokens = "output_tokens"
            }
        }

        let content: [Block]
        /// The model that answered, which differs from the one asked for after a server-side fallback.
        let model: String?
        let stopReason: String?
        let usage: Usage?

        enum CodingKeys: String, CodingKey {
            case content
            case model
            case stopReason = "stop_reason"
            case usage
        }
    }

    private enum ExtractionError: LocalizedError {
        case missingAPIKey
        case httpStatus(Int, String)
        case stopReason(String)

        var errorDescription: String? {
            switch self {
            case .missingAPIKey:
                "no Anthropic API key set"
            case .httpStatus(let status, let body):
                "HTTP \(status) - \(body)"
            case .stopReason(let reason):
                "unusable response (stop_reason: \(reason))"
            }
        }
    }

    /// How long a failed request is remembered before the next chapter load may retry it.
    private static let failureRetryInterval: TimeInterval = 10 * 60

    private let cache = LLMChapterCache()

    /// Requests in progress, so loading the same episode again while one runs waits for it
    /// instead of paying for a second request. The actor re-enters across `await`, so this
    /// is what keeps concurrent loads to a single request.
    private var inFlight: [LLMChapterCache.Key: Task<LLMChapterCache.Entry?, Never>] = [:]

    /// When each recent request failed. Failures aren't cached on disk, so this stops
    /// every chapter load from re-sending a request that just failed. A request that couldn't
    /// be sent for want of a connection isn't remembered (see `isNoConnection`).
    private var recentFailures: [LLMChapterCache.Key: Date] = [:]

    /// Whether `error` means the request couldn't reach the API at all: offline, or the
    /// connection couldn't be made. A timeout or a dropped connection isn't one: the request
    /// may have reached the API, which may still be working on it, and retrying a long
    /// request on every load would cost more.
    private static func isNoConnection(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .notConnectedToInternet, .cannotFindHost, .cannotConnectToHost,
             .dnsLookupFailed, .dataNotAllowed, .internationalRoamingOff:
            return true
        default:
            return false
        }
    }

    // MARK: - Public API

    func extractChapters(episodeUUID: String, showNotes: String, episodeTitle: String?, duration: TimeInterval) async -> ShowNotesExtraction {
        let key = LLMChapterCache.Key(
            episodeUUID: episodeUUID,
            kind: .showNotes,
            model: Settings.llmChapterModel,
            version: Self.showNotesPromptVersion,
            inputs: [showNotes]
        )

        // Empty results are cached too, so show notes without chapters cost one request, not one per load.
        let entry = await cachedRequest(key) { apiKey in
            let output = try await self.requestShowNotesExtraction(apiKey: apiKey, model: key.model, showNotes: showNotes, episodeTitle: episodeTitle, duration: duration)
            let chapters = Self.cleanUp(output.chapters)
            let topics = chapters.isEmpty ? Self.cleanUp(output.topics) : []
            FileLog.shared.addMessage("LLMChapterService: extracted \(chapters.count) chapters and \(topics.count) untimed topics from show notes")
            return LLMChapterCache.Entry(key: key, chapters: chapters, topics: topics, topicsInOrder: output.topicsInOrder ?? true)
        }

        guard let entry else { return .empty }
        let topicsInOrder = entry.topicsInOrder ?? true
        Self.debugLog(
            "show notes for \(episodeUUID): \(entry.chapters.count) timestamped chapters, \(entry.topics.count) topics\(entry.topics.isEmpty ? "" : topicsInOrder ? " (listed in order)" : " (from a prose summary)")",
            body: entry.topics.enumerated().map { "\($0.offset). \($0.element)" }.joined(separator: "\n")
        )
        return ShowNotesExtraction(chapters: convert(entry.chapters, episodeDuration: duration), topics: entry.topics, topicsInOrder: topicsInOrder)
    }

    /// Places `topics` on the timeline of `transcript`, returning no chapters when too few
    /// topics could be located. `transcript` should be the server-generated transcript, so
    /// the chapters share the reference timeline that generated chapters use.
    /// - Parameters:
    ///   - topicHints: Where the show notes say each topic starts, when they give times.
    ///   - topicsInOrder: Whether the topics follow the episode's order, so a topic placed
    ///     out of order is a mistake.
    ///   - transcriptSource: Where `transcript` came from, for debug logging.
    ///   - insertedAdDuration: How much longer the file is than the server's copy, when
    ///     `transcript` is of the file and that's known. The model is told to expect at least
    ///     that much ad time. It's only a lower bound: when the server's copy has inserted ads
    ///     of its own, the difference is just the extra.
    ///
    /// The transcript is also searched with the ads-only request, whatever the alignment finds:
    /// a single request misses whole ad breaks.
    func alignTopics(episodeUUID: String, topics: [String], topicHints: [TimeInterval]? = nil, topicsInOrder: Bool = true, transcript: TranscriptModel, transcriptSource: String, insertedAdDuration: TimeInterval? = nil, placement: FingerprintTimingManager.PlacementCheck? = nil, episodeTitle: String?, duration: TimeInterval) async -> [ChapterInfo] {
        let topics = zip(topics.indices, topics).map { index, topic in
            guard let hint = topicHints?[safe: index] else { return topic }
            return "\(topic) (show notes time \(Self.timestamp(hint)))"
        }

        let lines = Self.condense(transcript)
        guard !lines.isEmpty else {
            FileLog.shared.addMessage("LLMChapterService: transcript for \(episodeUUID) has no timed lines to align against")
            return []
        }

        let transcriptText = lines.map { "[\(Self.timestamp($0.startTime))] \($0.text)" }.joined(separator: "\n")
        guard transcriptText.count <= Self.maxTranscriptCharacters else {
            FileLog.shared.addMessage("LLMChapterService: transcript for \(episodeUUID) is too long to align (\(transcriptText.count) characters)")
            return []
        }

        let key = LLMChapterCache.Key(
            episodeUUID: episodeUUID,
            kind: .transcriptAligned,
            model: Settings.llmChapterModel,
            version: Self.alignmentPromptVersion,
            inputs: topics + [transcriptText, topicsInOrder ? "ordered" : "unordered"] + (Self.insertedAdsNote(insertedAdDuration).map { [$0] } ?? [])
        )

        Self.debugLog("""
            aligning \(episodeUUID) "\(episodeTitle ?? "")" with \(key.model): \(topics.count) topics, \
            \(transcriptSource) transcript, \(transcript.cues.count) cues condensed to \(lines.count) lines with \(transcript.music.count) music markers (\(transcriptText.count) characters), \
            transcript spans \(Self.timestamp(lines.first?.startTime ?? 0))-\(Self.timestamp(transcript.cues.last?.endTime ?? 0)), \
            episode duration \(duration > 0 ? Self.timestamp(duration) : "unknown"), \
            inserted ads \(insertedAdDuration.map { "about \(Int($0))s" } ?? "unknown")
            """)
        Self.debugLog("topics sent", body: topics.enumerated().map { "\($0.offset). \($0.element)" }.joined(separator: "\n"))
        Self.debugLog("transcript sent", body: transcriptText)

        // Only the model's response is cached; turning it into chapters happens on every load,
        // so changes to that processing apply to cached episodes without a new request.
        let entry = await cachedRequest(key) { apiKey in
            let (_, rawResponse) = try await self.requestAlignment(apiKey: apiKey, model: key.model, topics: topics, topicsInOrder: topicsInOrder, transcriptText: transcriptText, insertedAdDuration: insertedAdDuration, episodeTitle: episodeTitle)
            return LLMChapterCache.Entry(key: key, chapters: [], rawResponse: rawResponse)
        }

        guard let rawResponse = entry?.rawResponse else { return [] }
        Self.debugLog("model response", body: rawResponse)
        guard let output = try? JSONDecoder().decode(AlignmentOutput.self, from: Data(rawResponse.utf8)) else {
            FileLog.shared.addMessage("LLMChapterService: cached alignment response for \(episodeUUID) doesn't decode")
            return []
        }

        let ads = output.ads + (await separatelyFoundAds(episodeUUID: episodeUUID, transcriptText: transcriptText, transcriptSource: transcriptSource, insertedAdDuration: insertedAdDuration, episodeTitle: episodeTitle))

        return place(output.chapters, ads: ads, topicCount: topics.count, inOrder: topicsInOrder, lines: lines, transcript: transcript, placement: placement, duration: duration, summary: "aligned", from: "\(topics.count) topics")
    }

    /// Chapters made from `transcript` alone, for an episode whose show notes don't list its
    /// topics: the model splits it at the main changes of topic and finds its ads. Returns
    /// nothing when it fails or too few chapters can be placed. `transcript` should be on the
    /// playback timeline (an on-device transcript, or a podcast's own that matches the file).
    /// Ads are also searched for with the ads-only request, as in `alignTopics`.
    func generateChapters(episodeUUID: String, transcript: TranscriptModel, transcriptSource: String, episodeTitle: String?, duration: TimeInterval) async -> [ChapterInfo] {
        let lines = Self.condense(transcript)
        guard !lines.isEmpty else {
            FileLog.shared.addMessage("LLMChapterService: transcript for \(episodeUUID) has no timed lines to make chapters from")
            return []
        }

        let transcriptText = lines.map { "[\(Self.timestamp($0.startTime))] \($0.text)" }.joined(separator: "\n")
        guard transcriptText.count <= Self.maxTranscriptCharacters else {
            FileLog.shared.addMessage("LLMChapterService: transcript for \(episodeUUID) is too long to make chapters from (\(transcriptText.count) characters)")
            return []
        }

        let key = LLMChapterCache.Key(
            episodeUUID: episodeUUID,
            kind: .transcriptGenerated,
            model: Settings.llmChapterModel,
            version: Self.generationPromptVersion,
            inputs: [episodeTitle ?? "", transcriptText]
        )

        Self.debugLog("""
            making chapters for \(episodeUUID) "\(episodeTitle ?? "")" with \(key.model) from the \(transcriptSource) transcript: \
            \(transcript.cues.count) cues condensed to \(lines.count) lines with \(transcript.music.count) music markers (\(transcriptText.count) characters), \
            episode duration \(duration > 0 ? Self.timestamp(duration) : "unknown")
            """)
        Self.debugLog("transcript sent", body: transcriptText)

        let entry = await cachedRequest(key) { apiKey in
            let (_, rawResponse) = try await self.requestGeneration(apiKey: apiKey, model: key.model, transcriptText: transcriptText, episodeTitle: episodeTitle)
            return LLMChapterCache.Entry(key: key, chapters: [], rawResponse: rawResponse)
        }

        guard let rawResponse = entry?.rawResponse else { return [] }
        Self.debugLog("model response", body: rawResponse)
        guard let output = try? JSONDecoder().decode(GenerationOutput.self, from: Data(rawResponse.utf8)) else {
            FileLog.shared.addMessage("LLMChapterService: cached chapters response for \(episodeUUID) doesn't decode")
            return []
        }

        // Placed like topics listed in this order, so a chapter placed out of order is dropped.
        let chapters = output.chapters.enumerated().map { index, chapter in
            AlignmentOutput.Chapter(topicIndex: index, startTime: chapter.startTime, startQuote: chapter.startQuote, title: chapter.title)
        }
        let ads = output.ads + (await separatelyFoundAds(episodeUUID: episodeUUID, transcriptText: transcriptText, transcriptSource: transcriptSource, episodeTitle: episodeTitle))
        return place(chapters, ads: ads, topicCount: chapters.count, inOrder: true, lines: lines, transcript: transcript, duration: duration, summary: "made", from: "the transcript")
    }

    /// `chapters` with ad chapters added, found in `transcript`, for chapters that are already
    /// right but don't mark the ads: show notes timestamps, when the file matches the
    /// publisher's audio. `transcript` must be on the same timeline as `chapters`. The
    /// chapters themselves don't move, except one starting just after an ad, which starts at
    /// its end instead. Returns `chapters` unchanged when there are no ads or the request fails.
    func addAds(to chapters: [ChapterInfo], episodeUUID: String, transcript: TranscriptModel, transcriptSource: String, episodeTitle: String?, duration: TimeInterval) async -> [ChapterInfo] {
        let lines = Self.condense(transcript)
        let transcriptText = lines.map { "[\(Self.timestamp($0.startTime))] \($0.text)" }.joined(separator: "\n")
        guard !lines.isEmpty, transcriptText.count <= Self.maxTranscriptCharacters else {
            FileLog.shared.addMessage("LLMChapterService: transcript for \(episodeUUID) can't be searched for ads (\(lines.count) lines, \(transcriptText.count) characters)")
            return chapters
        }

        Self.debugLog("""
            finding ads in \(episodeUUID) "\(episodeTitle ?? "")" with \(Settings.llmChapterModel) for \(chapters.count) show notes chapters, \
            \(transcriptSource) transcript: \(lines.count) lines with \(transcript.music.count) music markers (\(transcriptText.count) characters)
            """)
        Self.debugLog("transcript sent", body: transcriptText)

        guard let modelAds = await findAds(episodeUUID: episodeUUID, transcriptText: transcriptText, episodeTitle: episodeTitle) else {
            return chapters
        }

        let lineStarts = lines.filter { !$0.isMarker }.map(\.startTime)
        let ads = Self.placeAds(modelAds, lineStarts: lineStarts, quotes: QuoteLocator(transcript: transcript))
        guard !ads.isEmpty else {
            FileLog.shared.addMessage("LLMChapterService: no ads found in \(episodeUUID) (model returned \(modelAds.count))")
            return chapters
        }

        let existing = chapters.map { LLMChapterCache.Entry.CachedChapter(startTime: $0.startTime.seconds, title: $0.title, url: $0.url) }
        // The show notes chose these chapters, so only the slivers left between back-to-back
        // ads are removed, not short chapters of their own.
        let withAds = Self.removeShortChapters(Self.insertAds(ads, into: existing), minimumTopicDuration: 0)
        FileLog.shared.addMessage("LLMChapterService: added \(ads.count) ad chapters from \(modelAds.count) ads to \(chapters.count) show notes chapters")
        Self.debugLog("final chapters", body: withAds.map { "\(Self.timestamp($0.startTime))  \($0.title)" }.joined(separator: "\n"))
        return convert(withAds, episodeDuration: duration)
    }

    /// The ads-only request's ads, to add to the ones a chapters request found in the same
    /// transcript: a single request misses whole ad breaks, so they're searched for twice.
    /// Ads both requests found overlap, and are merged when they're placed.
    private func separatelyFoundAds(episodeUUID: String, transcriptText: String, transcriptSource: String, insertedAdDuration: TimeInterval? = nil, episodeTitle: String?) async -> [AlignmentOutput.Ad] {
        Self.debugLog("searching the \(transcriptSource) transcript of \(episodeUUID) for ads with the ads-only request too")
        return await findAds(episodeUUID: episodeUUID, transcriptText: transcriptText, insertedAdDuration: insertedAdDuration, episodeTitle: episodeTitle) ?? []
    }

    /// The ads the ads-only request finds in `transcriptText`, or nil when it fails.
    private func findAds(episodeUUID: String, transcriptText: String, insertedAdDuration: TimeInterval? = nil, episodeTitle: String?) async -> [AlignmentOutput.Ad]? {
        let note = Self.insertedAdsNote(insertedAdDuration)
        let key = LLMChapterCache.Key(
            episodeUUID: episodeUUID,
            kind: .transcriptAds,
            model: Settings.llmChapterModel,
            version: Self.adsPromptVersion,
            inputs: [transcriptText] + (note.map { [$0] } ?? [])
        )

        let entry = await cachedRequest(key) { apiKey in
            let (_, rawResponse) = try await self.requestAds(apiKey: apiKey, model: key.model, transcriptText: transcriptText, insertedAdDuration: insertedAdDuration, episodeTitle: episodeTitle)
            return LLMChapterCache.Entry(key: key, chapters: [], rawResponse: rawResponse)
        }

        guard let rawResponse = entry?.rawResponse else { return nil }
        Self.debugLog("ads model response", body: rawResponse)
        guard let output = try? JSONDecoder().decode(AdsOutput.self, from: Data(rawResponse.utf8)) else {
            FileLog.shared.addMessage("LLMChapterService: cached ads response for \(episodeUUID) doesn't decode")
            return nil
        }
        return output.ads
    }

    /// Tells the model how much ad time was inserted into the file, when that's known. The
    /// figure is a lower bound (see `alignTopics`), which the prompts treat it as.
    private static func insertedAdsNote(_ insertedAdDuration: TimeInterval?) -> String? {
        guard let insertedAdDuration, insertedAdDuration > 0 else { return nil }
        return "Inserted ads: about \(Int(insertedAdDuration.rounded())) seconds of ads were inserted into this recording, on top of any ads read in the original episode."
    }

    /// Places the model's chapters and ads on the transcript's text and turns them into
    /// chapters, logging how it went.
    private func place(_ placed: [AlignmentOutput.Chapter], ads modelAds: [AlignmentOutput.Ad], topicCount: Int, inOrder: Bool, lines: [TranscriptLine], transcript: TranscriptModel, placement: FingerprintTimingManager.PlacementCheck? = nil, duration: TimeInterval, summary: String, from source: String) -> [ChapterInfo] {
        let lineStarts = lines.filter { !$0.isMarker }.map(\.startTime)
        let quotes = QuoteLocator(transcript: transcript)
        let topicChapters = Self.placeTopics(placed, topicCount: topicCount, inOrder: inOrder, lineStarts: lineStarts, quotes: quotes)
        // Ads only make sense around topics that were placed; without them, fall back entirely.
        var ads = topicChapters.isEmpty ? [] : Self.placeAds(modelAds, lineStarts: lineStarts, quotes: quotes)
        if let placement {
            ads = Self.removeAdsMissingFromFile(ads, placement: placement, duration: duration)
        }
        if topicChapters.isEmpty, !modelAds.isEmpty {
            Self.debugLog("ignoring \(modelAds.count) ads because no topic chapters survived")
        }
        let chapters = Self.removeShortChapters(Self.insertAds(ads, into: topicChapters))
        FileLog.shared.addMessage("LLMChapterService: \(summary) \(topicChapters.count) chapters from \(source) (model returned \(placed.count)) with \(ads.count) ad chapters from \(modelAds.count) ads")
        Self.debugLog("final chapters", body: chapters.map { "\(Self.timestamp($0.startTime))  \($0.title)" }.joined(separator: "\n"))
        return convert(chapters, episodeDuration: duration)
    }

    /// Runs a real extraction without reading or writing the cache, and throws instead of
    /// returning an empty list, so the settings screen can show what went wrong.
    func testExtraction(showNotes: String, episodeTitle: String?, duration: TimeInterval) async throws -> [ChapterInfo] {
        guard let apiKey = Settings.llmChapterAPIKey else { throw ExtractionError.missingAPIKey }

        let output = try await requestShowNotesExtraction(apiKey: apiKey, model: Settings.llmChapterModel, showNotes: showNotes, episodeTitle: episodeTitle, duration: duration)
        return convert(Self.cleanUp(output.chapters), episodeDuration: duration)
    }

    // MARK: - Caching

    /// Returns the cached entry for `key`, or runs `perform` and caches what it returns.
    /// Returns nil when there's no API key or the request failed, which isn't cached.
    private func cachedRequest(_ key: LLMChapterCache.Key, perform: @escaping (_ apiKey: String) async throws -> LLMChapterCache.Entry) async -> LLMChapterCache.Entry? {
        let label = "\(key.kind.rawValue) for \(key.episodeUUID)"

        if let cached = cache.load(key) {
            FileLog.shared.addMessage("LLMChapterService: returning cached \(label) (\(cached.chapters.count) chapters, \(cached.topics.count) topics)")
            Self.debugLog("cache hit for \(label): no request sent, the logs below come from the cached response")
            return cached
        }

        if let failedAt = recentFailures[key], Date().timeIntervalSince(failedAt) < Self.failureRetryInterval {
            FileLog.shared.addMessage("LLMChapterService: skipping \(label), request failed \(Int(Date().timeIntervalSince(failedAt)))s ago")
            return nil
        }

        // A missing key isn't remembered as a failure, so entering one takes effect on the next load.
        guard let apiKey = Settings.llmChapterAPIKey else {
            FileLog.shared.addMessage("LLMChapterService: error - \(ExtractionError.missingAPIKey.localizedDescription)")
            return nil
        }

        let task: Task<LLMChapterCache.Entry?, Never>
        if let existing = inFlight[key] {
            task = existing
        } else {
            task = Task {
                defer { self.inFlight[key] = nil }
                do {
                    let entry = try await perform(apiKey)
                    self.recentFailures[key] = nil
                    self.cache.save(entry, kind: key.kind)
                    return entry
                } catch {
                    FileLog.shared.addMessage("LLMChapterService: error (\(label)) - \(error.localizedDescription)")
                    // Without a connection the request never reached the API, so the next load
                    // can try again as soon as there's one.
                    if !Self.isNoConnection(error) {
                        self.recentFailures[key] = Date()
                    }
                    return nil
                }
            }
            inFlight[key] = task
        }

        return await task.value
    }

    // MARK: - Requests

    private func requestShowNotesExtraction(apiKey: String, model: String, showNotes: String, episodeTitle: String?, duration: TimeInterval) async throws -> ShowNotesOutput {
        var userParts: [String] = []
        if let episodeTitle {
            userParts.append("Episode: \(episodeTitle)")
        }
        if duration > 0 {
            userParts.append("Episode duration: \(Int(duration) / 60):\(String(format: "%02d", Int(duration) % 60))")
        }
        userParts.append("Show notes:\n\n\(showNotes)")

        // Thinking on current models can make even a low-effort request take a while.
        return try await sendMessage(
            apiKey: apiKey,
            model: model,
            system: Self.showNotesPrompt,
            user: userParts.joined(separator: "\n"),
            schema: Self.showNotesSchema,
            effort: "low",
            timeout: 90
        ).output
    }

    private func requestAlignment(apiKey: String, model: String, topics: [String], topicsInOrder: Bool, transcriptText: String, insertedAdDuration: TimeInterval?, episodeTitle: String?) async throws -> (output: AlignmentOutput, rawText: String) {
        var userParts: [String] = []
        if let episodeTitle {
            userParts.append("Episode: \(episodeTitle)")
        }
        let topicsHeading = topicsInOrder ? "Topics:" : "Topics (from a summary of the episode, so they may come up in any order):"
        userParts.append(topicsHeading + "\n" + topics.enumerated().map { "\($0.offset). \($0.element)" }.joined(separator: "\n"))
        if let note = Self.insertedAdsNote(insertedAdDuration) {
            userParts.append(note)
        }
        userParts.append("Transcript:\n\(transcriptText)")

        // Reading a whole transcript is a much larger request than the show notes, so it
        // gets more effort and a longer timeout.
        return try await sendMessage(
            apiKey: apiKey,
            model: model,
            system: Self.alignmentPrompt,
            user: userParts.joined(separator: "\n\n"),
            schema: Self.alignmentSchema,
            effort: "medium",
            timeout: 180
        )
    }

    private func requestGeneration(apiKey: String, model: String, transcriptText: String, episodeTitle: String?) async throws -> (output: GenerationOutput, rawText: String) {
        var userParts: [String] = []
        if let episodeTitle {
            userParts.append("Episode: \(episodeTitle)")
        }
        userParts.append("Transcript:\n\(transcriptText)")

        return try await sendMessage(
            apiKey: apiKey,
            model: model,
            system: Self.generationPrompt,
            user: userParts.joined(separator: "\n\n"),
            schema: Self.generationSchema,
            effort: "medium",
            timeout: 180
        )
    }

    private func requestAds(apiKey: String, model: String, transcriptText: String, insertedAdDuration: TimeInterval?, episodeTitle: String?) async throws -> (output: AdsOutput, rawText: String) {
        var userParts: [String] = []
        if let episodeTitle {
            userParts.append("Episode: \(episodeTitle)")
        }
        if let note = Self.insertedAdsNote(insertedAdDuration) {
            userParts.append(note)
        }
        userParts.append("Transcript:\n\(transcriptText)")

        return try await sendMessage(
            apiKey: apiKey,
            model: model,
            system: Self.adsPrompt,
            user: userParts.joined(separator: "\n\n"),
            schema: Self.adsOnlySchema,
            effort: "medium",
            timeout: 180
        )
    }

    /// Sends one structured-output request and decodes its JSON text as `Output`, returning
    /// the raw text alongside it.
    private func sendMessage<Output: Decodable>(apiKey: String, model: String, system: String, user: String, schema: [String: Any], effort: String, timeout: TimeInterval) async throws -> (output: Output, rawText: String) {
        var body: [String: Any] = [
            "model": model,
            "max_tokens": 16000,
            "system": system,
            "messages": [["role": "user", "content": user]],
            "output_config": [
                "effort": effort,
                "format": ["type": "json_schema", "schema": schema]
            ]
        ]

        var request = Self.request(url: Self.baseURL.appendingPathComponent("messages"), apiKey: apiKey, timeout: timeout)
        if Self.serverSideFallbackModels.contains(model) {
            body["fallbacks"] = "default"
            request.setValue(Self.fallbackBeta, forHTTPHeaderField: "anthropic-beta")
        }
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let requestStart = Date()
        let (data, response) = try await URLSession.shared.data(for: request)
        try Self.checkStatus(response, data: data)

        let message = try JSONDecoder().decode(MessagesResponse.self, from: data)
        let respondingModel = message.model ?? "unknown model"
        // The response names a dated snapshot of the model asked for, which isn't a fallback.
        if let actual = message.model, !actual.hasPrefix(model) {
            FileLog.shared.addMessage("LLMChapterService: \(model) fell back to \(actual)")
        }
        Self.debugLog("""
            \(respondingModel) (asked for \(model)) responded in \(String(format: "%.1f", Date().timeIntervalSince(requestStart)))s, \
            stop_reason: \(message.stopReason ?? "none"), \
            tokens in/out: \(message.usage?.inputTokens.map(String.init) ?? "?")/\(message.usage?.outputTokens.map(String.init) ?? "?"), \
            blocks: \(message.content.map(\.type).joined(separator: ","))
            """)
        // A refusal or truncated response may not match the schema, so don't try to parse it.
        guard message.stopReason == "end_turn" else {
            throw ExtractionError.stopReason(message.stopReason ?? "none")
        }

        // Thinking blocks come back alongside the text, so only read the text blocks.
        let text = message.content.filter { $0.type == "text" }.compactMap(\.text).joined()
        do {
            return (try JSONDecoder().decode(Output.self, from: Data(text.utf8)), text)
        } catch {
            FileLog.shared.addMessage("LLMChapterService: failed to parse response: \(text)")
            throw error
        }
    }

    // MARK: - Processing

    /// Converts timestamps to seconds, then sorts and removes duplicates. Chapters past the
    /// end of the episode are dropped in `convert`, since the duration may not be known yet.
    private static func cleanUp(_ chapters: [ShowNotesOutput.Chapter]) -> [LLMChapterCache.Entry.CachedChapter] {
        var seen = Set<String>()
        return chapters
            .compactMap { chapter -> LLMChapterCache.Entry.CachedChapter? in
                guard let startTime = seconds(fromTimestamp: chapter.startTime) else { return nil }
                return LLMChapterCache.Entry.CachedChapter(startTime: startTime, title: chapter.title, url: chapter.url)
            }
            .sorted { $0.startTime < $1.startTime }
            .filter { seen.insert("\($0.startTime)|\($0.title)").inserted }
    }

    /// Trims topics and drops blank or repeated ones, keeping their order.
    private static func cleanUp(_ topics: [String]) -> [String] {
        var seen = Set<String>()
        return topics
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }

    /// Merges transcript cues into lines covering about `transcriptLineInterval` each, which
    /// keeps the request small while leaving start times precise enough for chapters.
    ///
    /// Detected music becomes marker lines of its own ("[music until H:MM:SS]"), and a line
    /// ends where music starts or stops, so the words on either side of a jingle or around
    /// an ad's music bed start lines the model can point at.
    private static func condense(_ transcript: TranscriptModel) -> [TranscriptLine] {
        let text = transcript.attributedText.string as NSString
        var lines: [TranscriptLine] = []
        var lineStart: TimeInterval?
        var lineText: [String] = []

        func flush() {
            if let lineStart, !lineText.isEmpty {
                lines.append(TranscriptLine(startTime: lineStart, text: lineText.joined(separator: " ")))
            }
            lineStart = nil
            lineText = []
        }

        let music = transcript.music.sorted { $0.range.lowerBound < $1.range.lowerBound }
        var nextMusic = 0
        // Music starts and ends not yet passed: each ends the current line.
        var boundaries = music.flatMap { [$0.range.lowerBound, $0.range.upperBound] }.sorted()[...]

        for cue in transcript.cues.sorted(by: { $0.startTime < $1.startTime }) {
            guard NSMaxRange(cue.characterRange) <= text.length else { continue }
            let cueText = text.substring(with: cue.characterRange)
                .components(separatedBy: .whitespacesAndNewlines)
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            guard !cueText.isEmpty else { continue }

            if let boundary = boundaries.first, boundary <= cue.startTime {
                flush()
                while let first = boundaries.first, first <= cue.startTime {
                    boundaries.removeFirst()
                }
            }
            while nextMusic < music.count, music[nextMusic].range.lowerBound <= cue.startTime {
                flush()
                lines.append(musicLine(music[nextMusic]))
                nextMusic += 1
            }

            if let start = lineStart, cue.startTime - start >= transcriptLineInterval {
                flush()
            }
            if lineStart == nil {
                lineStart = cue.startTime
            }
            lineText.append(cueText)
        }
        flush()
        lines += music[nextMusic...].map(musicLine)

        return lines
    }

    private static func musicLine(_ music: TranscriptMusic) -> TranscriptLine {
        let confidence = music.confidence.map { ", confidence \(Int(($0 * 100).rounded()))%" } ?? ""
        let kind = music.isBed ? "music bed under speech" : "music"
        return TranscriptLine(startTime: music.range.lowerBound, text: "[\(kind) until \(timestamp(music.range.upperBound))\(confidence)]", isMarker: true)
    }

    /// Turns the model's placements into chapters, distrusting it where it's cheap to check:
    /// times move to where the quoted words are, or else snap to the nearest transcript
    /// line, out-of-range topics and repeats are
    /// dropped, and the chapters must follow the show notes order. Returns nothing when fewer
    /// than half the topics survive, so the caller falls back to the generated chapters.
    private static func placeTopics(_ placed: [AlignmentOutput.Chapter], topicCount: Int, inOrder: Bool, lineStarts: [TimeInterval], quotes: QuoteLocator) -> [LLMChapterCache.Entry.CachedChapter] {
        var seenTopics = Set<Int>()
        var decisions: [String] = []
        let candidates = placed
            .compactMap { chapter -> (topic: Int, startTime: TimeInterval, title: String)? in
                let title = chapter.title.trimmingCharacters(in: .whitespacesAndNewlines)
                let description = "topic \(chapter.topicIndex) at \(chapter.startTime) \"\(title)\""
                guard (0..<topicCount).contains(chapter.topicIndex) else {
                    decisions.append("DROP \(description): topic index out of range")
                    return nil
                }
                guard !title.isEmpty else {
                    decisions.append("DROP \(description): empty title")
                    return nil
                }
                guard let time = seconds(fromTimestamp: chapter.startTime),
                      let snapped = lineStarts.min(by: { abs($0 - time) < abs($1 - time) }) else {
                    decisions.append("DROP \(description): unparseable timestamp")
                    return nil
                }
                guard seenTopics.insert(chapter.topicIndex).inserted else {
                    decisions.append("DROP \(description): topic already placed")
                    return nil
                }
                let (start, method) = refine(snapped, quote: chapter.startQuote, edge: .start, quotes: quotes)
                decisions.append("ok   \(description) -> \(timestamp(start)) (\(method))")
                return (chapter.topicIndex, start, title)
            }
            .sorted { $0.topic < $1.topic }

        // Topics from a summary have no order to check: keep each at its own time, dropping
        // only ones placed at the same time as an earlier topic.
        guard inOrder else {
            var seenTimes = Set<TimeInterval>()
            let byTime = candidates.sorted { $0.startTime < $1.startTime }.filter { seenTimes.insert($0.startTime).inserted }
            decisions += candidates.filter { candidate in !byTime.contains { $0.topic == candidate.topic } }
                .map { "DROP topic \($0.topic) at \(timestamp($0.startTime)) \"\($0.title)\": same time as another topic" }
            debugLog("topic placement, any order (\(byTime.count) kept of \(placed.count) returned, \(topicCount) sent)", body: decisions.joined(separator: "\n"))
            return finishPlacement(byTime, topicCount: topicCount)
        }

        // Keep the longest run whose start times increase in topic order. One misplaced
        // topic then costs only that chapter, instead of every chapter after it.
        var runLength = [Int](repeating: 1, count: candidates.count)
        var previous = [Int](repeating: -1, count: candidates.count)
        for i in candidates.indices {
            for j in 0..<i where candidates[j].startTime < candidates[i].startTime && runLength[j] + 1 > runLength[i] {
                runLength[i] = runLength[j] + 1
                previous[i] = j
            }
        }
        var ordered: [(topic: Int, startTime: TimeInterval, title: String)] = []
        var index = runLength.indices.max { runLength[$0] < runLength[$1] } ?? -1
        while index >= 0 {
            ordered.insert(candidates[index], at: 0)
            index = previous[index]
        }

        let outOfOrder = candidates.filter { candidate in !ordered.contains { $0.topic == candidate.topic } }
        decisions += outOfOrder.map { "DROP topic \($0.topic) at \(timestamp($0.startTime)) \"\($0.title)\": out of order with the other topics" }
        debugLog("topic placement (\(ordered.count) kept of \(placed.count) returned, \(topicCount) sent)", body: decisions.joined(separator: "\n"))

        return finishPlacement(ordered, topicCount: topicCount)
    }

    /// Turns placed topics, sorted by time, into chapters: nothing when fewer than half the
    /// topics were placed, and otherwise starting at 0:00, with an "Intro" when the first
    /// topic starts later.
    private static func finishPlacement(_ ordered: [(topic: Int, startTime: TimeInterval, title: String)], topicCount: Int) -> [LLMChapterCache.Entry.CachedChapter] {
        let minimumPlaced = max(2, (topicCount + 1) / 2)
        guard ordered.count >= minimumPlaced else {
            FileLog.shared.addMessage("LLMChapterService: only \(ordered.count) of \(topicCount) topics placed in order, need \(minimumPlaced)")
            return []
        }

        var chapters = ordered.map { LLMChapterCache.Entry.CachedChapter(startTime: $0.startTime, title: $0.title, url: nil) }
        if let first = chapters.first {
            if first.startTime <= introThreshold {
                chapters[0] = LLMChapterCache.Entry.CachedChapter(startTime: 0, title: first.title, url: nil)
            } else {
                chapters.insert(LLMChapterCache.Entry.CachedChapter(startTime: 0, title: "Intro", url: nil), at: 0)
            }
        }
        return chapters
    }

    private struct PlacedAd {
        var startTime: TimeInterval
        /// Where content resumes, or nil when the ad runs to the end of the episode.
        var endTime: TimeInterval?
        var sponsors: [String]

        var title: String {
            sponsors.isEmpty ? LLMChapterService.adTitlePrefix : "\(LLMChapterService.adTitlePrefix) \(sponsors.joined(separator: ", "))"
        }
    }

    /// Snaps ads to transcript lines, merges ones that overlap or share a start, then drops
    /// ones that are still too short.
    ///
    /// Merging comes first because back-to-back ads often snap to the same transcript line
    /// (a line covers about `transcriptLineInterval`), which leaves the first one with no
    /// length of its own. Dropping it would lose a real ad.
    private static func placeAds(_ ads: [AlignmentOutput.Ad], lineStarts: [TimeInterval], quotes: QuoteLocator) -> [PlacedAd] {
        func snap(_ timestamp: String) -> TimeInterval? {
            guard let time = seconds(fromTimestamp: timestamp) else { return nil }
            return lineStarts.min { abs($0 - time) < abs($1 - time) }
        }

        let lastLineStart = lineStarts.last ?? 0
        var decisions: [String] = []
        let candidates = ads
            .compactMap { ad -> PlacedAd? in
                let description = "ad \(ad.startTime)-\(ad.endTime ?? "end") sponsor: \(ad.sponsor ?? "nil")"
                guard let snappedStart = snap(ad.startTime) else {
                    decisions.append("DROP \(description): unparseable start")
                    return nil
                }
                // An entry with nothing to place it by is a placeholder for "no ads", which the
                // model sometimes returns instead of an empty array.
                let hasStartQuote = !(ad.startQuote?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                let hasSponsor = !(ad.sponsor?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                guard hasStartQuote || hasSponsor else {
                    decisions.append("DROP \(description): no start quote or sponsor")
                    return nil
                }
                if let endTime = ad.endTime, snap(endTime) == nil {
                    decisions.append("note \(description): unparseable end, treating as running to the end")
                }
                var snappedEnd = ad.endTime.flatMap(snap)
                // An ad ending on the last line runs to the end: there's nothing to resume.
                if let resume = snappedEnd, resume >= lastLineStart {
                    snappedEnd = nil
                }
                if snappedEnd == nil, lastLineStart - snappedStart > maximumTrailingAdDuration {
                    decisions.append("DROP \(description): runs to the end from more than \(Int(maximumTrailingAdDuration))s before it")
                    return nil
                }

                var (start, startMethod) = refine(snappedStart, quote: ad.startQuote, edge: .start, quotes: quotes)
                var end: TimeInterval?
                var endMethod = "end"
                if let snappedEnd {
                    let refined = refine(snappedEnd, quote: ad.endQuote, edge: .end, quotes: quotes)
                    end = refined.0
                    endMethod = refined.1
                }

                if let resume = end, resume - start > maximumUnconfirmedAdDuration, startMethod != quoteMethod || endMethod != quoteMethod {
                    if startMethod != quoteMethod, endMethod == quoteMethod,
                       let quote = ad.startQuote, !quote.isEmpty,
                       let found = quotes.time(of: quote, edge: .start, near: resume, within: (resume - maximumUnconfirmedAdDuration)...resume), found < resume {
                        start = found
                        startMethod = "quote near the end"
                    } else if endMethod != quoteMethod, startMethod == quoteMethod,
                              let quote = ad.endQuote, !quote.isEmpty,
                              let found = quotes.time(of: quote, edge: .end, near: start, within: start...(start + maximumUnconfirmedAdDuration)), found > start {
                        end = found
                        endMethod = "quote near the start"
                    } else {
                        decisions.append("DROP \(description): \(timestamp(start))-\(timestamp(resume)) is longer than \(Int(maximumUnconfirmedAdDuration))s without both quotes found (start \(startMethod), end \(endMethod))")
                        return nil
                    }
                }

                let sponsor = ad.sponsor?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                decisions.append("snap \(description) -> \(timestamp(start))-\(end.map(timestamp) ?? "end") (start \(startMethod), end \(endMethod))")
                return PlacedAd(startTime: start, endTime: end, sponsors: sponsor.isEmpty ? [] : [sponsor])
            }
            .sorted { $0.startTime < $1.startTime }

        var merged: [PlacedAd] = []
        for ad in candidates {
            if var previous = merged.last, ad.startTime == previous.startTime || ad.startTime < (previous.endTime ?? .infinity) {
                let endTime: TimeInterval? = if let previousEnd = previous.endTime, let adEnd = ad.endTime { max(previousEnd, adEnd) } else { nil }
                decisions.append("MERGE \(ad.title) at \(timestamp(ad.startTime)) into \(previous.title) at \(timestamp(previous.startTime))")
                previous.endTime = endTime
                previous.sponsors += ad.sponsors.filter { !previous.sponsors.contains($0) }
                merged[merged.count - 1] = previous
                continue
            }
            merged.append(ad)
        }

        let placed = merged.filter { ad in
            guard let end = ad.endTime, end - ad.startTime < minimumAdDuration else {
                decisions.append("ok   \(ad.title) \(timestamp(ad.startTime))-\(ad.endTime.map(timestamp) ?? "end")")
                return true
            }
            decisions.append("DROP \(ad.title) \(timestamp(ad.startTime))-\(timestamp(end)): shorter than \(Int(minimumAdDuration))s")
            return false
        }
        debugLog("ad placement (\(placed.count) ad chapters from \(ads.count) ads returned)", body: decisions.isEmpty ? "model returned no ads" : decisions.joined(separator: "\n"))
        return placed
    }

    /// Drops the ads that are only in the reference audio, for chapters placed on a transcript
    /// of it (the generated one) when the listener's file has different inserted ads. Such an
    /// ad isn't in the file, so its chapter would map onto the file as almost nothing, and the
    /// chapters around it would be squeezed.
    private static func removeAdsMissingFromFile(_ ads: [PlacedAd], placement: FingerprintTimingManager.PlacementCheck, duration: TimeInterval) -> [PlacedAd] {
        var decisions: [String] = []
        let kept = ads.filter { ad in
            let end = ad.endTime ?? duration
            let description = "\(ad.title) \(timestamp(ad.startTime))-\(timestamp(end))"
            guard placement.isMissingFromFile(referenceStart: ad.startTime, referenceEnd: end) == true else {
                decisions.append("ok   \(description)")
                return true
            }
            decisions.append("DROP \(description): only in the server's audio")
            return false
        }
        debugLog("ads checked against the file's placement (\(placement.summary))", body: decisions.isEmpty ? "no ads" : decisions.joined(separator: "\n"))
        return kept
    }

    /// Adds ad chapters to the topic chapters. A topic the model started inside an ad moves
    /// to where the ad ends, and a topic an ad interrupts gets a chapter where it resumes,
    /// so the content after an ad is never counted as part of the ad.
    private static func insertAds(_ ads: [PlacedAd], into topics: [LLMChapterCache.Entry.CachedChapter]) -> [LLMChapterCache.Entry.CachedChapter] {
        var chapters = topics
        for var ad in ads {
            if ad.startTime < leadingAdSnap {
                ad.startTime = 0
            }
            let adEnd = ad.endTime ?? .infinity
            let isInsideAd: (LLMChapterCache.Entry.CachedChapter) -> Bool = { $0.startTime >= ad.startTime && $0.startTime < adEnd }
            let inside = chapters.filter(isInsideAd)
            chapters.removeAll(where: isInsideAd)

            // The topic to resume after the ad: the latest one that started inside it, or
            // else the one that was running when it began.
            let resumed = inside.last ?? chapters.last { $0.startTime < ad.startTime }

            chapters.append(LLMChapterCache.Entry.CachedChapter(startTime: ad.startTime, title: ad.title, url: nil))
            if let end = ad.endTime, let resumed, !chapters.contains(where: { $0.startTime == end }) {
                // A topic starting just after the ad starts where it ends instead: a chapter
                // that short for the interrupted topic would only be noise, and what's between
                // ("and we're back") leads into the next topic anyway.
                if let nextIndex = chapters.firstIndex(where: { $0.startTime > end }),
                   chapters[nextIndex].startTime - end < minimumResumedDuration {
                    let next = chapters[nextIndex]
                    chapters[nextIndex] = LLMChapterCache.Entry.CachedChapter(startTime: end, title: next.title, url: next.url)
                } else {
                    chapters.append(LLMChapterCache.Entry.CachedChapter(startTime: end, title: resumed.title, url: nil))
                }
            }
            chapters.sort { $0.startTime < $1.startTime }
        }
        return chapters
    }

    /// Folds chapters too short to be worth a chapter into the one before them, by removing
    /// their start: topic chapters shorter than `minimumTopicDuration` before another topic,
    /// and any non-ad chapter shorter than `minimumResumedDuration` before an ad (a few seconds
    /// of the interrupted topic between back-to-back ads). Ad chapters always stay.
    private static func removeShortChapters(_ chapters: [LLMChapterCache.Entry.CachedChapter], minimumTopicDuration: TimeInterval = LLMChapterService.minimumTopicDuration) -> [LLMChapterCache.Entry.CachedChapter] {
        func isAd(_ chapter: LLMChapterCache.Entry.CachedChapter) -> Bool {
            chapter.title.hasPrefix(adTitlePrefix)
        }

        var kept: [LLMChapterCache.Entry.CachedChapter] = []
        var decisions: [String] = []
        for (index, chapter) in chapters.enumerated() {
            guard index > 0, !isAd(chapter), let next = chapters[safe: index + 1] else {
                kept.append(chapter)
                continue
            }
            let length = next.startTime - chapter.startTime
            let minimum = isAd(next) ? minimumResumedDuration : minimumTopicDuration
            if length < minimum {
                decisions.append("DROP \(timestamp(chapter.startTime)) \"\(chapter.title)\": \(Int(length))s before \(isAd(next) ? "an ad" : "the next topic"), shorter than \(Int(minimum))s")
                continue
            }
            kept.append(chapter)
        }
        if !decisions.isEmpty {
            debugLog("short chapters removed", body: decisions.joined(separator: "\n"))
        }
        return kept
    }

    // MARK: - Quotes

    /// Moves `snapped` (a transcript line start) to where `quote` is in the transcript, which
    /// is more precise than the line: a line covers about `transcriptLineInterval`, and often
    /// holds the end of one part and the start of the next. Returns the time and how it was
    /// found, for debug logging.
    private static func refine(_ snapped: TimeInterval, quote: String?, edge: QuoteLocator.Edge, quotes: QuoteLocator) -> (TimeInterval, String) {
        guard let quote, !quote.isEmpty else { return (snapped, "line, no quote") }
        // The quote is in the line the model named, or for an ad's end, usually the line
        // before the one where content resumes.
        let window: ClosedRange<TimeInterval> = switch edge {
        case .start: (snapped - 5)...(snapped + transcriptLineInterval * 2 + 5)
        case .end: (snapped - transcriptLineInterval * 3)...(snapped + transcriptLineInterval + 5)
        }
        guard let time = quotes.time(of: quote, edge: edge, near: snapped, within: window) else {
            return (snapped, "line, quote not found: \"\(quote)\"")
        }
        return (time, quoteMethod)
    }

    /// How `refine` describes an edge it found by its quote.
    private static let quoteMethod = "quote"

    // MARK: - Debug logging

    /// Longest console message. `os_log` truncates messages at about 1 KB.
    private static let debugLineLength = 900

    /// Writes diagnostics to the console only (not the file log), in debug builds. Each line
    /// of `body` becomes its own single-line message, since the Xcode console only shows the
    /// first line of a multi-line message, and lines too long for `os_log` are split. Filter
    /// the console on "LLMChapterService [debug]" to see just these.
    private static func debugLog(_ message: String, body: String? = nil) {
        #if DEBUG
        let prefix = "LLMChapterService [debug]"
        FileLog.shared.console("\(prefix): \(message)")
        guard let body else { return }

        for line in body.components(separatedBy: .newlines) where !line.isEmpty {
            var remaining = Substring(line)
            repeat {
                FileLog.shared.console("\(prefix) | \(remaining.prefix(debugLineLength))")
                remaining = remaining.dropFirst(debugLineLength)
            } while !remaining.isEmpty
        }
        #endif
    }

    /// Formats seconds as H:MM:SS, the form the transcript lines use.
    private static func timestamp(_ seconds: TimeInterval) -> String {
        let total = Int(seconds)
        return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
    }

    /// Parses HH:MM:SS, MM:SS or SS into seconds.
    private static func seconds(fromTimestamp timestamp: String) -> Double? {
        let cleaned = timestamp.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "[]")))
        let parts = cleaned.split(separator: ":").map { Double($0) }
        guard !parts.isEmpty, parts.count <= 3, !parts.contains(nil) else { return nil }
        return parts.compactMap { $0 }.reduce(0) { $0 * 60 + $1 }
    }

    private static func request(url: URL, apiKey: String, timeout: TimeInterval) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue(apiVersion, forHTTPHeaderField: "anthropic-version")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        return request
    }

    private static func checkStatus(_ response: URLResponse, data: Data) throws {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            throw ExtractionError.httpStatus(status, String(data: data, encoding: .utf8) ?? "")
        }
    }

    /// A zero `episodeDuration` means it isn't known yet: no chapters are dropped, and the
    /// last chapter gets a zero duration rather than a negative one.
    private func convert(_ chapters: [LLMChapterCache.Entry.CachedChapter], episodeDuration: TimeInterval) -> [ChapterInfo] {
        let chapters = episodeDuration > 0 ? chapters.filter { $0.startTime <= episodeDuration } : chapters
        return chapters.enumerated().map { index, chapter in
            let info = ChapterInfo()
            info.title = chapter.title
            info.index = index
            info.startTime = CMTime(seconds: chapter.startTime, preferredTimescale: 1000000)
            if let next = chapters[safe: index + 1] {
                info.duration = next.startTime - chapter.startTime
            } else {
                info.duration = max(episodeDuration - chapter.startTime, 0)
            }
            if let urlString = chapter.url {
                info.url = urlString
            }
            return info
        }
    }
}

/// Finds quoted words in a transcript, and the time they're spoken at.
///
/// Text is compared in a normalized form (lowercase letters and digits, with anything else
/// between words read as one space), so punctuation and casing the model changed while
/// quoting don't matter. A time inside a cue is estimated from how far into the cue's
/// text the words are.
private struct QuoteLocator {
    enum Edge {
        /// Where the quote starts.
        case start
        /// Where the quote ends.
        case end
    }

    private struct Position {
        let cue: Int
        /// Where this character starts and ends, as fractions of its cue's text.
        let start: Double
        let end: Double
    }

    private let cues: [TranscriptCue]
    private let text: [Unicode.Scalar]
    private let positions: [Position]

    /// Shortest prefix or suffix of a quote tried when the whole quote isn't found.
    private static let minimumWords = 3

    init(transcript: TranscriptModel) {
        let source = transcript.attributedText.string as NSString
        cues = transcript.cues.sorted { $0.startTime < $1.startTime }
        var text: [Unicode.Scalar] = []
        var positions: [Position] = []
        for (index, cue) in cues.enumerated() {
            guard NSMaxRange(cue.characterRange) <= source.length else { continue }
            let normalized = Self.normalize(source.substring(with: cue.characterRange))
            guard !normalized.isEmpty else { continue }
            if !text.isEmpty {
                text.append(" ")
                positions.append(Position(cue: index, start: 0, end: 0))
            }
            let count = Double(normalized.count)
            for (offset, scalar) in normalized.enumerated() {
                text.append(scalar)
                positions.append(Position(cue: index, start: Double(offset) / count, end: Double(offset + 1) / count))
            }
        }
        self.text = text
        self.positions = positions
    }

    /// When the start or end of `quote` is spoken, using the occurrence closest to `near`
    /// among those in cues starting within `window`. When the whole quote isn't there, its
    /// opening words (for the start) or closing words (for the end) are tried instead, down
    /// to `minimumWords`.
    func time(of quote: String, edge: Edge, near: TimeInterval, within window: ClosedRange<TimeInterval>) -> TimeInterval? {
        let words = Self.normalize(quote).split(separator: " ").map(Array.init)
        guard words.count >= 1 else { return nil }

        for length in stride(from: words.count, through: min(words.count, Self.minimumWords), by: -1) {
            let part = edge == .start ? words.prefix(length) : words.suffix(length)
            let space: [Unicode.Scalar] = [" "]
            let needle = Array(part.joined(separator: space))
            let matches = occurrences(of: needle, within: window)
            guard let best = matches.min(by: { abs(cues[positions[$0].cue].startTime - near) < abs(cues[positions[$1].cue].startTime - near) }) else {
                continue
            }
            return edge == .start ? startTime(at: best) : endTime(at: best + needle.count - 1)
        }
        return nil
    }

    private func occurrences(of needle: [Unicode.Scalar], within window: ClosedRange<TimeInterval>) -> [Int] {
        guard !needle.isEmpty, needle.count <= text.count else { return [] }
        var matches: [Int] = []
        for start in 0...(text.count - needle.count) where window.contains(cues[positions[start].cue].startTime) {
            // Only match from the start of a word.
            if start > 0, text[start - 1] != " " { continue }
            if text[start..<(start + needle.count)].elementsEqual(needle) {
                // ... and to the end of one.
                let after = start + needle.count
                if after == text.count || text[after] == " " {
                    matches.append(start)
                }
            }
        }
        return matches
    }

    /// The time the character at `index` starts being spoken. Words at the very start of a
    /// cue start with the cue.
    private func startTime(at index: Int) -> TimeInterval {
        let position = positions[index]
        let cue = cues[position.cue]
        guard position.start > 0.1 else { return cue.startTime }
        return cue.startTime + position.start * (cue.endTime - cue.startTime)
    }

    /// The time the character at `index` has been spoken by. Words at the very end of a cue
    /// end where the next cue starts, so the boundary falls in the pause between them.
    private func endTime(at index: Int) -> TimeInterval {
        let position = positions[index]
        let cue = cues[position.cue]
        guard position.end < 0.9 else {
            if position.cue + 1 < cues.count, cues[position.cue + 1].startTime - cue.endTime < 3 {
                return cues[position.cue + 1].startTime
            }
            return cue.endTime
        }
        return cue.startTime + position.end * (cue.endTime - cue.startTime)
    }

    private static func normalize(_ string: String) -> [Unicode.Scalar] {
        var result: [Unicode.Scalar] = []
        var pendingSpace = false
        for scalar in string.lowercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                if pendingSpace, !result.isEmpty {
                    result.append(" ")
                }
                pendingSpace = false
                result.append(scalar)
            } else {
                pendingSpace = true
            }
        }
        return result
    }
}
