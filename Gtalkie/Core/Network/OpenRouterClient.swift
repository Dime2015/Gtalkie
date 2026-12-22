import Foundation

actor OpenRouterClient {
    static let shared = OpenRouterClient()

    private let speechURL = URL(string: "https://openrouter.ai/api/v1/audio/speech")!
    private let session: URLSession

    private init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 90
        config.timeoutIntervalForResource = 180
        config.waitsForConnectivity = true
        self.session = URLSession(configuration: config)
    }

    func synthesizeSpeech(
        text: String,
        modelId: String,
        voiceId: String,
        styleInstruction: String?
    ) async throws -> TTSAudioResponse {
        guard let key = KeychainStore.loadOpenRouterAPIKey(), !key.isEmpty else {
            throw GeminiError.httpError(code: 401, message: "尚未配置 OpenRouter API Key，请先到「设置 → API 密钥」中填入。")
        }

        var payload: [String: Any] = [
            "model": modelId,
            "input": text,
            "voice": voiceId,
            "response_format": "mp3"
        ]
        // ByteDance Seed-TTS 3.0 natively supports Chinese natural-language delivery instructions
        if modelId == "bytedance-seed/seed-tts-3-0",
           let instr = styleInstruction?.trimmingCharacters(in: .whitespacesAndNewlines),
           !instr.isEmpty {
            payload["instructions"] = instr
        }

        var req = URLRequest(url: speechURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 90)
        req.httpMethod = "POST"
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("https://gtalkie.local", forHTTPHeaderField: "HTTP-Referer")
        req.setValue("Gtalkie", forHTTPHeaderField: "X-Title")
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, resp) = try await session.data(for: req)
        let statusCode = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(statusCode) else {
            let msg = Self.extractErrorMessage(data)
            if statusCode == 429 {
                let retryHeader = (resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After")
                let retrySec = retryHeader.flatMap { Double($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
                throw GeminiError.rateLimited(retryAfterSeconds: retrySec, message: "OpenRouter TTS: \(msg)")
            }
            throw GeminiError.httpError(code: statusCode, message: "OpenRouter TTS: \(msg)")
        }

        guard !data.isEmpty else {
            throw GeminiError.emptyAudioResponse
        }
        let mime = (resp as? HTTPURLResponse)?.mimeType ?? "audio/mpeg"
        return TTSAudioResponse(audioData: data, mimeType: mime, usage: nil)
    }

    private static func extractErrorMessage(_ data: Data) -> String {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let err = obj["error"] as? [String: Any],
           let msg = err["message"] as? String {
            return msg
        }
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Unknown OpenRouter error"
    }
}
