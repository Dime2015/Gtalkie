import Foundation

// MARK: - Chat & Grounding

enum MessageRole: String, Codable, Sendable {
    case user
    case assistant
}

struct GroundingSource: Codable, Identifiable, Hashable, Sendable {
    var id: String { uri + title }
    let title: String
    let uri: String

    var hostLabel: String {
        if let url = URL(string: uri), let host = url.host, !host.contains("vertexaisearch") {
            return host.replacingOccurrences(of: "www.", with: "")
        }
        return title.isEmpty ? "网页来源" : title
    }
}

struct RetrievedContextSnippet: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let sourceType: String // "episode" | "notebook"
    let sourceTitle: String
    let excerpt: String
    let score: Double
}

struct ConversationFolder: Codable, Identifiable, Hashable, Sendable {
    let id: String
    var name: String
    var createdAt: Date
}

struct Conversation: Codable, Identifiable, Hashable, Sendable {
    let id: String
    var title: String
    var createdAt: Date
    var updatedAt: Date
    var pinnedNotebookIds: [String]
    var isReflected: Bool
    var isPinned: Bool = false
    var folderId: String? = nil
    var historySummary: String = ""
    var summarizedMessageCount: Int = 0
}

struct MessageParagraph: Identifiable, Hashable, Sendable {
    var id: Int { index }
    let index: Int
    let text: String
    /// Exact UTF-16 start offset of `text` inside `ChatMessage.content`.
    let utf16Start: Int
    /// Exact UTF-16 end offset of `text` inside `ChatMessage.content`.
    let utf16End: Int
}

struct WordTiming: Codable, Hashable, Sendable {
    /// UTF-16 start offset inside `ChatMessage.content`.
    let charStart: Int
    /// UTF-16 end offset inside `ChatMessage.content`.
    let charEnd: Int
    /// Seconds relative to the start of this chunk's audio file.
    let startTime: Double
    /// Seconds relative to the start of this chunk's audio file.
    let endTime: Double
}

struct ChatMessage: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let conversationId: String
    let role: MessageRole
    var content: String
    var thoughtSummary: String
    var searchQueries: [String]
    var groundingSources: [GroundingSource]
    var retrievedSnippets: [RetrievedContextSnippet]
    var createdAt: Date
    var modelId: String
    var totalAudioDuration: Double
    var isStreaming: Bool = false

    var indexedParagraphs: [MessageParagraph] {
        var result: [MessageParagraph] = []
        let ns = content as NSString
        let totalLen = ns.length
        var cursor = 0
        var pIdx = 0
        let ws = CharacterSet.whitespacesAndNewlines

        while cursor < totalLen {
            let searchRange = NSRange(location: cursor, length: totalLen - cursor)
            let nlRange = ns.range(of: "\n", options: [], range: searchRange)
            let lineEnd = nlRange.location == NSNotFound ? totalLen : nlRange.location

            var trimStart = cursor
            var trimEnd = lineEnd
            while trimStart < trimEnd,
                  let scalar = UnicodeScalar(ns.character(at: trimStart)),
                  ws.contains(scalar) {
                trimStart += 1
            }
            while trimEnd > trimStart,
                  let scalar = UnicodeScalar(ns.character(at: trimEnd - 1)),
                  ws.contains(scalar) {
                trimEnd -= 1
            }

            if trimEnd > trimStart {
                let lineText = ns.substring(with: NSRange(location: trimStart, length: trimEnd - trimStart))
                result.append(MessageParagraph(
                    index: pIdx,
                    text: lineText,
                    utf16Start: trimStart,
                    utf16End: trimEnd
                ))
                pIdx += 1
            }

            cursor = nlRange.location == NSNotFound ? totalLen : (nlRange.location + nlRange.length)
        }
        return result
    }

    var paragraphs: [String] {
        indexedParagraphs.map(\.text)
    }
}

struct AudioChunkRecord: Codable, Identifiable, Hashable, Sendable {
    var id: String { "\(messageId)_\(chunkIndex)" }
    let messageId: String
    let chunkIndex: Int
    let text: String
    let paragraphIndex: Int
    let filePath: String
    let duration: Double
    let voiceName: String
    let ttsModelId: String
    let createdAt: Date
    var charStart: Int = 0
    var charEnd: Int = 0
    var wordTimings: [WordTiming] = []
    var isExactAlignment: Bool = false
}

