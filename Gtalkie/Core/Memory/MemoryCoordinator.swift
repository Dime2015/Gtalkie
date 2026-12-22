import Accelerate
import Foundation
import Observation

@MainActor
@Observable
final class MemoryCoordinator {
    var coreProfile: CoreProfile = .defaultProfile
    var revisions: [MemoryRevision] = []
    var pendingDiffs: [MemoryDiff] = []
    var episodes: [EpisodeCard] = []
    var notebooks: [Notebook] = []
    var isReflecting: Bool = false
    var isIndexingNotebook: Bool = false
    var statusBanner: String?

    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }()
    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    func loadAll() async {
        coreProfile = await SQLiteDB.shared.loadCoreProfile()
        revisions = await SQLiteDB.shared.listMemoryRevisions()
        pendingDiffs = await SQLiteDB.shared.listPendingDiffs()
        episodes = await SQLiteDB.shared.listEpisodes()
        notebooks = await SQLiteDB.shared.listNotebooks()
        await autoDecayStaleFocusIfNeeded()
    }

    // MARK: - Layer 1: Initial Memory Bootstrap from User Materials

    func generateInitialMemoryDraft(
        materials: [IngestedMaterial],
        settings: AppSettings,
        quotaTracker: QuotaTracker
    ) async throws -> InitialMemoryDraft {
        guard KeychainStore.hasAPIKey() else {
            throw GeminiError.missingAPIKey
        }
        guard quotaTracker.canSendNewRequest(settings: settings) else {
            if case .hardStopped(let spent, let limit) = quotaTracker.state(for: settings) {
                throw GeminiError.quotaExceeded(spent: spent, limit: limit)
            }
            throw GeminiError.quotaExceeded(spent: quotaTracker.totalMonthlyUSD, limit: settings.hardStopUSD)
        }

        let modelId = settings.voicePolishModelId.isEmpty ? "gemini-4-hydrogen" : settings.voicePolishModelId
        let (draft, usage) = try await GeminiClient.shared.synthesizeInitialMemory(
            materials: materials,
            modelId: modelId
        )
        if let usage {
            await quotaTracker.record(
                category: .reflection,
                modelId: modelId,
                promptTokens: usage.prompt,
                cachedTokens: usage.cached,
                outputTokens: usage.candidates,
                thoughtTokens: usage.thoughts,
                audioOutputTokens: 0,
                groundingCalls: 0
            )
        }
        return draft
    }

    func saveIngestedMaterialAsNotebook(
        _ material: IngestedMaterial,
        isDefaultPinned: Bool = false,
        settings: AppSettings,
        quotaTracker: QuotaTracker
    ) async throws {
        isIndexingNotebook = true
        defer { isIndexingNotebook = false }

        let resolvedText: String
        if let text = material.extractedText, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            resolvedText = text
        } else {
            guard KeychainStore.hasAPIKey() else {
                throw GeminiError.missingAPIKey
            }
            guard quotaTracker.canSendNewRequest(settings: settings) else {
                throw GeminiError.quotaExceeded(spent: quotaTracker.totalMonthlyUSD, limit: settings.hardStopUSD)
            }
            let (extracted, usage) = try await GeminiClient.shared.extractReadableDocumentText(
                material: material,
                modelId: settings.flashModelId
            )
            if let usage {
                await quotaTracker.record(
                    category: .reflection,
                    modelId: settings.flashModelId,
                    promptTokens: usage.prompt,
                    cachedTokens: usage.cached,
                    outputTokens: usage.candidates,
                    thoughtTokens: usage.thoughts,
                    audioOutputTokens: 0,
                    groundingCalls: 0
                )
            }
            resolvedText = extracted
        }

        guard !resolvedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DocumentIngestionError.emptyOrUnreadable(material.title)
        }

        await saveNotebook(
            title: material.title,
            content: resolvedText,
            isDefaultPinned: isDefaultPinned,
            settings: settings,
            quotaTracker: quotaTracker
        )
    }

    func commitInitialMemoryDraft(
        _ draft: InitialMemoryDraft,
        uploadedMaterials: [IngestedMaterial],
        alsoSaveToNotebooks: Bool,
        settings: AppSettings,
        quotaTracker: QuotaTracker
    ) async {
        let now = Date()
        let previous = coreProfile
        let focusItems = draft.activeFocus
            .filter { !$0.topic.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .map {
                ActiveFocusItem(
                    id: UUID().uuidString,
                    topic: $0.topic.trimmingCharacters(in: .whitespacesAndNewlines),
                    context: $0.context.trimmingCharacters(in: .whitespacesAndNewlines),
                    lastMentionedAt: now,
                    weight: 1.0
                )
            }
        let viewItems = draft.evolvingViews
            .filter { !$0.domain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !$0.stance.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .map {
                EvolvingViewItem(
                    id: UUID().uuidString,
                    domain: $0.domain.trimmingCharacters(in: .whitespacesAndNewlines),
                    stance: $0.stance.trimmingCharacters(in: .whitespacesAndNewlines),
                    updatedAt: now,
                    evolutionNote: "初始记忆建档"
                )
            }

        let next = CoreProfile(
            identity: draft.identity.trimmingCharacters(in: .whitespacesAndNewlines),
            preferences: draft.preferences.trimmingCharacters(in: .whitespacesAndNewlines),
            activeFocus: focusItems,
            evolvingViews: viewItems,
            archivedFocus: previous.archivedFocus,
            updatedAt: now
        )

        let diffJSON = (try? String(data: encoder.encode(draft), encoding: .utf8)) ?? "{}"
        await persistProfileTransition(
            previous: previous,
            next: next,
            conversationId: nil,
            summaryNote: "基于上传材料生成初始活记忆",
            diffJSON: diffJSON
        )

        if alsoSaveToNotebooks {
            for item in uploadedMaterials {
                try? await saveIngestedMaterialAsNotebook(
                    item,
                    isDefaultPinned: false,
                    settings: settings,
                    quotaTracker: quotaTracker
                )
            }
        }

        statusBanner = "你的初始活记忆已正式启用，之后的每次深度对话都会在此基础上自然演化。"
    }

    // MARK: - Layer 1: Manual Edit & Time Decay

    func saveManualProfileEdit(_ updated: CoreProfile, note: String = "手动编辑核心档案") async {
        let prev = coreProfile
        var next = updated
        next.updatedAt = Date()
        await persistProfileTransition(previous: prev, next: next, conversationId: nil, summaryNote: note, diffJSON: "{}")
    }

    private func autoDecayStaleFocusIfNeeded() async {
        let now = Date()
        var stale: [ActiveFocusItem] = []
        var fresh: [ActiveFocusItem] = []
        for item in coreProfile.activeFocus {
            let days = now.timeIntervalSince(item.lastMentionedAt) / 86400.0
            if days > 21 {
                stale.append(item)
            } else {
                fresh.append(item)
            }
        }
        guard !stale.isEmpty else { return }
        var next = coreProfile
        next.activeFocus = fresh
        next.archivedFocus.insert(contentsOf: stale, at: 0)
        next.archivedFocus = Array(next.archivedFocus.prefix(30))
        next.updatedAt = now
        coreProfile = next
        await SQLiteDB.shared.saveCoreProfile(next)
    }

    // MARK: - Layer 2: Silent Reflection & Memory Diff

    @discardableResult
    func reflectOnConversation(
        conversation: Conversation,
        messages: [ChatMessage],
        settings: AppSettings,
        quotaTracker: QuotaTracker,
        isManual: Bool = false
    ) async -> Bool {
        guard !isReflecting else { return false }
        guard messages.count >= 2 else {
            if isManual { statusBanner = "当前对话轮次不足，至少完成一问一答后再提炼记忆。" }
            return false
        }
        guard KeychainStore.hasAPIKey() else {
            if isManual { statusBanner = "请先配置 Gemini API Key。" }
            return false
        }
        guard quotaTracker.canSendNewRequest(settings: settings) else {
            if isManual { statusBanner = "已达本月额度熔断线，暂未执行记忆提炼。" }
            return false
        }

        isReflecting = true
        defer { isReflecting = false }

        do {
            let (output, usage) = try await GeminiClient.shared.reflectConversation(
                modelId: settings.flashModelId,
                currentProfile: coreProfile,
                messages: messages
            )

            if let usage {
                await quotaTracker.record(
                    category: .reflection,
                    modelId: settings.flashModelId,
                    promptTokens: usage.prompt,
                    cachedTokens: usage.cached,
                    outputTokens: usage.candidates,
                    thoughtTokens: usage.thoughts,
                    audioOutputTokens: 0,
                    groundingCalls: 0
                )
            }

            let diff = MemoryDiff(
                id: UUID().uuidString,
                conversationId: conversation.id,
                createdAt: Date(),
                identityUpdate: output.identityUpdate?.nilIfBlank,
                preferencesUpdate: output.preferencesUpdate?.nilIfBlank,
                focusAdditions: output.focusAdditions ?? [],
                focusArchives: output.focusArchives ?? [],
                viewEvolutions: output.viewEvolutions ?? [],
                episodeTitle: output.episodeTitle?.nilIfBlank ?? conversation.title,
                episodeSummary: output.episodeSummary?.nilIfBlank ?? "",
                episodeInsights: output.episodeInsights ?? [],
                episodeKeywords: output.episodeKeywords ?? [],
                summaryNote: output.summaryNote?.nilIfBlank ?? "归档本轮深度对话记忆"
            )

            // Layer 3 Episode Card + semantic embedding
            let card = EpisodeCard(
                id: "ep_\(conversation.id)",
                conversationId: conversation.id,
                title: diff.episodeTitle,
                summary: diff.episodeSummary,
                insights: diff.episodeInsights,
                keywords: diff.episodeKeywords,
                createdAt: Date()
            )
            let embedInput = ([card.title, card.summary] + card.insights + card.keywords).joined(separator: "\n")
            var vector: [Float]? = nil
            if quotaTracker.canSendNewRequest(settings: settings),
               let emb = try? await GeminiClient.shared.embedText(embedInput, modelId: settings.embeddingModelId) {
                vector = emb.vector
                await quotaTracker.record(
                    category: .embedding,
                    modelId: settings.embeddingModelId,
                    promptTokens: emb.estimatedTokens,
                    cachedTokens: 0,
                    outputTokens: 0,
                    thoughtTokens: 0,
                    audioOutputTokens: 0,
                    groundingCalls: 0
                )
            }
            await SQLiteDB.shared.upsertEpisode(card, embedding: vector)
            episodes = await SQLiteDB.shared.listEpisodes()

            if diff.hasProfileChanges {
                if settings.autoApplyMemoryDiff {
                    await applyDiff(diff)
                    statusBanner = "活记忆已演化：\(diff.summaryNote)"
                } else {
                    await SQLiteDB.shared.savePendingDiff(diff)
                    pendingDiffs = await SQLiteDB.shared.listPendingDiffs()
                    statusBanner = "有 1 条新的记忆演化建议待确认"
                }
            } else if isManual {
                statusBanner = "已归档对话记忆卡片「\(card.title)」（核心档案无需改动）"
            }

            // Targeted UPDATE instead of stale full-row upsert
            await SQLiteDB.shared.markConversationReflected(id: conversation.id)
            return true
        } catch {
            print("[MemoryCoordinator] reflection failed: \(error)")
            if isManual {
                statusBanner = "记忆提炼失败：\(error.localizedDescription)"
            }
            return false
        }
    }

    func applyDiff(_ diff: MemoryDiff) async {
        let previous = coreProfile
        var next = coreProfile

        if let idUpdate = diff.identityUpdate {
            next.identity = idUpdate
        }
        if let prefUpdate = diff.preferencesUpdate {
            next.preferences = prefUpdate
        }

        for archiveTopic in diff.focusArchives {
            if let idx = next.activeFocus.firstIndex(where: {
                $0.topic.localizedCaseInsensitiveContains(archiveTopic) || archiveTopic.localizedCaseInsensitiveContains($0.topic)
            }) {
                let removed = next.activeFocus.remove(at: idx)
                next.archivedFocus.insert(removed, at: 0)
            }
        }
        next.archivedFocus = Array(next.archivedFocus.prefix(30))

        for add in diff.focusAdditions {
            if let idx = next.activeFocus.firstIndex(where: {
                $0.topic.localizedCaseInsensitiveContains(add.topic) || add.topic.localizedCaseInsensitiveContains($0.topic)
            }) {
                next.activeFocus[idx].context = add.context
                next.activeFocus[idx].lastMentionedAt = Date()
                next.activeFocus[idx].weight = 1.0
            } else {
                next.activeFocus.insert(ActiveFocusItem(
                    id: UUID().uuidString,
                    topic: add.topic,
                    context: add.context,
                    lastMentionedAt: Date(),
                    weight: 1.0
                ), at: 0)
            }
        }
        next.activeFocus = Array(next.activeFocus.prefix(10))

        for evo in diff.viewEvolutions {
            if let idx = next.evolvingViews.firstIndex(where: {
                $0.domain.localizedCaseInsensitiveContains(evo.domain) || evo.domain.localizedCaseInsensitiveContains($0.domain)
            }) {
                let prevStr = evo.previousStance ?? next.evolvingViews[idx].stance
                next.evolvingViews[idx].stance = evo.newStance
                next.evolvingViews[idx].updatedAt = Date()
                next.evolvingViews[idx].evolutionNote = "从「\(prevStr.prefix(40))」演变：\(evo.reason)"
            } else {
                next.evolvingViews.insert(EvolvingViewItem(
                    id: UUID().uuidString,
                    domain: evo.domain,
                    stance: evo.newStance,
                    updatedAt: Date(),
                    evolutionNote: evo.reason
                ), at: 0)
            }
        }
        next.evolvingViews = Array(next.evolvingViews.prefix(16))
        next.updatedAt = Date()

        let diffJSON = (try? String(data: encoder.encode(diff), encoding: .utf8)) ?? "{}"
        await persistProfileTransition(
            previous: previous,
            next: next,
            conversationId: diff.conversationId,
            summaryNote: diff.summaryNote,
            diffJSON: diffJSON
        )

        await SQLiteDB.shared.deletePendingDiff(id: diff.id)
        pendingDiffs = await SQLiteDB.shared.listPendingDiffs()
    }

    func dismissPendingDiff(_ diff: MemoryDiff) async {
        await SQLiteDB.shared.deletePendingDiff(id: diff.id)
        pendingDiffs = await SQLiteDB.shared.listPendingDiffs()
    }

    func rollback(to revision: MemoryRevision) async {
        guard let data = revision.previousProfileJSON.data(using: .utf8),
              let restored = try? decoder.decode(CoreProfile.self, from: data) else { return }
        let current = coreProfile
        await persistProfileTransition(
            previous: current,
            next: restored,
            conversationId: nil,
            summaryNote: "回溯撤销：\(revision.summaryNote)",
            diffJSON: "{}"
        )
    }

    private func persistProfileTransition(
        previous: CoreProfile,
        next: CoreProfile,
        conversationId: String?,
        summaryNote: String,
        diffJSON: String
    ) async {
        coreProfile = next
        await SQLiteDB.shared.saveCoreProfile(next)

        let prevJSON = (try? String(data: encoder.encode(previous), encoding: .utf8)) ?? "{}"
        let nextJSON = (try? String(data: encoder.encode(next), encoding: .utf8)) ?? "{}"
        let rev = MemoryRevision(
            id: UUID().uuidString,
            createdAt: Date(),
            conversationId: conversationId,
            summaryNote: summaryNote,
            diffJSON: diffJSON,
            previousProfileJSON: prevJSON,
            newProfileJSON: nextJSON
        )
        await SQLiteDB.shared.insertMemoryRevision(rev)
        revisions = await SQLiteDB.shared.listMemoryRevisions()
    }

    // MARK: - Layer 3: Notebook Library (Chunking + FTS5 + Per-Chunk Quota-Safe Embedding)

    func saveNotebook(
        existingId: String? = nil,
        title: String,
        content: String,
        isDefaultPinned: Bool,
        settings: AppSettings,
        quotaTracker: QuotaTracker
    ) async {
        isIndexingNotebook = true
        defer { isIndexingNotebook = false }

        let notebookId = existingId ?? UUID().uuidString
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "未命名笔记" : title.trimmingCharacters(in: .whitespacesAndNewlines)
        let pieces = Self.chunkNotebookText(content, targetSize: 520)

        var builtChunks: [NotebookChunk] = []
        let hasKey = KeychainStore.hasAPIKey()

        for (idx, piece) in pieces.enumerated() {
            var vec: [Float]? = nil
            // Check quota on EVERY chunk so importing large docs cannot breach hard-stop
            if hasKey && quotaTracker.canSendNewRequest(settings: settings) {
                if let emb = try? await GeminiClient.shared.embedText("\(cleanTitle)\n\(piece)", modelId: settings.embeddingModelId) {
                    vec = emb.vector
                    await quotaTracker.record(
                        category: .embedding,
                        modelId: settings.embeddingModelId,
                        promptTokens: emb.estimatedTokens,
                        cachedTokens: 0,
                        outputTokens: 0,
                        thoughtTokens: 0,
                        audioOutputTokens: 0,
                        groundingCalls: 0
                    )
                }
            }
            builtChunks.append(NotebookChunk(
                id: "\(notebookId)_ch_\(idx)",
                notebookId: notebookId,
                notebookTitle: cleanTitle,
                chunkIndex: idx,
                content: piece,
                embedding: vec
            ))
        }

        let nb = Notebook(
            id: notebookId,
            title: cleanTitle,
            rawContent: content,
            isDefaultPinned: isDefaultPinned,
            chunkCount: builtChunks.count,
            updatedAt: Date()
        )
        await SQLiteDB.shared.upsertNotebook(nb, chunks: builtChunks)
        notebooks = await SQLiteDB.shared.listNotebooks()
    }

    func toggleNotebookDefaultPinned(_ notebook: Notebook) async {
        await SQLiteDB.shared.updateNotebookPinned(id: notebook.id, pinned: !notebook.isDefaultPinned)
        notebooks = await SQLiteDB.shared.listNotebooks()
    }

    func deleteNotebook(_ notebook: Notebook) async {
        await SQLiteDB.shared.deleteNotebook(id: notebook.id)
        notebooks = await SQLiteDB.shared.listNotebooks()
    }

    // MARK: - Layer 3: Hybrid Retrieval (CJK FTS5 + vDSP Cosine Similarity + RRF)

    func retrieveRelevantContext(
        for query: String,
        excludedNotebookIds: Set<String>,
        settings: AppSettings,
        quotaTracker: QuotaTracker,
        topK: Int = 3
    ) async -> [RetrievedContextSnippet] {
        let allEpisodes = await SQLiteDB.shared.loadAllEpisodesWithEmbeddings()
        let allChunks = await SQLiteDB.shared.loadAllNotebookChunks()
            .filter { !excludedNotebookIds.contains($0.notebookId) }

        guard !allEpisodes.isEmpty || !allChunks.isEmpty else { return [] }

        let ftsEpisodeIds = await SQLiteDB.shared.searchEpisodeIdsFTS(query: query, limit: 8)
        let ftsChunkIds = await SQLiteDB.shared.searchNotebookChunkIdsFTS(query: query, limit: 8)

        var queryVec: [Float]? = nil
        if KeychainStore.hasAPIKey() && quotaTracker.canSendNewRequest(settings: settings) {
            if let emb = try? await GeminiClient.shared.embedText(query, modelId: settings.embeddingModelId) {
                queryVec = emb.vector
                await quotaTracker.record(
                    category: .embedding,
                    modelId: settings.embeddingModelId,
                    promptTokens: emb.estimatedTokens,
                    cachedTokens: 0,
                    outputTokens: 0,
                    thoughtTokens: 0,
                    audioOutputTokens: 0,
                    groundingCalls: 0
                )
            }
        }

        var scores: [String: Double] = [:]
        var snippetLookup: [String: RetrievedContextSnippet] = [:]

        for (rank, id) in ftsEpisodeIds.enumerated() {
            scores["ep::\(id)", default: 0] += 1.0 / Double(60 + rank + 1)
        }
        for (rank, id) in ftsChunkIds.enumerated() {
            scores["nb::\(id)", default: 0] += 1.0 / Double(60 + rank + 1)
        }

        if let qv = queryVec, !qv.isEmpty {
            let epSemantic = allEpisodes.compactMap { (card, vec) -> (String, Double)? in
                guard let vec, vec.count == qv.count else { return nil }
                let sim = Self.cosineSimilarity(qv, vec)
                return sim > 0.42 ? (card.id, Double(sim)) : nil
            }.sorted { $0.1 > $1.1 }.prefix(8)

            for (rank, pair) in epSemantic.enumerated() {
                scores["ep::\(pair.0)", default: 0] += 1.35 / Double(60 + rank + 1)
            }

            let nbSemantic = allChunks.compactMap { chunk -> (String, Double)? in
                guard let vec = chunk.embedding, vec.count == qv.count else { return nil }
                let sim = Self.cosineSimilarity(qv, vec)
                return sim > 0.42 ? (chunk.id, Double(sim)) : nil
            }.sorted { $0.1 > $1.1 }.prefix(8)

            for (rank, pair) in nbSemantic.enumerated() {
                scores["nb::\(pair.0)", default: 0] += 1.35 / Double(60 + rank + 1)
            }
        }

        for (card, _) in allEpisodes {
            let key = "ep::\(card.id)"
            if let sc = scores[key] {
                let body = card.summary + (card.insights.isEmpty ? "" : "\n要点：" + card.insights.joined(separator: "；"))
                snippetLookup[key] = RetrievedContextSnippet(
                    id: key,
                    sourceType: "episode",
                    sourceTitle: card.title,
                    excerpt: body,
                    score: sc
                )
            }
        }
        for chunk in allChunks {
            let key = "nb::\(chunk.id)"
            if let sc = scores[key] {
                snippetLookup[key] = RetrievedContextSnippet(
                    id: key,
                    sourceType: "notebook",
                    sourceTitle: chunk.notebookTitle,
                    excerpt: chunk.content,
                    score: sc
                )
            }
        }

        return snippetLookup.values
            .sorted { $0.score > $1.score }
            .prefix(topK)
            .map { $0 }
    }

    // MARK: - Helpers

    private static func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var dot: Float = 0
        var magA: Float = 0
        var magB: Float = 0
        vDSP_dotpr(a, 1, b, 1, &dot, vDSP_Length(a.count))
        vDSP_svesq(a, 1, &magA, vDSP_Length(a.count))
        vDSP_svesq(b, 1, &magB, vDSP_Length(b.count))
        let denom = sqrt(magA) * sqrt(magB)
        return denom > 0 ? (dot / denom) : 0
    }

    /// Splits Markdown / plain text cleanly along double-newlines, single-newlines, and sentence boundaries.
    static func chunkNotebookText(_ raw: String, targetSize: Int = 520) -> [String] {
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n")
        let doubleSplit = normalized
            .components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let paragraphs: [String]
        if doubleSplit.count <= 1 && normalized.count > targetSize {
            paragraphs = normalized
                .components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        } else {
            paragraphs = doubleSplit
        }

        let terminators: Set<Character> = ["。", "！", "？", ".", "!", "?", "；"]
        var chunks: [String] = []
        var buffer = ""
        for para in paragraphs {
            if buffer.isEmpty {
                buffer = para
            } else if buffer.count + para.count + 2 <= targetSize {
                buffer += "\n\n" + para
            } else {
                chunks.append(buffer)
                buffer = para
            }
            while buffer.count > targetSize + 200 {
                // Prefer sentence boundary near targetSize
                var bestIdx: String.Index?
                var count = 0
                for idx in buffer.indices {
                    count += 1
                    if count >= targetSize / 2 && terminators.contains(buffer[idx]) {
                        bestIdx = buffer.index(after: idx)
                    }
                    if count >= targetSize + 80 && bestIdx != nil { break }
                }
                let splitIdx = bestIdx ?? buffer.index(buffer.startIndex, offsetBy: min(targetSize, buffer.count))
                chunks.append(String(buffer[..<splitIdx]).trimmingCharacters(in: .whitespacesAndNewlines))
                buffer = String(buffer[splitIdx...]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        if !buffer.isEmpty {
            chunks.append(buffer)
        }
        return chunks
    }
}

private extension String {
    var nilIfBlank: String? {
        let t = trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
}
