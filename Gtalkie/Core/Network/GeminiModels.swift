import Foundation

enum GeminiError: LocalizedError {
    case missingAPIKey
    case invalidURL
    case captivePortalDetected
    case rateLimited(retryAfterSeconds: Double?, message: String)
    case httpError(code: Int, message: String)
    case decodingError(String)
    case emptyAudioResponse
    case quotaExceeded(spent: Double, limit: Double)

    var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            return "尚未配置 Gemini API Key，请先到「设置」中填入。"
        case .invalidURL:
            return "无效的 API 地址。"
        case .captivePortalDetected:
            return "当前 Wi-Fi 可能需要网页登录认证，完成认证后重试即可。"
        case .rateLimited(let retry, let message):
            if let retry, retry > 0 {
                return "触发接口频率限制 (HTTP 429，建议等待 \(Int(ceil(retry))) 秒)：\n\(message)"
            }
            return "触发接口频率限制 (HTTP 429)：\n\(message)"
        case .httpError(let code, let message):
            return "Gemini API 错误 (HTTP \(code))：\n\(message)"
        case .decodingError(let detail):
            return "响应解析失败：\(detail)"
        case .emptyAudioResponse:
            return "TTS 未返回音频数据。"
        case .quotaExceeded(let spent, let limit):
            return String(format: "本月预估消费已达 $%.2f（超过本地熔断上限 $%.2f），已暂停发送以保护预付余额。", spent, limit)
        }
    }
}

struct GeminiUsageMetadata: Codable, Sendable {
    let promptTokenCount: Int?
    let cachedContentTokenCount: Int?
    let candidatesTokenCount: Int?
    let thoughtsTokenCount: Int?
    let totalTokenCount: Int?
    let candidatesTokensDetails: [ModalityTokenDetail]?

    struct ModalityTokenDetail: Codable, Sendable {
        let modality: String?
        let tokenCount: Int?
    }

    var prompt: Int { promptTokenCount ?? 0 }
    var cached: Int { cachedContentTokenCount ?? 0 }
    var candidates: Int { candidatesTokenCount ?? 0 }
    var thoughts: Int { thoughtsTokenCount ?? 0 }
    var audioOutput: Int {
        candidatesTokensDetails?
            .filter { ($0.modality ?? "").uppercased() == "AUDIO" }
            .reduce(0) { $0 + ($1.tokenCount ?? 0) } ?? 0
    }
}

struct GeminiStreamChunk: Codable, Sendable {
    let candidates: [Candidate]?
    let usageMetadata: GeminiUsageMetadata?
    let error: APIErrorPayload?

    struct APIErrorPayload: Codable, Sendable {
        let code: Int?
        let message: String?
    }

    struct Candidate: Codable, Sendable {
        let content: Content?
        let groundingMetadata: GroundingMetadata?
        let finishReason: String?
    }

    struct Content: Codable, Sendable {
        let role: String?
        let parts: [Part]?
    }

    struct Part: Codable, Sendable {
        let text: String?
        let thought: Bool?
        let inlineData: InlineData?
    }

    struct InlineData: Codable, Sendable {
        let mimeType: String?
        let data: String?
    }

    struct GroundingMetadata: Codable, Sendable {
        let webSearchQueries: [String]?
        let groundingChunks: [GroundingChunk]?
    }

    struct GroundingChunk: Codable, Sendable {
        let web: WebChunk?
    }

    struct WebChunk: Codable, Sendable {
        let uri: String?
        let title: String?
    }
}

enum ChatStreamEvent: Sendable {
    case thoughtDelta(String)
    case textDelta(String)
    case grounding(queries: [String], sources: [GroundingSource])
    case usage(GeminiUsageMetadata)
}

struct VoiceTranscriptionContext: Sendable {
    let recentTurnsSummary: String
    let profileAndFocusHint: String
    let customGlossary: String

    func renderedHintBlock() -> String {
        var sections: [String] = []
        let g = customGlossary.trimmingCharacters(in: .whitespacesAndNewlines)
        if !g.isEmpty {
            sections.append("【用户高频专有名词与英文术语词表（优先按此拼写）】\n\(g)")
        }
        let p = profileAndFocusHint.trimmingCharacters(in: .whitespacesAndNewlines)
        if !p.isEmpty {
            sections.append("【用户关注领域与资料上下文】\n\(p)")
        }
        let r = recentTurnsSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        if !r.isEmpty {
            sections.append("【当前对话最近语境（用于消歧人名、术语与指代）】\n\(r)")
        }
        return sections.joined(separator: "\n\n")
    }
}

struct VoicePolishResult: Codable, Equatable, Sendable {
    let rawTranscript: String
    let polishedQuestion: String
}

struct TTSAudioResponse: Sendable {
    let audioData: Data
    let mimeType: String
    let usage: GeminiUsageMetadata?
}

struct ReflectionModelOutput: Codable, Sendable {
    let identityUpdate: String?
    let preferencesUpdate: String?
    let focusAdditions: [MemoryDiff.FocusAddition]?
    let focusArchives: [String]?
    let viewEvolutions: [MemoryDiff.ViewEvolution]?
    let episodeTitle: String?
    let episodeSummary: String?
    let episodeInsights: [String]?
    let episodeKeywords: [String]?
    let summaryNote: String?
}