// MARK: - Three-Layer Living Memory

struct ActiveFocusItem: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var topic: String
    var context: String
    var lastMentionedAt: Date
    var weight: Double // 0.0 ... 1.0, decays over time
}

struct EvolvingViewItem: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var domain: String
    var stance: String
    var updatedAt: Date
    var evolutionNote: String?
}

struct InitialMemoryDraft: Codable, Hashable, Sendable {
    var rationale: String
    var identity: String
    var preferences: String
    var activeFocus: [MemoryDiff.FocusAddition]
    var evolvingViews: [EvolvingSeed]

    struct EvolvingSeed: Codable, Hashable, Sendable {
        var domain: String
        var stance: String
    }
}

struct CoreProfile: Codable, Hashable, Sendable {
    var identity: String
    var preferences: String
    var activeFocus: [ActiveFocusItem]
    var evolvingViews: [EvolvingViewItem]
    var archivedFocus: [ActiveFocusItem]
    var updatedAt: Date

    static var defaultProfile: CoreProfile {
        CoreProfile(
            identity: "喜欢在散步时听深度知识播客，偏好跨学科视角（历史、科技、商业、哲学与科学），习惯中英混排表达。",
            preferences: "回答要有维基百科式的纵深与完整论证，同时像博学老友面对面聊天一样自然松弛；直奔核心、少废话；如有逻辑盲区或反方学派观点请坦率指出，不要阿谀奉承。",
            activeFocus: [],
            evolvingViews: [],
            archivedFocus: [],
            updatedAt: Date()
        )
    }

    func activeFocusWithDecay(now: Date = Date(), archiveThresholdDays: Double = 21) -> [ActiveFocusItem] {
        activeFocus.compactMap { item in
            let days = max(0, now.timeIntervalSince(item.lastMentionedAt) / 86400.0)
            if days > archiveThresholdDays { return nil }
            let decayed = max(0.15, item.weight * exp(-days / 14.0))
            var copy = item
            copy.weight = decayed
            return copy
        }
        .sorted { $0.weight > $1.weight }
    }

    func renderedForPrompt(now: Date = Date()) -> String {
        var lines: [String] = []
        if !identity.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.append("【长期背景与知识结构】\n\(identity)")
        }
        if !preferences.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.append("【交流与思考偏好】\n\(preferences)")
        }
        let active = activeFocusWithDecay(now: now)
        if !active.isEmpty {
            let focusStr = active.prefix(6).map { "- \($0.topic)：\($0.context)" }.joined(separator: "\n")
            lines.append("【近期聚焦（Active Focus）】\n\(focusStr)")
        }
        if !evolvingViews.isEmpty {
            let viewsStr = evolvingViews.prefix(8).map { v in
                if let note = v.evolutionNote, !note.isEmpty {
                    return "- [\(v.domain)] \(v.stance)（演变：\(note)）"
                }
                return "- [\(v.domain)] \(v.stance)"
            }.joined(separator: "\n")
            lines.append("【近期思考观点】\n\(viewsStr)")
        }
        return lines.joined(separator: "\n\n")
    }
}

struct MemoryDiff: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var conversationId: String
    var createdAt: Date
    var identityUpdate: String?
    var preferencesUpdate: String?
    var focusAdditions: [FocusAddition]
    var focusArchives: [String]
    var viewEvolutions: [ViewEvolution]
    var episodeTitle: String
    var episodeSummary: String
    var episodeInsights: [String]
    var episodeKeywords: [String]
    var summaryNote: String

    struct FocusAddition: Codable, Hashable, Sendable {
        var topic: String
        var context: String
    }

    struct ViewEvolution: Codable, Hashable, Sendable {
        var domain: String
        var previousStance: String?
        var newStance: String
        var reason: String
    }

    var hasProfileChanges: Bool {
        identityUpdate != nil ||
        preferencesUpdate != nil ||
        !focusAdditions.isEmpty ||
        !focusArchives.isEmpty ||
        !viewEvolutions.isEmpty
    }
}

struct MemoryRevision: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let createdAt: Date
    let conversationId: String?
    let summaryNote: String
    let diffJSON: String
    let previousProfileJSON: String
    let newProfileJSON: String
}

