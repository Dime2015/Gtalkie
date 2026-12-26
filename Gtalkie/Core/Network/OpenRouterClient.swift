import Foundation

actor OpenRouterClient {
    static let shared = OpenRouterClient()

    private let speechURL = URL(string: "https://openrouter.ai/api/v1/audio/speech")!
    private var session: URLSession
    private var needsFreshSession: Bool = false
    private var lastNetworkErrorAt: Date?

    private init() {
        self.session = Self.makeSession()
    }

    private static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 35
        config.timeoutIntervalForResource = 60
        // Fail fast instead of hanging behind Captive Portal Wi-Fi
        config.waitsForConnectivity = false
        config.allowsCellularAccess = true
        config.allowsExpensiveNetworkAccess = true
        config.allowsConstrainedNetworkAccess = true
        config.urlCache = nil
        return URLSession(configuration: config)
    }

    func resetConnectionPool(force: Bool = true) {
        if !force && !needsFreshSession { return }
        let old = session
        session = Self.makeSession()
        needsFreshSession = false
        old.finishTasksAndInvalidate()
    }

    func resetConnectionPoolIfNeeded() {
        let hadRecentError = lastNetworkErrorAt.map { Date().timeIntervalSince($0) < 600 } ?? false
        if needsFreshSession || hadRecentError {
            resetConnectionPool(force: true)
            lastNetworkErrorAt = nil
        }
    }

    private func activeSession() -> URLSession {
        if needsFreshSession {
            resetConnectionPool(force: true)
        }
        return session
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

        var req = URLRequest(url: speechURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 35)
        req.httpMethod = "POST"
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("https://gtalkie.local", forHTTPHeaderField: "HTTP-Referer")
        req.setValue("Gtalkie", forHTTPHeaderField: "X-Title")
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let data: Data
        let resp: URLResponse
        do {
            (data, resp) = try await activeSession().data(for: req)
        } catch {
            if !Task.isCancelled && Self.isTransientNetworkError(error) {
                resetConnectionPool(force: true)
                do {
                    (data, resp) = try await activeSession().data(for: req)
                } catch {
                    throw recordAndNormalizeNetworkError(error)
                }
            } else {
                throw recordAndNormalizeNetworkError(error)
            }
        }

        if Self.isHTMLCaptiveResponse(data: data, response: resp) {
            needsFreshSession = true
            lastNetworkErrorAt = Date()
            throw GeminiError.captivePortalDetected
        }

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

    private func recordAndNormalizeNetworkError(_ error: Error) -> Error {
        if Self.isCaptivePortalTLSError(error) {
            needsFreshSession = true
            lastNetworkErrorAt = Date()
            return GeminiError.captivePortalDetected
        }
        if Self.isTransientNetworkError(error) {
            needsFreshSession = true
            lastNetworkErrorAt = Date()
        }
        return error
    }

    private static func isCaptivePortalTLSError(_ error: Error) -> Bool {
        let nsErr = error as NSError
        guard nsErr.domain == NSURLErrorDomain else { return false }
        let tlsCodes: Set<Int> = [
            NSURLErrorServerCertificateUntrusted,
            NSURLErrorServerCertificateHasBadDate,
            NSURLErrorServerCertificateNotYetValid,
            NSURLErrorServerCertificateHasUnknownRoot,
            NSURLErrorSecureConnectionFailed,
            NSURLErrorClientCertificateRejected
        ]
        return tlsCodes.contains(nsErr.code)
    }

    private static func isTransientNetworkError(_ error: Error) -> Bool {
        let nsErr = error as NSError
        if nsErr.domain == NSURLErrorDomain {
            let retryCodes: Set<Int> = [
                NSURLErrorTimedOut,
                NSURLErrorNetworkConnectionLost,
                NSURLErrorNotConnectedToInternet,
                NSURLErrorCannotConnectToHost,
                NSURLErrorDNSLookupFailed,
                NSURLErrorDataNotAllowed
            ]
            return retryCodes.contains(nsErr.code)
        }
        if nsErr.domain == NSPOSIXErrorDomain {
            return [53, 54, 57, 60].contains(nsErr.code)
        }
        return false
    }

    private static func isHTMLCaptiveResponse(data: Data, response: URLResponse?) -> Bool {
        if let mime = (response as? HTTPURLResponse)?.mimeType?.lowercased(), mime.contains("html") {
            return true
        }
        if let prefix = String(data: data.prefix(64), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           prefix.hasPrefix("<!doctype html") || prefix.hasPrefix("<html") {
            return true
        }
        return false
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
