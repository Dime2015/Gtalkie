import CryptoKit
import Foundation

actor GeminiClient {
    static let shared = GeminiClient()

    private let baseURL = "https://generativelanguage.googleapis.com/v1beta"
    private var session: URLSession
    private var needsFreshSession: Bool = false
    private var lastNetworkErrorAt: Date?
    private var contextCacheMap: [String: (name: String, expiresAt: Date)] = [:]

    private init() {
        self.session = Self.makeSession()
    }

    private static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 240
        config.timeoutIntervalForResource = 600
        // Never silently park requests behind Captive Portal Wi-Fi waiting indefinitely for an OS path event
        config.waitsForConnectivity = false
        config.allowsCellularAccess = true
        config.allowsExpensiveNetworkAccess = true
        config.allowsConstrainedNetworkAccess = true
        config.urlCache = nil
        return URLSession(configuration: config)
    }

    /// Replaces the underlying URLSession to drop blackholed HTTP/2/QUIC sockets and poisoned Captive Portal DNS/TLS caches.
    func resetConnectionPool(force: Bool = true) {
        if !force && !needsFreshSession { return }
        let old = session
        session = Self.makeSession()
        needsFreshSession = false
        old.finishTasksAndInvalidate()
    }

    /// Called when app returns to foreground (e.g. after completing airplane Wi-Fi login in Safari) or network path recovers.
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

    private func requireKey() throws -> String {
        guard let key = KeychainStore.loadAPIKey(), !key.isEmpty else {
            throw GeminiError.missingAPIKey
        }
        return key
    }

    private func makeRequest(path: String, method: String = "POST", body: [String: Any]? = nil, timeout: TimeInterval = 300) throws -> URLRequest {
        let key = try requireKey()
        guard let url = URL(string: baseURL + path) else {
            throw GeminiError.invalidURL
        }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.httpMethod = method
        req.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let body {
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        return req
    }

    private func extractAPIError(_ data: Data, statusCode: Int, retryAfterHeader: String? = nil) -> GeminiError {
        var retrySeconds: Double? = retryAfterHeader.flatMap { Double($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        var parts: [String] = []

        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let err = obj["error"] as? [String: Any] {
            if let statusStr = err["status"] as? String, !statusStr.isEmpty {
                parts.append("状态：\(statusStr)")
            }
            if let msg = err["message"] as? String, !msg.isEmpty {
                parts.append(msg)
            }
            if let details = err["details"] as? [[String: Any]] {
                for detail in details {
                    if let delayStr = detail["retryDelay"] as? String {
                        let numeric = delayStr.replacingOccurrences(of: "s", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
                        if let sec = Double(numeric) {
                            retrySeconds = max(retrySeconds ?? 0, sec)
                        }
                    }
                    if let violations = detail["violations"] as? [[String: Any]] {
                        for v in violations {
                            let metric = v["quotaMetric"] as? String ?? ""
                            let qid = v["quotaId"] as? String ?? ""
                            let limit = v["quotaValue"] as? String ?? ""
                            let desc = [qid, metric, limit.isEmpty ? "" : "limit=\(limit)"]
                                .filter { !$0.isEmpty }
                                .joined(separator: " · ")
                            if !desc.isEmpty {
                                parts.append("配额项：\(desc)")
                            }
                        }
                    }
                }
            }
        }

        let fullMessage: String
        if !parts.isEmpty {
            fullMessage = parts.joined(separator: "\n")
        } else {
            fullMessage = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Unknown error"
        }

        if statusCode == 429 {
            return .rateLimited(retryAfterSeconds: retrySeconds, message: fullMessage)
        }
        return .httpError(code: statusCode, message: fullMessage)
    }

    // MARK: - Context Caching (Static System Prompt + Tools Bundled Together)

    private func cacheDigest(modelId: String, staticSystemPrompt: String, enableSearchGrounding: Bool) -> String {
        let key = "\(modelId)::\(enableSearchGrounding)::\(staticSystemPrompt)"
        return SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func resolveContextCacheIfEligible(
        modelId: String,
        staticSystemPrompt: String,
        enableSearchGrounding: Bool
    ) async -> (name: String, digest: String)? {
        guard staticSystemPrompt.count >= 8500 else { return nil }
        let digest = cacheDigest(modelId: modelId, staticSystemPrompt: staticSystemPrompt, enableSearchGrounding: enableSearchGrounding)
        if let cached = contextCacheMap[digest], cached.expiresAt > Date().addingTimeInterval(120) {
            return (cached.name, digest)
        }

        var payload: [String: Any] = [
            "model": "models/\(modelId)",
            "systemInstruction": [
                "parts": [["text": staticSystemPrompt]]
            ],
            "ttl": "3600s"
        ]
        // Gemini API requires tools to live inside cachedContents when cachedContent is referenced
        if enableSearchGrounding {
            payload["tools"] = [["google_search": [:]]]
        }

        do {
            let req = try makeRequest(path: "/cachedContents", method: "POST", body: payload, timeout: 15)
            let (data, resp) = try await activeSession().data(for: req)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return nil
            }
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let name = json["name"] as? String {
                contextCacheMap[digest] = (name: name, expiresAt: Date().addingTimeInterval(3500))
                return (name, digest)
            }
        } catch {
            _ = recordAndNormalizeNetworkError(error)
            return nil
        }
        return nil
    }

    // MARK: - Streaming Deep-Thinking Chat with Google Search Grounding

    func streamChat(
        modelId: String,
        staticSystemPrompt: String,
        retrievedContextBlock: String?,
        historySummary: String? = nil,
        history: [ChatMessage],
        userPrompt: String,
        thinkingLevel: ThinkingLevelOption,
        enableSearchGrounding: Bool
    ) -> AsyncThrowingStream<ChatStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let cached = await self.resolveContextCacheIfEligible(
                        modelId: modelId,
                        staticSystemPrompt: staticSystemPrompt,
                        enableSearchGrounding: enableSearchGrounding
                    )

                    let contents = Self.buildSanitizedContents(
                        historySummary: historySummary,
                        history: history,
                        retrievedContextBlock: retrievedContextBlock,
                        userPrompt: userPrompt
                    )

                    var emittedText = false
                    var lastTransientError: Error?

                    for attempt in 0..<2 {
                        do {
                            try await self.performStreamRequestWithFallback(
                                modelId: modelId,
                                contents: contents,
                                staticSystemPrompt: staticSystemPrompt,
                                cached: cached,
                                thinkingLevel: thinkingLevel,
                                enableSearchGrounding: enableSearchGrounding,
                                continuation: continuation,
                                onTextEmitted: { emittedText = true }
                            )
                            lastTransientError = nil
                            break
                        } catch {
                            if Task.isCancelled { throw error }
                            let normalized = self.recordAndNormalizeNetworkError(error)
                            // Only auto-retry once if the connection dropped BEFORE visible text started streaming
                            if attempt == 0 && !emittedText && Self.isTransientNetworkError(error) {
                                self.resetConnectionPool(force: true)
                                lastTransientError = normalized
                                try? await Task.sleep(for: .seconds(1.0))
                                continue
                            }
                            throw normalized
                        }
                    }

                    if let err = lastTransientError {
                        throw err
                    }

                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }

            continuation.onTermination = { _ in
                task.cancel()
            }
        }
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
            // ECONNABORTED (53), ECONNRESET (54), ETIMEDOUT (60), ENOTCONN (57)
            return [53, 54, 57, 60].contains(nsErr.code)
        }
        return false
    }

    private func performStreamRequestWithFallback(
        modelId: String,
        contents: [[String: Any]],
        staticSystemPrompt: String,
        cached: (name: String, digest: String)?,
        thinkingLevel: ThinkingLevelOption,
        enableSearchGrounding: Bool,
        continuation: AsyncThrowingStream<ChatStreamEvent, Error>.Continuation,
        onTextEmitted: () -> Void
    ) async throws {
        do {
            try await self.performStreamRequest(
                modelId: modelId,
                contents: contents,
                staticSystemPrompt: staticSystemPrompt,
                cachedName: cached?.name,
                thinkingLevel: thinkingLevel,
                includeThinkingConfig: true,
                enableSearchGrounding: enableSearchGrounding,
                continuation: continuation,
                onTextEmitted: onTextEmitted
            )
        } catch GeminiError.httpError(let code, _) where code == 400 || code == 404 {
            // Evict stale/rejected cache and retry inline (and without thinkingLevel if rejected)
            if let digest = cached?.digest {
                self.contextCacheMap.removeValue(forKey: digest)
            }
            do {
                try await self.performStreamRequest(
                    modelId: modelId,
                    contents: contents,
                    staticSystemPrompt: staticSystemPrompt,
                    cachedName: nil,
                    thinkingLevel: thinkingLevel,
                    includeThinkingConfig: true,
                    enableSearchGrounding: enableSearchGrounding,
                    continuation: continuation,
                    onTextEmitted: onTextEmitted
                )
            } catch GeminiError.httpError(let retryCode, _) where retryCode == 400 {
                try await self.performStreamRequest(
                    modelId: modelId,
                    contents: contents,
                    staticSystemPrompt: staticSystemPrompt,
                    cachedName: nil,
                    thinkingLevel: thinkingLevel,
                    includeThinkingConfig: false,
                    enableSearchGrounding: enableSearchGrounding,
                    continuation: continuation,
                    onTextEmitted: onTextEmitted
                )
            }
        }
    }

    private func performStreamRequest(
        modelId: String,
        contents: [[String: Any]],
        staticSystemPrompt: String,
        cachedName: String?,
        thinkingLevel: ThinkingLevelOption,
        includeThinkingConfig: Bool,
        enableSearchGrounding: Bool,
        continuation: AsyncThrowingStream<ChatStreamEvent, Error>.Continuation,
        onTextEmitted: () -> Void
    ) async throws {
        var genConfig: [String: Any] = ["temperature": 0.7]
        if includeThinkingConfig {
            genConfig["thinkingConfig"] = [
                "thinkingLevel": thinkingLevel.rawValue,
                "includeThoughts": true
            ]
        }

        var payload: [String: Any] = [
            "contents": contents,
            "generationConfig": genConfig
        ]

        if let cachedName {
            // Do NOT send systemInstruction or tools alongside cachedContent (Gemini returns 400 otherwise)
            payload["cachedContent"] = cachedName
        } else {
            payload["systemInstruction"] = [
                "parts": [["text": staticSystemPrompt]]
            ]
            if enableSearchGrounding {
                payload["tools"] = [["google_search": [:]]]
            }
        }

        let req = try makeRequest(path: "/models/\(modelId):streamGenerateContent?alt=sse", body: payload, timeout: 240)
        let (bytes, resp) = try await activeSession().bytes(for: req)
        if let http = resp as? HTTPURLResponse,
           let mime = http.mimeType?.lowercased(),
           mime.contains("html") {
            needsFreshSession = true
            lastNetworkErrorAt = Date()
            throw GeminiError.captivePortalDetected
        }

        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            var errData = Data()
            for try await b in bytes { errData.append(b) }
            throw extractAPIError(errData, statusCode: http.statusCode)
        }

        let decoder = JSONDecoder()
        var eventDataBuffer: [String] = []

        func flushEventBuffer() throws {
            guard !eventDataBuffer.isEmpty else { return }
            let jsonStr = eventDataBuffer.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            eventDataBuffer.removeAll(keepingCapacity: true)
            if jsonStr.isEmpty || jsonStr == "[DONE]" { return }
            guard let data = jsonStr.data(using: .utf8),
                  let chunk = try? decoder.decode(GeminiStreamChunk.self, from: data) else {
                return
            }

            if let apiErr = chunk.error {
                throw GeminiError.httpError(code: apiErr.code ?? 500, message: apiErr.message ?? "流式响应错误")
            }

            if let cand = chunk.candidates?.first {
                if let parts = cand.content?.parts {
                    for part in parts {
                        guard let text = part.text, !text.isEmpty else { continue }
                        if part.thought == true {
                            continuation.yield(.thoughtDelta(text))
                        } else {
                            onTextEmitted()
                            continuation.yield(.textDelta(text))
                        }
                    }
                }
                if let gm = cand.groundingMetadata {
                    let queries = gm.webSearchQueries ?? []
                    let sources = (gm.groundingChunks ?? []).compactMap { ch -> GroundingSource? in
                        guard let web = ch.web, let uri = web.uri, !uri.isEmpty else { return nil }
                        return GroundingSource(title: web.title ?? "网页来源", uri: uri)
                    }
                    if !queries.isEmpty || !sources.isEmpty {
                        continuation.yield(.grounding(queries: queries, sources: sources))
                    }
                }
            }

            if let usage = chunk.usageMetadata {
                continuation.yield(.usage(usage))
            }
        }

        for try await line in bytes.lines {
            if Task.isCancelled { break }
            if line.hasPrefix("data:") {
                let piece = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                eventDataBuffer.append(piece)
                // Most Gemini SSE chunks are single-line JSON; decode immediately if complete JSON object
                if piece.hasPrefix("{") && piece.hasSuffix("}") {
                    try flushEventBuffer()
                }
            } else if line.trimmingCharacters(in: .whitespaces).isEmpty {
                try flushEventBuffer()
            }
        }
        try flushEventBuffer()
    }

    /// Ensures valid alternating user/model turns starting with a user role.
    private static func buildSanitizedContents(
        historySummary: String?,
        history: [ChatMessage],
        retrievedContextBlock: String?,
        userPrompt: String
    ) -> [[String: Any]] {
        var turns: [(role: String, text: String)] = []

        if let summary = historySummary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
            turns.append(("user", "【前文对话压缩摘要（请无缝延续此背景继续探讨）】\n\(summary)"))
            turns.append(("model", "明白，我已记住前文讨论的核心脉络、关键论据与你的关切点，请继续。"))
        }

        for msg in history.suffix(12) {
            let text = msg.content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let role = (msg.role == .user) ? "user" : "model"
            if turns.isEmpty && role == "model" {
                continue
            }
            if let last = turns.last, last.role == role {
                turns[turns.count - 1].text += "\n\n" + text
            } else {
                turns.append((role, text))
            }
        }

        let currentUserText: String
        if let ctx = retrievedContextBlock, !ctx.isEmpty {
            currentUserText = "\(ctx)\n\n【用户本次提问】\n\(userPrompt)"
        } else {
            currentUserText = userPrompt
        }

        if let last = turns.last, last.role == "user" {
            turns[turns.count - 1].text += "\n\n" + currentUserText
        } else {
            turns.append(("user", currentUserText))
        }

        return turns.map { [
            "role": $0.role,
            "parts": [["text": $0.text]]
        ] }
    }

    // MARK: - Rolling History Compression (Cuts Multi-Turn Input Tokens by 60-75% via Cheap Flash)

    func compressConversationHistory(
        existingSummary: String,
        newlyAgedMessages: [ChatMessage],
        modelId: String
    ) async throws -> (summary: String, usage: GeminiUsageMetadata?) {
        let excerpt = newlyAgedMessages.map { msg in
            let speaker = msg.role == .user ? "用户" : "助手"
            return "[\(speaker)] \(String(msg.content.prefix(2400)))"
        }.joined(separator: "\n\n")

        var sections: [String] = []
        if !existingSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            sections.append("【已有前文摘要】\n\(existingSummary)")
        }
        sections.append("【新增待压缩的历史对话】\n\(excerpt)")

        let prompt = """
        你是高密度对话上下文压缩器。请将以下前文摘要与新增历史轮次合并成一份 250～380 字的紧凑中文摘要，供后续对话直接作为上下文续聊。
        要求：
        1. 保留核心议题、用户表达过的观点/前提/偏好、已经讲过的关键机制/案例/数据/专有名词（保留英文术语）以及尚未展开的伏笔。
        2. 去掉寒暄、重复铺垫和修辞废话，直奔高信息密度要点，不要使用 Markdown 标题。
        3. 直接输出合并后的摘要正文，不要输出解释语。

        \(sections.joined(separator: "\n\n"))
        """

        let payload: [String: Any] = [
            "contents": [["role": "user", "parts": [["text": prompt]]]],
            "generationConfig": [
                "temperature": 0.15,
                "maxOutputTokens": 600,
                "thinkingConfig": [
                    "includeThoughts": false
                ]
            ]
        ]

        let (data, status) = try await executeWithThinkingFallback(path: "/models/\(modelId):generateContent", payload: payload)
        guard (200..<300).contains(status) else {
            throw extractAPIError(data, statusCode: status)
        }
        let decoded = try JSONDecoder().decode(GeminiStreamChunk.self, from: data)
        let text = Self.extractNonThoughtText(from: decoded).trimmingCharacters(in: .whitespacesAndNewlines)
        return (text, decoded.usageMetadata)
    }

    // MARK: - Context-Aware Voice Transcription + Self-Correction Restructuring

    func transcribeAndPolish(
        audioData: Data,
        mimeType: String = "audio/mp4",
        pipelineMode: VoicePipelineMode,
        transcribeModelId: String,
        polishModelId: String,
        enablePolish: Bool,
        context: VoiceTranscriptionContext
    ) async throws -> (result: VoicePolishResult, usages: [(modelId: String, usage: GeminiUsageMetadata)]) {
        switch pipelineMode {
        case .singlePass:
            return try await transcribeAndPolishSinglePass(
                audioData: audioData,
                mimeType: mimeType,
                modelId: polishModelId,
                enablePolish: enablePolish,
                context: context
            )
        case .twoStageTranscribe:
            // Stage 1: Dedicated verbatim ASR via gemini-transcribe-1 (fallback to singlePass on failure)
            do {
                let (rawText, asrUsage) = try await transcribeVerbatimOnly(
                    audioData: audioData,
                    mimeType: mimeType,
                    modelId: transcribeModelId,
                    context: context
                )
                var usages: [(String, GeminiUsageMetadata)] = []
                if let asrUsage { usages.append((transcribeModelId, asrUsage)) }

                let cleanRaw = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleanRaw.isEmpty else {
                    return (VoicePolishResult(rawTranscript: "", polishedQuestion: ""), usages)
                }

                if !enablePolish {
                    return (VoicePolishResult(rawTranscript: cleanRaw, polishedQuestion: cleanRaw), usages)
                }

                // Stage 2: Context-aware semantic correction & spoken-to-written restructuring
                let (polished, polishUsage) = try await polishTranscriptText(
                    rawTranscript: cleanRaw,
                    modelId: polishModelId,
                    context: context
                )
                if let polishUsage { usages.append((polishModelId, polishUsage)) }
                return (polished, usages)
            } catch {
                return try await transcribeAndPolishSinglePass(
                    audioData: audioData,
                    mimeType: mimeType,
                    modelId: polishModelId,
                    enablePolish: enablePolish,
                    context: context
                )
            }
        }
    }

    private func transcribeVerbatimOnly(
        audioData: Data,
        mimeType: String,
        modelId: String,
        context: VoiceTranscriptionContext
    ) async throws -> (text: String, usage: GeminiUsageMetadata?) {
        let hint = context.renderedHintBlock()
        let prompt = """
        请对这段中文（可能夹杂英文专业术语）语音做最高精度的逐字听写。结合下方上下文与术语词表修正同音错字，忠实保留中英混排，直接输出纯文本转写结果，不要添加任何解释或前缀。
        \(hint.isEmpty ? "" : "\n\n" + hint)
        """

        let payload: [String: Any] = [
            "contents": [[
                "role": "user",
                "parts": [
                    ["text": prompt],
                    [
                        "inlineData": [
                            "mimeType": mimeType,
                            "data": audioData.base64EncodedString()
                        ]
                    ]
                ]
            ]],
            "generationConfig": [
                "temperature": 0.05
            ]
        ]

        let (data, status) = try await executeRaw(path: "/models/\(modelId):generateContent", body: payload)
        guard (200..<300).contains(status) else {
            throw extractAPIError(data, statusCode: status)
        }
        let decoded = try JSONDecoder().decode(GeminiStreamChunk.self, from: data)
        return (Self.extractNonThoughtText(from: decoded).trimmingCharacters(in: .whitespacesAndNewlines), decoded.usageMetadata)
    }

    private func polishTranscriptText(
        rawTranscript: String,
        modelId: String,
        context: VoiceTranscriptionContext
    ) async throws -> (result: VoicePolishResult, usage: GeminiUsageMetadata?) {
        let hint = context.renderedHintBlock()
        let prompt = """
        你是高水准的中文播客对话编辑。用户正在散步并语音口述了一个问题，下面是语音转写原稿。请结合上下文与术语词表，完成两件事并以严格 JSON 返回：
        1. rawTranscript：修正明显同音错字与英文拼写后的忠实原话；
        2. polishedQuestion：在不改变原意、严禁编造未提及观点的前提下，完成深度口语整理：
           - 识别并清理中途改口/自我修正（丢弃被用户自己否掉的前半句，保留真正落脚的核心意图）；
           - 去掉“嗯、那个、就是说”等口语填充词与重复绕弯；
           - 保留用户提出的所有限定条件、反直觉假设和地道中英混排术语，重组成一段逻辑紧凑、锋芒清晰、能直接激发深度回答的工整提问。

        \(hint.isEmpty ? "" : hint + "\n\n")【语音转写原稿】
        \(rawTranscript)

        只返回严格 JSON：{"rawTranscript": "...", "polishedQuestion": "..."}
        """

        let payload: [String: Any] = [
            "contents": [[
                "role": "user",
                "parts": [["text": prompt]]
            ]],
            "generationConfig": [
                "temperature": 0.15,
                "responseMimeType": "application/json",
                "thinkingConfig": [
                    "thinkingLevel": "LOW",
                    "includeThoughts": false
                ]
            ]
        ]

        let (data, status) = try await executeWithThinkingFallback(path: "/models/\(modelId):generateContent", payload: payload)
        guard (200..<300).contains(status) else {
            throw extractAPIError(data, statusCode: status)
        }
        let decoded = try JSONDecoder().decode(GeminiStreamChunk.self, from: data)
        let text = Self.extractNonThoughtText(from: decoded)
        let cleaned = Self.stripCodeFence(text)
        guard let jsonData = cleaned.data(using: .utf8),
              let parsed = try? JSONDecoder().decode(VoicePolishResult.self, from: jsonData) else {
            return (VoicePolishResult(rawTranscript: rawTranscript, polishedQuestion: cleaned.isEmpty ? rawTranscript : cleaned), decoded.usageMetadata)
        }
        return (parsed, decoded.usageMetadata)
    }

    private func transcribeAndPolishSinglePass(
        audioData: Data,
        mimeType: String,
        modelId: String,
        enablePolish: Bool,
        context: VoiceTranscriptionContext
    ) async throws -> (result: VoicePolishResult, usages: [(modelId: String, usage: GeminiUsageMetadata)]) {
        let hint = context.renderedHintBlock()
        let instruction: String
        if enablePolish {
            instruction = """
            请仔细听这段中文（可能夹杂英文专业术语）的走路口语语音，结合下方语境与个人术语词表，完成两件事并以严格 JSON 返回：
            1. rawTranscript：忠实、高精度转写原话（结合语境与术语表修正同音错字，保留地道中英混排）；
            2. polishedQuestion：在不改变原意、严禁编造未提及观点的前提下，把散步时的零碎口语整理成工整、犀利、逻辑紧凑的提问：
               - 自动识别用户的中途改口与自我修正（去掉被否定的试探/重复，保留最终真实意图）；
               - 去掉“嗯、那个、就是说”等冗余填充词；
               - 完整保留所有具体限定条件、背景假设和中英文专业术语。
            \(hint.isEmpty ? "" : "\n" + hint + "\n")
            只返回严格 JSON：{"rawTranscript": "...", "polishedQuestion": "..."}
            """
        } else {
            instruction = """
            请结合下方语境与术语词表，高精度转写这段中文（可能夹杂英文术语）语音，以严格 JSON 返回，rawTranscript 与 polishedQuestion 填同一段转写文本：
            \(hint.isEmpty ? "" : "\n" + hint + "\n")
            {"rawTranscript": "...", "polishedQuestion": "..."}
            """
        }

        let payload: [String: Any] = [
            "contents": [[
                "role": "user",
                "parts": [
                    ["text": instruction],
                    [
                        "inlineData": [
                            "mimeType": mimeType,
                            "data": audioData.base64EncodedString()
                        ]
                    ]
                ]
            ]],
            "generationConfig": [
                "temperature": 0.1,
                "responseMimeType": "application/json",
                "thinkingConfig": [
                    "thinkingLevel": "LOW",
                    "includeThoughts": false
                ]
            ]
        ]

        let (data, status) = try await executeWithThinkingFallback(path: "/models/\(modelId):generateContent", payload: payload)
        guard (200..<300).contains(status) else {
            throw extractAPIError(data, statusCode: status)
        }

        let decoded = try JSONDecoder().decode(GeminiStreamChunk.self, from: data)
        let text = Self.extractNonThoughtText(from: decoded)
        let cleaned = Self.stripCodeFence(text)
        let usages: [(String, GeminiUsageMetadata)] = decoded.usageMetadata.map { [(modelId, $0)] } ?? []
        guard let jsonData = cleaned.data(using: .utf8),
              let parsed = try? JSONDecoder().decode(VoicePolishResult.self, from: jsonData) else {
            let fallback = VoicePolishResult(rawTranscript: cleaned, polishedQuestion: cleaned)
            return (fallback, usages)
        }
        return (parsed, usages)
    }

    // MARK: - Native Gemini TTS (supports Gemini 3.8 speechMetadata.style)

    func synthesizeSpeech(
        text: String,
        modelId: String,
        voiceName: String,
        styleInstruction: String
    ) async throws -> TTSAudioResponse {
        let speechConfig: [String: Any] = [
            "voiceConfig": [
                "prebuiltVoiceConfig": [
                    "voiceName": voiceName
                ]
            ]
        ]

        let payloadV38: [String: Any] = [
            "contents": [[
                "role": "user",
                "parts": [[
                    "text": text,
                    "speechMetadata": [
                        "style": styleInstruction
                    ]
                ]]
            ]],
            "generationConfig": [
                "responseModalities": ["AUDIO"],
                "speechConfig": speechConfig
            ]
        ]

        let (data, statusCode) = try await executeRaw(path: "/models/\(modelId):generateContent", body: payloadV38, timeout: 40)
        let finalData: Data
        if (200..<300).contains(statusCode) {
            finalData = data
        } else if statusCode == 400 {
            let fallbackPayload: [String: Any] = [
                "contents": [[
                    "role": "user",
                    "parts": [["text": text]]
                ]],
                "generationConfig": [
                    "responseModalities": ["AUDIO"],
                    "speechConfig": speechConfig
                ]
            ]
            let (fbData, fbCode) = try await executeRaw(path: "/models/\(modelId):generateContent", body: fallbackPayload, timeout: 40)
            guard (200..<300).contains(fbCode) else {
                throw extractAPIError(fbData, statusCode: fbCode)
            }
            finalData = fbData
        } else {
            throw extractAPIError(data, statusCode: statusCode)
        }

        let decoded = try JSONDecoder().decode(GeminiStreamChunk.self, from: finalData)
        guard let inline = decoded.candidates?.first?.content?.parts?.compactMap(\.inlineData).first,
              let b64 = inline.data,
              let audioBytes = Data(base64Encoded: b64) else {
            throw GeminiError.emptyAudioResponse
        }
        return TTSAudioResponse(
            audioData: audioBytes,
            mimeType: inline.mimeType ?? "audio/wav",
            usage: decoded.usageMetadata
        )
    }

    // MARK: - Initial Living Memory Bootstrap Synthesis (Text + Native Multimodal PDF/Image/Audio)

    func synthesizeInitialMemory(
        materials: [IngestedMaterial],
        modelId: String
    ) async throws -> (draft: InitialMemoryDraft, usage: GeminiUsageMetadata?) {
        let introPrompt = """
        你是 Gtalkie 的个人活记忆建档师。用户首次使用本应用，上传了以下多份个人背景材料（可能包含文本笔记、Word 文档、PDF、图片截图或语音自述）。
        请深入通读所有文本与附件内容，综合提炼出一版克制、精准、有洞察力且完全忠实于材料的「初始活记忆档案（Core Profile）」，供用户审阅确认。

        要求：
        1. rationale：用 2～3 句温润真诚的中文，向用户汇报你读完材料后对他的整体理解；
        2. identity：200 字以内，概括用户的长期背景、知识结构、职业/学科底色与思维特点；
        3. preferences：150 字以内，总结用户偏好的交流深度、语言习惯与思考风格（保留“不要阿谀奉承、坦率指出盲区与反方视角”的原则）；
        4. activeFocus：从材料中提炼 2～5 个用户当前正在聚焦的主题（topic + 简洁 context）；
        5. evolvingViews：从材料中提炼 0～5 个用户目前体现出的重要观点或立场（domain + stance），如材料中未明确表达观点可留空数组，切忌胡编。

        请严格输出 JSON（不要 Markdown 代码块）：
        {
          "rationale": "...",
          "identity": "...",
          "preferences": "...",
          "activeFocus": [{"topic": "...", "context": "..."}],
          "evolvingViews": [{"domain": "...", "stance": "..."}]
        }
        """

        var parts: [[String: Any]] = [["text": introPrompt]]
        for m in materials {
            if let text = m.extractedText, !text.isEmpty {
                parts.append(["text": "【文档：《\(m.title)》】\n\(String(text.prefix(65000)))"])
            } else if let bin = m.binaryData {
                parts.append(["text": "【附件：《\(m.title)》（\(m.mimeType)），请直接读取下方原生内容】"])
                parts.append([
                    "inlineData": [
                        "mimeType": m.mimeType,
                        "data": bin.base64EncodedString()
                    ]
                ])
            }
        }

        let payload: [String: Any] = [
            "contents": [["role": "user", "parts": parts]],
            "generationConfig": [
                "temperature": 0.25,
                "responseMimeType": "application/json",
                "thinkingConfig": [
                    "thinkingLevel": "MEDIUM",
                    "includeThoughts": false
                ]
            ]
        ]

        let (data, status) = try await executeWithThinkingFallback(path: "/models/\(modelId):generateContent", payload: payload)
        guard (200..<300).contains(status) else {
            throw extractAPIError(data, statusCode: status)
        }
        let decoded = try JSONDecoder().decode(GeminiStreamChunk.self, from: data)
        let text = Self.extractNonThoughtText(from: decoded)
        let cleaned = Self.stripCodeFence(text)
        guard let jsonData = cleaned.data(using: .utf8),
              let draft = try? JSONDecoder().decode(InitialMemoryDraft.self, from: jsonData) else {
            throw GeminiError.decodingError("无法解析初始记忆草案 JSON")
        }
        return (draft, decoded.usageMetadata)
    }

    /// Converts scanned PDFs, images, or audio memos into faithful readable Markdown for Notebook FTS5 + Embedding indexing.
    func extractReadableDocumentText(
        material: IngestedMaterial,
        modelId: String
    ) async throws -> (text: String, usage: GeminiUsageMetadata?) {
        if let already = material.extractedText, !already.isEmpty {
            return (already, nil)
        }
        guard let bin = material.binaryData else {
            throw GeminiError.decodingError("无可读内容")
        }

        let prompt = """
        请忠实、完整地提取或转写这份附件（《\(material.title)》，类型 \(material.mimeType)）中的全部知识、观点与文字信息，整理成干净易读的纯文本 / Markdown 笔记，保留原有中英文专有名词与逻辑结构，不要添加多余开场白。
        """
        let payload: [String: Any] = [
            "contents": [[
                "role": "user",
                "parts": [
                    ["text": prompt],
                    [
                        "inlineData": [
                            "mimeType": material.mimeType,
                            "data": bin.base64EncodedString()
                        ]
                    ]
                ]
            ]],
            "generationConfig": [
                "temperature": 0.1,
                "thinkingConfig": [
                    "includeThoughts": false
                ]
            ]
        ]

        let (data, status) = try await executeWithThinkingFallback(path: "/models/\(modelId):generateContent", payload: payload)
        guard (200..<300).contains(status) else {
            throw extractAPIError(data, statusCode: status)
        }
        let decoded = try JSONDecoder().decode(GeminiStreamChunk.self, from: data)
        return (Self.extractNonThoughtText(from: decoded).trimmingCharacters(in: .whitespacesAndNewlines), decoded.usageMetadata)
    }

    // MARK: - Silent Reflection & Structured Memory Diff

    func reflectConversation(
        modelId: String,
        currentProfile: CoreProfile,
        messages: [ChatMessage]
    ) async throws -> (output: ReflectionModelOutput, usage: GeminiUsageMetadata?) {
        let transcript = messages.suffix(16).map { msg in
            let speaker = msg.role == .user ? "用户" : "Gtalkie"
            return "[\(speaker)] \(msg.content.prefix(1600))"
        }.joined(separator: "\n\n")

        let prompt = """
        你是 Gtalkie 的后台静默记忆提炼器。请阅读用户当前的「Core Profile」和刚才完成的对话，产出一个克制、高质量的结构化 MemoryDiff JSON。

        严格原则：
        1. 只提炼真正有长期价值的新认知、兴趣聚焦或观点演变；如果没有实质变化，对应字段请填 null 或空数组，切忌强行编造。
        2. identityUpdate 与 preferencesUpdate 只有在确有新增长期背景/偏好时才填写；如果填写，必须是融合了旧内容与新信息的「完整替换文本」（不要只写一句片段导致覆盖丢失原有内容）。没有变化请务必填 null。
        3. focusAdditions 记录值得在未来 2～3 周记住的近期关注主题（最多 2 条）；focusArchives 列出已明显过时不再关注的旧主题名。
        4. viewEvolutions 记录用户的新立场或推翻/修正了旧看法。
        5. episodeTitle/episodeSummary/episodeInsights/episodeKeywords 必须总是产出，浓缩本次对话精华供未来检索。

        【当前 Core Profile】
        \(currentProfile.renderedForPrompt())

        【本轮对话】
        \(transcript)

        请严格输出如下 JSON 结构（不要包含 Markdown 代码块）：
        {
          "identityUpdate": null,
          "preferencesUpdate": null,
          "focusAdditions": [{"topic": "...", "context": "..."}],
          "focusArchives": [],
          "viewEvolutions": [{"domain": "...", "previousStance": null, "newStance": "...", "reason": "..."}],
          "episodeTitle": "简洁准确的对话标题",
          "episodeSummary": "120字以内核心摘要",
          "episodeInsights": ["洞察1", "洞察2"],
          "episodeKeywords": ["关键词1", "关键词2", "关键词3"],
          "summaryNote": "用一句话说明本次记忆更新了什么（无档案变更则写仅归档对话卡片）"
        }
        """

        let payload: [String: Any] = [
            "contents": [["role": "user", "parts": [["text": prompt]]]],
            "generationConfig": [
                "temperature": 0.2,
                "responseMimeType": "application/json",
                "thinkingConfig": [
                    "includeThoughts": false
                ]
            ]
        ]

        let (data, status) = try await executeWithThinkingFallback(path: "/models/\(modelId):generateContent", payload: payload)
        guard (200..<300).contains(status) else {
            throw extractAPIError(data, statusCode: status)
        }

        let decoded = try JSONDecoder().decode(GeminiStreamChunk.self, from: data)
        let text = Self.extractNonThoughtText(from: decoded)
        let cleaned = Self.stripCodeFence(text)
        guard let jsonData = cleaned.data(using: .utf8),
              let output = try? JSONDecoder().decode(ReflectionModelOutput.self, from: jsonData) else {
            throw GeminiError.decodingError("无法解析记忆反思 JSON")
        }
        return (output, decoded.usageMetadata)
    }

    // MARK: - Semantic Embedding (gemini-embedding-2)

    func embedText(_ text: String, modelId: String) async throws -> (vector: [Float], estimatedTokens: Int) {
        let trimmed = String(text.prefix(6000))
        let payload: [String: Any] = [
            "model": "models/\(modelId)",
            "content": [
                "parts": [["text": trimmed]]
            ],
            "outputDimensionality": 768
        ]
        let req = try makeRequest(path: "/models/\(modelId):embedContent", body: payload, timeout: 12)
        let data: Data
        let resp: URLResponse
        do {
            (data, resp) = try await activeSession().data(for: req)
        } catch {
            throw recordAndNormalizeNetworkError(error)
        }
        if Self.isHTMLCaptiveResponse(data: data, response: resp) {
            needsFreshSession = true
            lastNetworkErrorAt = Date()
            throw GeminiError.captivePortalDetected
        }
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw extractAPIError(data, statusCode: http.statusCode)
        }
        struct EmbedResp: Codable {
            struct Embedding: Codable { let values: [Float] }
            let embedding: Embedding?
        }
        let decoded = try JSONDecoder().decode(EmbedResp.self, from: data)
        let vec = decoded.embedding?.values ?? []
        let approxTokens = max(1, trimmed.count / 2)
        return (vec, approxTokens)
    }

    // MARK: - Helpers

    private func executeWithThinkingFallback(path: String, payload: [String: Any]) async throws -> (Data, Int) {
        let (data, code) = try await executeRaw(path: path, body: payload)
        if code == 400 {
            var stripped = payload
            if var gc = stripped["generationConfig"] as? [String: Any] {
                gc.removeValue(forKey: "thinkingConfig")
                stripped["generationConfig"] = gc
            }
            return try await executeRaw(path: path, body: stripped)
        }
        return (data, code)
    }

    private func executeRaw(path: String, body: [String: Any], timeout: TimeInterval = 60) async throws -> (Data, Int) {
        let req = try makeRequest(path: path, body: body, timeout: timeout)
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
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        return (data, code)
    }

    private static func extractNonThoughtText(from chunk: GeminiStreamChunk) -> String {
        chunk.candidates?.first?.content?.parts?
            .filter { $0.thought != true }
            .compactMap(\.text)
            .joined() ?? ""
    }

    private static func stripCodeFence(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("```") {
            if let firstNewline = s.firstIndex(of: "\n") {
                s = String(s[s.index(after: firstNewline)...])
            }
            if s.hasSuffix("```") {
                s = String(s.dropLast(3))
            }
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