struct EpisodeCard: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let conversationId: String
    var title: String
    var summary: String
    var insights: [String]
    var keywords: [String]
    let createdAt: Date
}

struct Notebook: Codable, Identifiable, Hashable, Sendable {
    let id: String
    var title: String
    var rawContent: String
    var isDefaultPinned: Bool
    var chunkCount: Int
    var updatedAt: Date
}

struct NotebookChunk: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let notebookId: String
    let notebookTitle: String
    let chunkIndex: Int
    let content: String
    let embedding: [Float]?
}

// MARK: - Billing & Settings

enum UsageCategory: String, Codable, CaseIterable, Sendable {
    case chat
    case tts
    case transcription
    case reflection
    case embedding

    var displayName: String {
        switch self {
        case .chat: return "深度对话"
        case .tts: return "播客语音"
        case .transcription: return "语音转写"
        case .reflection: return "活记忆反思"
        case .embedding: return "语义索引"
        }
    }
}

struct UsageEntry: Codable, Identifiable, Sendable {
    let id: String
    let createdAt: Date
    let category: UsageCategory
    let modelId: String
    let promptTokens: Int
    let cachedTokens: Int
    let outputTokens: Int
    let thoughtTokens: Int
    let audioOutputTokens: Int
    let groundingCalls: Int
    let estimatedUSD: Double
}

enum ThinkingLevelOption: String, Codable, CaseIterable, Identifiable, Sendable {
    case low = "LOW"
    case medium = "MEDIUM"
    case high = "HIGH"

    var id: String { rawValue }

    var shortLabel: String {
        switch self {
        case .low: return "轻度"
        case .medium: return "均衡"
        case .high: return "深度"
        }
    }

    var steppedDown: ThinkingLevelOption {
        switch self {
        case .high: return .medium
        case .medium: return .low
        case .low: return .low
        }
    }

    var nextCycled: ThinkingLevelOption {
        switch self {
        case .low: return .medium
        case .medium: return .high
        case .high: return .low
        }
    }
}

enum DeliveryStylePreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case warmPodcast
    case calmScholar
    case livelyFriend
    case nighttimeSoft

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .warmPodcast: return "温暖播客"
        case .calmScholar: return "沉稳讲述"
        case .livelyFriend: return "老友聊天"
        case .nighttimeSoft: return "夜间舒缓"
        }
    }

    var styleInstruction: String {
        switch self {
        case .warmPodcast:
            return "warm, relaxed, knowledgeable Mandarin podcast host, natural conversational pacing"
        case .calmScholar:
            return "calm, articulate, thoughtful Mandarin narrator, steady unhurried cadence"
        case .livelyFriend:
            return "friendly, engaging, casual Mandarin conversationalist, natural rhythm with gentle enthusiasm"
        case .nighttimeSoft:
            return "soft, warm, unhurried late-night Mandarin radio host, calm and soothing tone"
        }
    }

    var chineseStyleInstruction: String {
        switch self {
        case .warmPodcast:
            return "用自然松弛、娓娓道来的中文知识播客口吻讲述"
        case .calmScholar:
            return "用沉稳从容、清晰克制的中文学者讲述口吻朗读"
        case .livelyFriend:
            return "用轻松自然、像博学老友聊天一样的中文播客口吻讲述"
        case .nighttimeSoft:
            return "用柔和舒缓、适合深夜聆听的中文电台播客口吻讲述"
        }
    }
}

enum TTSProviderOption: String, Codable, CaseIterable, Identifiable, Sendable {
    case openRouter
    case gemini

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .openRouter: return "OpenRouter"
        case .gemini: return "Gemini"
        }
    }
}

struct VoiceOption: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let tagline: String

    static let all: [VoiceOption] = [
        VoiceOption(id: "Aoede", name: "Aoede", tagline: "清亮知性 · 默认"),
        VoiceOption(id: "Sulafat", name: "Sulafat", tagline: "温暖松弛"),
        VoiceOption(id: "Sadaltager", name: "Sadaltager", tagline: "博学沉稳"),
        VoiceOption(id: "Charon", name: "Charon", tagline: "低沉磁性"),
        VoiceOption(id: "Umbriel", name: "Umbriel", tagline: "从容自然"),
        VoiceOption(id: "Kore", name: "Kore", tagline: "干练清晰"),
        VoiceOption(id: "Vindemiatrix", name: "Vindemiatrix", tagline: "柔和舒缓"),
        VoiceOption(id: "Orus", name: "Orus", tagline: "厚实叙事"),
        VoiceOption(id: "Puck", name: "Puck", tagline: "明快灵动")
    ]

    static let seed3Voices: [VoiceOption] = [
        VoiceOption(id: "multi_female_wenrouzhishijieshuonv_v3_uranus_bigtts", name: "温柔知识女", tagline: "豆包 3.0"),
        VoiceOption(id: "multi_male_shenyeboke_v3_uranus_bigtts", name: "深夜播客男", tagline: "豆包 3.0"),
        VoiceOption(id: "multi_female_zhixingnv_v3_uranus_bigtts", name: "知性女", tagline: "豆包 3.0"),
        VoiceOption(id: "multi_female_cancan_v3_uranus_bigtts", name: "灿灿", tagline: "豆包 3.0"),
        VoiceOption(id: "multi_male_ruyaqingnian_v3_uranus_bigtts", name: "儒雅青年", tagline: "豆包 3.0"),
        VoiceOption(id: "multi_female_xiaohe_taiwan_v3_uranus_bigtts", name: "台湾小何", tagline: "豆包 3.0"),
        VoiceOption(id: "multi_male_yangguangjieshuonan_v3_uranus_bigtts", name: "阳光解说男", tagline: "豆包 3.0")
    ]

    static let qwen31FlashVoices: [VoiceOption] = [
        VoiceOption(id: "longanhuan_v3.1", name: "龙安欢", tagline: "Qwen 3.1")
    ]

    static let qwen3Voices: [VoiceOption] = [
        VoiceOption(id: "vivian", name: "Vivian", tagline: "Qwen3"),
        VoiceOption(id: "serena", name: "Serena", tagline: "Qwen3"),
        VoiceOption(id: "uncle_fu", name: "Uncle Fu", tagline: "Qwen3"),
        VoiceOption(id: "dylan", name: "Dylan", tagline: "Qwen3"),
        VoiceOption(id: "eric", name: "Eric", tagline: "Qwen3")
    ]

    static let stepAudio3Voices: [VoiceOption] = [
        VoiceOption(id: "soft-spoken-gentleman", name: "温润绅士", tagline: "StepAudio 3"),
        VoiceOption(id: "elegantgentle-female", name: "温婉女声", tagline: "StepAudio 3"),
        VoiceOption(id: "magnetic-voiced-male", name: "磁性男声", tagline: "StepAudio 3"),
        VoiceOption(id: "livelybreezy-female", name: "清朗女声", tagline: "StepAudio 3"),
        VoiceOption(id: "zixinnansheng", name: "自信男声", tagline: "StepAudio 3")
    ]

    static func openRouterVoices(for modelId: String) -> [VoiceOption] {
        switch modelId {
        case "bytedance-seed/seed-tts-3-0": return seed3Voices
        case "qwen/qwen-audio-3.1-tts-flash": return qwen31FlashVoices
        case "qwen/qwen3-tts-1.7b": return qwen3Voices
        case "stepfun/stepaudio-3-tts": return stepAudio3Voices
        default: return seed3Voices
        }
    }

    static func displayName(for voiceId: String) -> String {
        let pools = [seed3Voices, qwen31FlashVoices, qwen3Voices, stepAudio3Voices, all]
        for pool in pools {
            if let hit = pool.first(where: { $0.id == voiceId }) {
                return hit.name
            }
        }
        return voiceId
    }
}

struct ChatModelOption: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let note: String

    var pillName: String {
        switch id {
        case "gemini-4-neon": return "Neon"
        case "gemini-4-carbon": return "Carbon"
        case "gemini-4-hydrogen": return "Hydrogen"
        case "gemini-3.1-pro-preview": return "3.1 Pro"
        case "gemini-3.8-flash": return "3.8 Flash"
        default: return name
        }
    }

    static func pillName(for id: String) -> String {
        all.first(where: { $0.id == id })?.pillName ?? id
    }

    static let all: [ChatModelOption] = [
        ChatModelOption(id: "gemini-4-neon", name: "Gemini 4 Neon", note: "均衡旗舰 · 推荐"),
        ChatModelOption(id: "gemini-4-carbon", name: "Gemini 4 Carbon", note: "顶配深度思考"),
        ChatModelOption(id: "gemini-4-hydrogen", name: "Gemini 4 Hydrogen", note: "轻快省额度"),
        ChatModelOption(id: "gemini-3.1-pro-preview", name: "Gemini 3.1 Pro", note: "经典长文思考"),
        ChatModelOption(id: "gemini-3.8-flash", name: "Gemini 3.8 Flash", note: "极速轻量")
    ]
}

struct TTSModelOption: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let note: String

    static let all: [TTSModelOption] = [
        TTSModelOption(id: "gemini-3.8-flash-tts", name: "Gemini 3.8 Flash TTS", note: "最高自然度 · 默认"),
        TTSModelOption(id: "gemini-3.8-flash-lite-tts", name: "Gemini 3.8 Flash-Lite TTS", note: "极速 5x 合成")
    ]

    static let openRouterAll: [TTSModelOption] = [
        TTSModelOption(id: "bytedance-seed/seed-tts-3-0", name: "豆包 Seed-TTS 3.0", note: "中文播客首选"),
        TTSModelOption(id: "qwen/qwen-audio-3.1-tts-flash", name: "Qwen 3.1 TTS Flash", note: "阿里轻快"),
        TTSModelOption(id: "qwen/qwen3-tts-1.7b", name: "Qwen3 TTS 1.7B", note: "阿里多语种"),
        TTSModelOption(id: "stepfun/stepaudio-3-tts", name: "StepAudio 3 TTS", note: "阶跃高性价比")
    ]
}

enum VoicePipelineMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case singlePass
    case twoStageTranscribe

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .singlePass: return "单步"
        case .twoStageTranscribe: return "两段"
        }
    }
}

struct VoicePolishModelOption: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let note: String

    static let all: [VoicePolishModelOption] = [
        VoicePolishModelOption(id: "gemini-4-hydrogen", name: "Gemini 4 Hydrogen", note: "强逻辑理解 · 推荐"),
        VoicePolishModelOption(id: "gemini-3.8-flash", name: "Gemini 3.8 Flash", note: "极速轻量")
    ]
}

struct AppSettings: Codable, Equatable, Sendable {
    var chatModelId: String = "gemini-4-neon"
    var flashModelId: String = "gemini-3.8-flash"
    var ttsProvider: TTSProviderOption = .openRouter
    var ttsModelId: String = "gemini-3.8-flash-lite-tts"
    var openRouterTTSModelId: String = "bytedance-seed/seed-tts-3-0"
    var openRouterVoiceName: String = "multi_female_wenrouzhishijieshuonv_v3_uranus_bigtts"
    var embeddingModelId: String = "gemini-embedding-2"
    var voiceName: String = "Aoede"
    var deliveryStyle: DeliveryStylePreset = .warmPodcast
    var customStyleOverride: String = ""
    var thinkingLevel: ThinkingLevelOption = .medium
    var enableSearchGrounding: Bool = false
    var compressOlderHistory: Bool = true
    var smartFollowupThinking: Bool = true
    var autoPlayResponses: Bool = true
    var playbackRate: Float = 1.0
    var fontStyle: ResponseFontStyle = .sans

    // Voice input & transcription quality
    var voicePipelineMode: VoicePipelineMode = .singlePass
    var voicePolishModelId: String = "gemini-4-hydrogen"
    var transcribeModelId: String = "gemini-transcribe-1"
    var customGlossaryTerms: String = ""
    var enableVoicePolish: Bool = true
    var confirmBeforeSendVoice: Bool = true

    // Memory reflection & onboarding behavior
    var autoApplyMemoryDiff: Bool = true
    var hasCompletedMemoryOnboarding: Bool = false

    // Prepay quota guard (USD)
    var monthlyCreditReferenceUSD: Double = 40.0
    var softWarningUSD: Double = 32.0
    var hardStopUSD: Double = 35.0
    var hardStopEnabled: Bool = true

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppSettings()
        chatModelId = try c.decodeIfPresent(String.self, forKey: .chatModelId) ?? d.chatModelId
        flashModelId = try c.decodeIfPresent(String.self, forKey: .flashModelId) ?? d.flashModelId
        ttsProvider = try c.decodeIfPresent(TTSProviderOption.self, forKey: .ttsProvider) ?? .gemini
        ttsModelId = try c.decodeIfPresent(String.self, forKey: .ttsModelId) ?? d.ttsModelId
        openRouterTTSModelId = try c.decodeIfPresent(String.self, forKey: .openRouterTTSModelId) ?? d.openRouterTTSModelId
        openRouterVoiceName = try c.decodeIfPresent(String.self, forKey: .openRouterVoiceName) ?? d.openRouterVoiceName
        embeddingModelId = try c.decodeIfPresent(String.self, forKey: .embeddingModelId) ?? d.embeddingModelId
        voiceName = try c.decodeIfPresent(String.self, forKey: .voiceName) ?? d.voiceName
        deliveryStyle = try c.decodeIfPresent(DeliveryStylePreset.self, forKey: .deliveryStyle) ?? d.deliveryStyle
        customStyleOverride = try c.decodeIfPresent(String.self, forKey: .customStyleOverride) ?? d.customStyleOverride
        thinkingLevel = try c.decodeIfPresent(ThinkingLevelOption.self, forKey: .thinkingLevel) ?? d.thinkingLevel
        enableSearchGrounding = try c.decodeIfPresent(Bool.self, forKey: .enableSearchGrounding) ?? d.enableSearchGrounding
        compressOlderHistory = try c.decodeIfPresent(Bool.self, forKey: .compressOlderHistory) ?? d.compressOlderHistory
        smartFollowupThinking = try c.decodeIfPresent(Bool.self, forKey: .smartFollowupThinking) ?? d.smartFollowupThinking
        autoPlayResponses = try c.decodeIfPresent(Bool.self, forKey: .autoPlayResponses) ?? d.autoPlayResponses
        playbackRate = try c.decodeIfPresent(Float.self, forKey: .playbackRate) ?? d.playbackRate
        fontStyle = try c.decodeIfPresent(ResponseFontStyle.self, forKey: .fontStyle) ?? d.fontStyle
        voicePipelineMode = try c.decodeIfPresent(VoicePipelineMode.self, forKey: .voicePipelineMode) ?? d.voicePipelineMode
        voicePolishModelId = try c.decodeIfPresent(String.self, forKey: .voicePolishModelId) ?? d.voicePolishModelId
        transcribeModelId = try c.decodeIfPresent(String.self, forKey: .transcribeModelId) ?? d.transcribeModelId
        customGlossaryTerms = try c.decodeIfPresent(String.self, forKey: .customGlossaryTerms) ?? d.customGlossaryTerms
        enableVoicePolish = try c.decodeIfPresent(Bool.self, forKey: .enableVoicePolish) ?? d.enableVoicePolish
        confirmBeforeSendVoice = try c.decodeIfPresent(Bool.self, forKey: .confirmBeforeSendVoice) ?? d.confirmBeforeSendVoice
        autoApplyMemoryDiff = try c.decodeIfPresent(Bool.self, forKey: .autoApplyMemoryDiff) ?? d.autoApplyMemoryDiff
        hasCompletedMemoryOnboarding = try c.decodeIfPresent(Bool.self, forKey: .hasCompletedMemoryOnboarding) ?? d.hasCompletedMemoryOnboarding
        monthlyCreditReferenceUSD = try c.decodeIfPresent(Double.self, forKey: .monthlyCreditReferenceUSD) ?? d.monthlyCreditReferenceUSD
        softWarningUSD = try c.decodeIfPresent(Double.self, forKey: .softWarningUSD) ?? d.softWarningUSD
        hardStopUSD = try c.decodeIfPresent(Double.self, forKey: .hardStopUSD) ?? d.hardStopUSD
        hardStopEnabled = try c.decodeIfPresent(Bool.self, forKey: .hardStopEnabled) ?? d.hardStopEnabled
    }

    var effectiveDeliveryStyle: String {
        let trimmed = customStyleOverride.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? deliveryStyle.styleInstruction : trimmed
    }

    var effectiveChineseDeliveryStyle: String {
        let trimmed = customStyleOverride.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? deliveryStyle.chineseStyleInstruction : trimmed
    }

    var activeTTSModelId: String {
        ttsProvider == .openRouter ? openRouterTTSModelId : ttsModelId
    }

    var activeVoiceId: String {
        ttsProvider == .openRouter ? openRouterVoiceName : voiceName
    }

    var activeVoiceDisplayName: String {
        VoiceOption.displayName(for: activeVoiceId)
    }
}
