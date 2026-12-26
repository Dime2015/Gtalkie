import Foundation
import Network
import Observation
import SwiftUI

enum TalkActivityPhase: Equatable {
    case idle
    case transcribing
    case retrievingMemory
    case thinking
    case searching(Int)
    case streamingAnswer

    var label: String? {
        switch self {
        case .idle: return nil
        case .transcribing: return "整理中"
        case .retrievingMemory: return "回忆中"
        case .thinking: return "思考中"
        case .searching(let count): return count > 0 ? "已检索 \(count) 篇" : "搜索中"
        case .streamingAnswer: return "生成中"
        }
    }
}

@MainActor
@Observable
final class AppStore {
    var settings: AppSettings = AppSettings()
    var hasAPIKey: Bool = false
    var hasOpenRouterAPIKey: Bool = false

    var folders: [ConversationFolder] = []
    var conversations: [Conversation] = []
    var currentConversation: Conversation?
    var messages: [ChatMessage] = []

    var activityPhase: TalkActivityPhase = .idle
    var errorBanner: String?
    var pendingVoiceDraft: VoicePolishResult?
    var voicePolishingPreview: String = ""
    var selectedTab: Int = 0
    var showPodcastPlayerSheet: Bool = false
    var showSettingsSheet: Bool = false
    var isSidebarOpen: Bool = false
    var scrollToMessageId: String?

    var shouldShowCompactPodcastBar: Bool {
        (player.activeMessageId != nil && player.activeMessageId?.hasPrefix("_audition_") == false) || player.isWaitingForFirstAudio
    }

    var isViewingActivePodcastConversation: Bool {
        guard selectedTab == 0,
              let playingConvId = player.activeConversationId,
              let curConvId = currentConversation?.id else {
            return false
        }
        return playingConvId == curConvId
    }

    func handleCompactPodcastBarTap() async {
        if isViewingActivePodcastConversation || player.activeConversationId == nil {
            showPodcastPlayerSheet = true
            return
        }
        guard let targetConvId = player.activeConversationId else {
            showPodcastPlayerSheet = true
            return
        }

        var target = conversations.first(where: { $0.id == targetConvId })
        if target == nil {
            conversations = await SQLiteDB.shared.listConversations()
            target = conversations.first(where: { $0.id == targetConvId })
        }

        if let conv = target {
            let targetMsgId = player.activeMessageId
            selectedTab = 0
            if currentConversation?.id != conv.id {
                await selectConversation(conv)
            }
            if let targetMsgId {
                scrollToMessageId = targetMsgId
            }
        } else {
            showPodcastPlayerSheet = true
        }
    }

    let quotaTracker = QuotaTracker()
    let memory = MemoryCoordinator()
    let recorder = SpeechRecorder()
    let player = PodcastPlaybackEngine.shared

    private var activeChatTask: Task<Void, Never>?
    private var activeStreamingMessageId: String?
    private var activeVoicePolishTask: Task<Void, Never>?
    private var idleReflectionTask: Task<Void, Never>?
    private var historyCompressionTask: Task<Void, Never>?
    private var pathMonitor: NWPathMonitor?
    private var lastNetworkPathSignature: String = ""

    private let verbatimRecentMessageCount = 4

    var isBusy: Bool { activityPhase != .idle }
    var isGeneratingResponse: Bool {
        activeChatTask != nil && activityPhase != .idle && activityPhase != .transcribing
    }

    func bootstrap() async {
        hasAPIKey = KeychainStore.hasAPIKey()
        hasOpenRouterAPIKey = KeychainStore.hasOpenRouterAPIKey()
        settings = await SQLiteDB.shared.loadSettings()
        player.setPlaybackRate(settings.playbackRate)
        startForegroundNetworkMonitor()

        // Wire live audio duration & lock-screen speed callbacks back into AppStore
        player.onDurationUpdated = { [weak self] messageId, duration in
            guard let self else { return }
            if let idx = self.messages.firstIndex(where: { $0.id == messageId }) {
                self.messages[idx].totalAudioDuration = duration
            }
        }
        player.onPlaybackRateChanged = { [weak self] newRate in
            guard let self else { return }
            self.settings.playbackRate = newRate
            let snap = self.settings
            Task { await SQLiteDB.shared.saveSettings(snap) }
        }

        await quotaTracker.reload()
        await memory.loadAll()
        folders = await SQLiteDB.shared.listFolders()
        conversations = await SQLiteDB.shared.listConversations()

        // Launch straight onto a clean fresh dialogue canvas (just like Claude iOS); history lives in the right-swipe sidebar!
        await startNewConversation()

        // Silently compress any legacy .wav audio caches into 32 kbps .m4a and enforce 300 MB LRU cap
        let activePlaybackId = player.activeMessageId
        Task.detached(priority: .utility) {
            AudioDiskCache.shared.cleanupOrphanAuditionWavs()
            let wavChunks = await SQLiteDB.shared.listWavAudioChunks()
            for rec in wavChunks {
                if rec.messageId == activePlaybackId { continue }
                let wavURL = AudioDiskCache.shared.resolveURL(for: rec)
                let m4aRel = AudioDiskCache.shared.relativePath(messageId: rec.messageId, chunkIndex: rec.chunkIndex, ext: "m4a")
                let m4aURL = AudioDiskCache.shared.fileURL(messageId: rec.messageId, chunkIndex: rec.chunkIndex, ext: "m4a")

                if wavURL.pathExtension.lowercased() == "wav",
                   let dur = AudioDiskCache.shared.transcodeWavFileToM4A(wavURL: wavURL, targetM4AURL: m4aURL, removeSource: true) {
                    await SQLiteDB.shared.updateAudioChunkFilePath(
                        messageId: rec.messageId,
                        chunkIndex: rec.chunkIndex,
                        filePath: m4aRel,
                        duration: dur
                    )
                } else if FileManager.default.fileExists(atPath: m4aURL.path) {
                    let dur = AudioDiskCache.measureDuration(url: m4aURL)
                    await SQLiteDB.shared.updateAudioChunkFilePath(
                        messageId: rec.messageId,
                        chunkIndex: rec.chunkIndex,
                        filePath: m4aRel,
                        duration: dur > 0 ? dur : rec.duration
                    )
                }
            }

            let evictedIds = AudioDiskCache.shared.enforceCacheLimit(excludingMessageId: activePlaybackId)
            for id in evictedIds {
                await SQLiteDB.shared.deleteAudioChunks(messageId: id)
            }
        }
    }

    func updateSettings(_ mutate: (inout AppSettings) -> Void) {
        mutate(&settings)
        // Enforce softWarningUSD <= hardStopUSD invariant
        if settings.softWarningUSD > settings.hardStopUSD {
            settings.softWarningUSD = settings.hardStopUSD
        }
        player.setPlaybackRate(settings.playbackRate)
        let snapshot = settings
        Task {
            await SQLiteDB.shared.saveSettings(snapshot)
        }
    }

    func saveAPIKey(_ rawKey: String) -> Bool {
        let ok = KeychainStore.saveAPIKey(rawKey)
        hasAPIKey = KeychainStore.hasAPIKey()
        return ok
    }

    func saveOpenRouterAPIKey(_ rawKey: String) -> Bool {
        let hadKeyBefore = hasOpenRouterAPIKey
        let ok = KeychainStore.saveOpenRouterAPIKey(rawKey)
        hasOpenRouterAPIKey = KeychainStore.hasOpenRouterAPIKey()
        if ok && hasOpenRouterAPIKey && !hadKeyBefore {
            updateSettings { s in
                s.ttsProvider = .openRouter
                if s.openRouterTTSModelId.isEmpty {
                    s.openRouterTTSModelId = "bytedance-seed/seed-tts-3-0"
                }
                if s.openRouterVoiceName.isEmpty {
                    s.openRouterVoiceName = "multi_female_wenrouzhishijieshuonv_v3_uranus_bigtts"
                }
            }
        } else if ok && !hasOpenRouterAPIKey && settings.ttsProvider == .openRouter && hasAPIKey {
            updateSettings { $0.ttsProvider = .gemini }
        }
        return ok
    }

    // MARK: - Conversation Management (Safe Stream Cancellation)

    private func abortInFlightStreamForSwitch() async {
        let streamingId = activeStreamingMessageId
        activeStreamingMessageId = nil
        activeChatTask?.cancel()
        activeChatTask = nil
        activeVoicePolishTask?.cancel()
        activeVoicePolishTask = nil
        voicePolishingPreview = ""
        idleReflectionTask?.cancel()
        idleReflectionTask = nil
        historyCompressionTask?.cancel()
        historyCompressionTask = nil
        activityPhase = .idle
        if let streamingId {
            player.stopThinkingKeepalive(forMessageId: streamingId)
        }

        if let lastIdx = messages.indices.last, messages[lastIdx].isStreaming {
            messages[lastIdx].isStreaming = false
            if messages[lastIdx].content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                messages.remove(at: lastIdx)
            } else {
                await SQLiteDB.shared.upsertMessage(messages[lastIdx])
            }
        }
    }

    func startNewConversation() async {
        await abortInFlightStreamForSwitch()
        triggerReflectionIfEligible(for: currentConversation, messages: messages)
        let defaultPinned = memory.notebooks.filter(\.isDefaultPinned).map(\.id)
        let conv = Conversation(
            id: UUID().uuidString,
            title: "新对话",
            createdAt: Date(),
            updatedAt: Date(),
            pinnedNotebookIds: defaultPinned,
            isReflected: false
        )
        currentConversation = conv
        messages = []
    }

    func selectConversation(_ conversation: Conversation) async {
        if currentConversation?.id != conversation.id {
            await abortInFlightStreamForSwitch()
            triggerReflectionIfEligible(for: currentConversation, messages: messages)
        }
        currentConversation = conversation
        messages = await SQLiteDB.shared.loadMessages(conversationId: conversation.id)
    }

    func deleteConversation(_ conversation: Conversation) async {
        let msgsToDelete = await SQLiteDB.shared.loadMessages(conversationId: conversation.id)
        if let activeMsgId = player.activeMessageId, msgsToDelete.contains(where: { $0.id == activeMsgId }) {
            player.stop()
        }
        if currentConversation?.id == conversation.id {
            await abortInFlightStreamForSwitch()
        }
        await SQLiteDB.shared.deleteConversation(id: conversation.id)
        conversations.removeAll { $0.id == conversation.id }
        if currentConversation?.id == conversation.id {
            await startNewConversation()
        }
    }

    func togglePinnedNotebookInCurrentConversation(_ notebookId: String) async {
        guard var conv = currentConversation else { return }
        if let idx = conv.pinnedNotebookIds.firstIndex(of: notebookId) {
            conv.pinnedNotebookIds.remove(at: idx)
        } else {
            conv.pinnedNotebookIds.append(notebookId)
        }
        currentConversation = conv
        if conversations.contains(where: { $0.id == conv.id }) {
            await SQLiteDB.shared.upsertConversation(conv)
            conversations = await SQLiteDB.shared.listConversations()
        }
    }

    // MARK: - Folders & Pinning Management

    @discardableResult
    func createFolder(name: String) async -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let folder = ConversationFolder(id: UUID().uuidString, name: trimmed, createdAt: Date())
        await SQLiteDB.shared.upsertFolder(folder)
        folders = await SQLiteDB.shared.listFolders()
        return folder.id
    }

    func deleteFolder(_ folder: ConversationFolder) async {
        await SQLiteDB.shared.deleteFolder(id: folder.id)
        folders = await SQLiteDB.shared.listFolders()
        conversations = await SQLiteDB.shared.listConversations()
        if currentConversation?.folderId == folder.id {
            currentConversation?.folderId = nil
        }
    }

    func togglePinConversation(_ conversation: Conversation) async {
        var updated = conversation
        updated.isPinned.toggle()
        await SQLiteDB.shared.upsertConversation(updated)
        if currentConversation?.id == updated.id {
            currentConversation = updated
        }
        conversations = await SQLiteDB.shared.listConversations()
    }

    func moveConversation(_ conversation: Conversation, toFolderId folderId: String?) async {
        var updated = conversation
        updated.folderId = folderId
        await SQLiteDB.shared.upsertConversation(updated)
        if currentConversation?.id == updated.id {
            currentConversation = updated
        }
        conversations = await SQLiteDB.shared.listConversations()
    }

    func renameConversation(_ conversation: Conversation, title: String) async {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var updated = conversation
        updated.title = trimmed
        await SQLiteDB.shared.upsertConversation(updated)
        if currentConversation?.id == updated.id {
            currentConversation = updated
        }
        conversations = await SQLiteDB.shared.listConversations()
    }

    // MARK: - Tap-to-Speak Streaming Voice Input Flow

    func toggleTapToSpeak(interruptContextParagraph: String? = nil) async {
        if recorder.isRecording {
            finishTapToSpeak(interruptContextParagraph: interruptContextParagraph)
        } else {
            await beginTapToSpeak()
        }
    }

    func beginTapToSpeak() async {
        errorBanner = nil

        guard hasAPIKey else {
            errorBanner = GeminiError.missingAPIKey.localizedDescription
            return
        }
        guard quotaTracker.canSendNewRequest(settings: settings) else {
            if case .hardStopped(let spent, let limit) = quotaTracker.state(for: settings) {
                errorBanner = GeminiError.quotaExceeded(spent: spent, limit: limit).localizedDescription
            }
            return
        }

        if player.isEffectivelyPlaying {
            player.pause()
        }

        let started = await recorder.startListening()
        if !started && recorder.permissionDenied {
            errorBanner = "请在系统「设置 → 隐私 → 麦克风」中允许 Gtalkie 访问麦克风。"
        }
    }

    func cancelTapToSpeak() {
        recorder.cancelListening()
    }

    func cancelVoicePolishing() {
        activeVoicePolishTask?.cancel()
        activeVoicePolishTask = nil
        voicePolishingPreview = ""
        if activityPhase == .transcribing {
            activityPhase = .idle
        }
    }

    func finishTapToSpeak(interruptContextParagraph: String? = nil) {
        let preview = recorder.liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let recorded = recorder.stopListening() else { return }
        voicePolishingPreview = preview
        activeVoicePolishTask?.cancel()
        activeVoicePolishTask = Task { [weak self] in
            await self?.processRecordedAudio(
                recorded.wavData,
                mimeType: recorded.mimeType,
                interruptContextParagraph: interruptContextParagraph
            )
        }
    }

    private func processRecordedAudio(_ audioData: Data, mimeType: String, interruptContextParagraph: String?) async {
        guard hasAPIKey else {
            voicePolishingPreview = ""
            errorBanner = GeminiError.missingAPIKey.localizedDescription
            return
        }
        guard quotaTracker.canSendNewRequest(settings: settings) else {
            voicePolishingPreview = ""
            if case .hardStopped(let spent, let limit) = quotaTracker.state(for: settings) {
                errorBanner = GeminiError.quotaExceeded(spent: spent, limit: limit).localizedDescription
            }
            return
        }

        activityPhase = .transcribing
        let voiceContext = buildVoiceTranscriptionContext()
        do {
            let (result, usages) = try await GeminiClient.shared.transcribeAndPolish(
                audioData: audioData,
                mimeType: mimeType,
                pipelineMode: settings.voicePipelineMode,
                transcribeModelId: settings.transcribeModelId,
                polishModelId: settings.voicePolishModelId,
                enablePolish: settings.enableVoicePolish,
                context: voiceContext
            )
            for (usedModelId, usage) in usages {
                await quotaTracker.record(
                    category: .transcription,
                    modelId: usedModelId,
                    promptTokens: usage.prompt,
                    cachedTokens: usage.cached,
                    outputTokens: usage.candidates,
                    thoughtTokens: usage.thoughts,
                    audioOutputTokens: 0,
                    groundingCalls: 0
                )
            }
            if Task.isCancelled {
                voicePolishingPreview = ""
                activityPhase = .idle
                activeVoicePolishTask = nil
                return
            }
            voicePolishingPreview = ""
            activityPhase = .idle
            activeVoicePolishTask = nil

            let finalPolished: String
            if let ctx = interruptContextParagraph, !ctx.isEmpty {
                finalPolished = "\(result.polishedQuestion)\n（背景：我刚听到你讲到「\(String(ctx.prefix(80)))…」时想顺着追问）"
            } else {
                finalPolished = result.polishedQuestion
            }

            let trimmed = finalPolished.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }

            if settings.confirmBeforeSendVoice && interruptContextParagraph == nil {
                withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
                    pendingVoiceDraft = VoicePolishResult(
                        rawTranscript: result.rawTranscript,
                        polishedQuestion: trimmed
                    )
                }
            } else {
                await sendPrompt(trimmed)
            }
        } catch {
            voicePolishingPreview = ""
            activityPhase = .idle
            activeVoicePolishTask = nil
            if !Task.isCancelled {
                errorBanner = "语音转写失败：\(error.localizedDescription)"
            }
        }
    }

    private func buildVoiceTranscriptionContext() -> VoiceTranscriptionContext {
        let recentTurns = messages.suffix(4).map { msg in
            let speaker = msg.role == .user ? "我" : "Gtalkie"
            return "\(speaker)：\(String(msg.content.prefix(160)))"
        }.joined(separator: "\n")

        var profileParts: [String] = []
        let topics = memory.coreProfile.activeFocusWithDecay().prefix(5).map(\.topic)
        if !topics.isEmpty {
            profileParts.append("近期聚焦：" + topics.joined(separator: "、"))
        }
        let pinnedIds = Set(currentConversation?.pinnedNotebookIds ?? [])
        let pinnedTitles = memory.notebooks.filter { pinnedIds.contains($0.id) }.map(\.title)
        if !pinnedTitles.isEmpty {
            profileParts.append("已挂载资料：" + pinnedTitles.joined(separator: "、"))
        }
        if !memory.coreProfile.identity.isEmpty {
            profileParts.append(String(memory.coreProfile.identity.prefix(120)))
        }

        return VoiceTranscriptionContext(
            recentTurnsSummary: recentTurns,
            profileAndFocusHint: profileParts.joined(separator: "；"),
            customGlossary: settings.customGlossaryTerms
        )
    }

    // MARK: - Core Deep-Thinking Chat + Streaming Chunked TTS

    func cancelCurrentGeneration() {
        let streamingId = activeStreamingMessageId
        Task {
            await abortInFlightStreamForSwitch()
            if let streamingId, player.activeMessageId == streamingId {
                player.stop()
            }
        }
    }

    func sendPrompt(_ rawText: String) async {
        let prompt = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return }
        errorBanner = nil
        pendingVoiceDraft = nil

        guard hasAPIKey else {
            errorBanner = GeminiError.missingAPIKey.localizedDescription
            return
        }
        guard quotaTracker.canSendNewRequest(settings: settings) else {
            if case .hardStopped(let spent, let limit) = quotaTracker.state(for: settings) {
                errorBanner = GeminiError.quotaExceeded(spent: spent, limit: limit).localizedDescription
            }
            return
        }

        // Cleanly cancel any in-flight generation before capturing history
        if activeChatTask != nil {
            await abortInFlightStreamForSwitch()
        }

        var conv = currentConversation ?? Conversation(
            id: UUID().uuidString,
            title: String(prompt.prefix(24)),
            createdAt: Date(),
            updatedAt: Date(),
            pinnedNotebookIds: memory.notebooks.filter(\.isDefaultPinned).map(\.id),
            isReflected: false
        )
        if conv.title == "新对话" || conv.title.isEmpty {
            conv.title = String(prompt.prefix(26))
        }
        conv.updatedAt = Date()
        conv.isReflected = false
        currentConversation = conv
        await SQLiteDB.shared.upsertConversation(conv)
        conversations = await SQLiteDB.shared.listConversations()

        let historyBeforeThisTurn = messages
        let userMessage = ChatMessage(
            id: UUID().uuidString,
            conversationId: conv.id,
            role: .user,
            content: prompt,
            thoughtSummary: "",
            searchQueries: [],
            groundingSources: [],
            retrievedSnippets: [],
            createdAt: Date(),
            modelId: "",
            totalAudioDuration: 0
        )
        messages.append(userMessage)
        await SQLiteDB.shared.upsertMessage(userMessage)

        await startAssistantTurn(conversation: conv, history: historyBeforeThisTurn, userPrompt: prompt)
    }

    func retryFromUserMessage(_ message: ChatMessage) async {
        guard message.role == .user else { return }
        guard let idx = messages.firstIndex(where: { $0.id == message.id }) else { return }
        guard hasAPIKey else {
            errorBanner = GeminiError.missingAPIKey.localizedDescription
            return
        }
        guard quotaTracker.canSendNewRequest(settings: settings) else {
            if case .hardStopped(let spent, let limit) = quotaTracker.state(for: settings) {
                errorBanner = GeminiError.quotaExceeded(spent: spent, limit: limit).localizedDescription
            }
            return
        }

        errorBanner = nil
        await abortInFlightStreamForSwitch()

        // Remove all messages after this user turn
        if idx + 1 < messages.count {
            let tail = Array(messages[(idx + 1)...])
            let tailIds = tail.map(\.id)
            if let activeId = player.activeMessageId, tailIds.contains(activeId) {
                player.stop()
            }
            messages.removeSubrange((idx + 1)...)
            await SQLiteDB.shared.deleteMessages(ids: tailIds)
        }

        guard var conv = currentConversation else { return }
        conv.updatedAt = Date()
        conv.isReflected = false
        // Invalidate cached rolling summary if user edited/retried an already-summarized earlier turn
        if idx < conv.summarizedMessageCount {
            conv.historySummary = ""
            conv.summarizedMessageCount = 0
        }
        currentConversation = conv
        await SQLiteDB.shared.upsertConversation(conv)
        conversations = await SQLiteDB.shared.listConversations()

        let history = Array(messages[..<idx])
        await startAssistantTurn(conversation: conv, history: history, userPrompt: message.content)
    }

    func retryAssistantMessage(_ message: ChatMessage) async {
        guard message.role == .assistant else { return }
        guard let idx = messages.firstIndex(where: { $0.id == message.id }) else { return }
        guard let userMsg = messages[..<idx].last(where: { $0.role == .user }) else { return }
        await retryFromUserMessage(userMsg)
    }

    func submitEditedUserMessage(messageId: String, newText: String) async {
        let trimmed = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard let idx = messages.firstIndex(where: { $0.id == messageId && $0.role == .user }) else { return }
        guard hasAPIKey else {
            errorBanner = GeminiError.missingAPIKey.localizedDescription
            return
        }
        guard quotaTracker.canSendNewRequest(settings: settings) else {
            if case .hardStopped(let spent, let limit) = quotaTracker.state(for: settings) {
                errorBanner = GeminiError.quotaExceeded(spent: spent, limit: limit).localizedDescription
            }
            return
        }

        errorBanner = nil
        await abortInFlightStreamForSwitch()

        messages[idx].content = trimmed
        await SQLiteDB.shared.upsertMessage(messages[idx])

        if idx == 0, var conv = currentConversation {
            conv.title = String(trimmed.prefix(26))
            currentConversation = conv
            await SQLiteDB.shared.upsertConversation(conv)
        }

        await retryFromUserMessage(messages[idx])
    }

    private func startAssistantTurn(
        conversation: Conversation,
        history: [ChatMessage],
        userPrompt: String
    ) async {
        let assistantId = UUID().uuidString
        let placeholder = ChatMessage(
            id: assistantId,
            conversationId: conversation.id,
            role: .assistant,
            content: "",
            thoughtSummary: "",
            searchQueries: [],
            groundingSources: [],
            retrievedSnippets: [],
            createdAt: Date(),
            modelId: settings.chatModelId,
            totalAudioDuration: 0,
            isStreaming: true
        )
        messages.append(placeholder)

        let currentSettings = settings
        let convSnapshot = conversation

        activeChatTask = Task { [weak self] in
            guard let self else { return }
            await self.runStreamingTurn(
                conversation: convSnapshot,
                assistantMessageId: assistantId,
                history: history,
                userPrompt: userPrompt,
                settings: currentSettings
            )
        }
    }

    private func runStreamingTurn(
        conversation: Conversation,
        assistantMessageId: String,
        history: [ChatMessage],
        userPrompt: String,
        settings: AppSettings
    ) async {
        activeStreamingMessageId = assistantMessageId
        player.beginStreamingSession(
            messageId: assistantMessageId,
            conversationId: conversation.id,
            title: conversation.title,
            settings: settings,
            quotaTracker: quotaTracker,
            respectActivePlayback: true
        )

        activityPhase = .retrievingMemory
        let pinnedSet = Set(conversation.pinnedNotebookIds)
        let pinnedNotebooks = memory.notebooks.filter { pinnedSet.contains($0.id) }
        let retrieved = await memory.retrieveRelevantContext(
            for: userPrompt,
            excludedNotebookIds: pinnedSet,
            settings: settings,
            quotaTracker: quotaTracker,
            topK: 3
        )

        if let idx = messages.firstIndex(where: { $0.id == assistantMessageId }) {
            messages[idx].retrievedSnippets = retrieved
        }

        // Keep static prefix separate from dynamic per-turn retrieved context for real Context Cache hits!
        let staticSystemPrompt = SystemPromptBuilder.buildStaticPrefix(
            profile: memory.coreProfile,
            pinnedNotebooks: pinnedNotebooks
        )
        let retrievedContextBlock = SystemPromptBuilder.buildRetrievedContextBlock(retrievedSnippets: retrieved)

        // Cost optimization #1: compress older turns (keeping last 2 Q&A turns = 4 messages verbatim)
        let (historySummaryForTurn, effectiveHistory) = await prepareCompressedHistory(
            conversation: conversation,
            fullHistory: history,
            settings: settings
        )

        // Cost optimization #2: smart follow-up thinking level (full power on Turn 1 & deep asks; step down 1 notch on short follow-ups)
        let effectiveThinking = resolveEffectiveThinkingLevel(
            userPrompt: userPrompt,
            historyCount: history.count,
            settings: settings
        )

        activityPhase = .thinking
        let mergeForGemini = !(settings.ttsProvider == .openRouter && hasOpenRouterAPIKey)
        var chunker = StreamingAudioChunker(mergeShortParagraphs: mergeForGemini)
        var finalUsage: GeminiUsageMetadata?
        var groundingQueries = Set<String>()
        var hadAnyGroundingSource = false

        do {
            let stream = await GeminiClient.shared.streamChat(
                modelId: settings.chatModelId,
                staticSystemPrompt: staticSystemPrompt,
                retrievedContextBlock: retrievedContextBlock,
                historySummary: historySummaryForTurn,
                history: effectiveHistory,
                userPrompt: userPrompt,
                thinkingLevel: effectiveThinking,
                enableSearchGrounding: settings.enableSearchGrounding
            )

            for try await event in stream {
                if Task.isCancelled { break }
                guard let idx = messages.firstIndex(where: { $0.id == assistantMessageId }) else { continue }

                switch event {
                case .thoughtDelta(let delta):
                    messages[idx].thoughtSummary.append(delta)
                    if activityPhase == .retrievingMemory {
                        activityPhase = .thinking
                    }

                case .grounding(let queries, let sources):
                    for q in queries where !q.isEmpty {
                        if groundingQueries.insert(q).inserted {
                            messages[idx].searchQueries.append(q)
                        }
                    }
                    let existingS = Set(messages[idx].groundingSources.map(\.uri))
                    for s in sources where !existingS.contains(s.uri) {
                        messages[idx].groundingSources.append(s)
                        hadAnyGroundingSource = true
                    }
                    if messages[idx].content.isEmpty {
                        activityPhase = .searching(messages[idx].groundingSources.count)
                    }

                case .textDelta(let delta):
                    activityPhase = .streamingAnswer
                    messages[idx].content.append(delta)
                    player.updateStreamingContent(messages[idx].content, forMessageId: assistantMessageId)
                    let readyChunks = chunker.append(delta: delta)
                    for ch in readyChunks {
                        player.enqueueStreamingChunk(ch, forMessageId: assistantMessageId)
                    }

                case .usage(let usage):
                    finalUsage = usage
                }
            }

            if Task.isCancelled { return }

            for tail in chunker.finish() {
                player.enqueueStreamingChunk(tail, forMessageId: assistantMessageId)
            }
            player.markTextStreamFinished(forMessageId: assistantMessageId)

            if let idx = messages.firstIndex(where: { $0.id == assistantMessageId }) {
                messages[idx].isStreaming = false
                if player.activeMessageId == assistantMessageId {
                    messages[idx].totalAudioDuration = max(messages[idx].totalAudioDuration, player.totalDuration)
                }
                await SQLiteDB.shared.upsertMessage(messages[idx])
            }

            if let usage = finalUsage {
                let groundingCalls = groundingQueries.isEmpty ? (hadAnyGroundingSource ? 1 : 0) : groundingQueries.count
                await quotaTracker.record(
                    category: .chat,
                    modelId: settings.chatModelId,
                    promptTokens: usage.prompt,
                    cachedTokens: usage.cached,
                    outputTokens: usage.candidates,
                    thoughtTokens: usage.thoughts,
                    audioOutputTokens: 0,
                    groundingCalls: groundingCalls
                )
            }

            activeStreamingMessageId = nil
            activeChatTask = nil
            activityPhase = .idle
            scheduleIdleReflection()
            scheduleBackgroundHistoryCompression()
        } catch {
            player.stopThinkingKeepalive(forMessageId: assistantMessageId)
            player.markTextStreamFinished(forMessageId: assistantMessageId)
            activeStreamingMessageId = nil
            activeChatTask = nil
            activityPhase = .idle
            if let idx = messages.firstIndex(where: { $0.id == assistantMessageId }) {
                messages[idx].isStreaming = false
                if messages[idx].content.isEmpty {
                    messages.remove(at: idx)
                } else {
                    await SQLiteDB.shared.upsertMessage(messages[idx])
                }
            }
            if !Task.isCancelled {
                errorBanner = error.localizedDescription
            }
        }
    }

    // MARK: - Cost Optimizations (Rolling History Compression & Smart Follow-Up Thinking)

    private func resolveEffectiveThinkingLevel(
        userPrompt: String,
        historyCount: Int,
        settings: AppSettings
    ) -> ThinkingLevelOption {
        guard settings.smartFollowupThinking else { return settings.thinkingLevel }
        // Turn 1 always gets full configured thinking power
        guard historyCount >= 2 else { return settings.thinkingLevel }
        // Keep full power if the user writes a substantial prompt or explicitly asks for deep analysis
        let deepKeywords = ["深入", "深度", "系统梳理", "全面分析", "底层原理", "详细对比", "展开讲透", "从头讲"]
        if userPrompt.count > 140 || deepKeywords.contains(where: { userPrompt.contains($0) }) {
            return settings.thinkingLevel
        }
        return settings.thinkingLevel.steppedDown
    }

    private func prepareCompressedHistory(
        conversation: Conversation,
        fullHistory: [ChatMessage],
        settings: AppSettings
    ) async -> (summary: String?, recentHistory: [ChatMessage]) {
        guard settings.compressOlderHistory, fullHistory.count > verbatimRecentMessageCount else {
            return (nil, fullHistory)
        }

        let targetFoldCount = fullHistory.count - verbatimRecentMessageCount
        let existingCount = min(conversation.summarizedMessageCount, fullHistory.count)

        // Fast path: background task already summarized everything older than the latest 4 messages -> 0ms latency!
        if existingCount >= targetFoldCount && !conversation.historySummary.isEmpty {
            return (conversation.historySummary, Array(fullHistory[existingCount...]))
        }

        // Incremental catch-up for pre-existing long threads or rapid follow-ups
        let toFold = Array(fullHistory[existingCount..<targetFoldCount])
        guard !toFold.isEmpty else {
            return (conversation.historySummary.isEmpty ? nil : conversation.historySummary, Array(fullHistory[targetFoldCount...]))
        }

        do {
            let (newSummary, usage) = try await GeminiClient.shared.compressConversationHistory(
                existingSummary: conversation.historySummary,
                newlyAgedMessages: toFold,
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
            if !newSummary.isEmpty {
                await applyUpdatedSummary(conversationId: conversation.id, summary: newSummary, count: targetFoldCount)
                return (newSummary, Array(fullHistory[targetFoldCount...]))
            }
        } catch {
            // Non-fatal: fall back gracefully to existing partial summary or full history
        }

        if existingCount > 0 && !conversation.historySummary.isEmpty {
            return (conversation.historySummary, Array(fullHistory[existingCount...]))
        }
        return (nil, fullHistory)
    }

    private func scheduleBackgroundHistoryCompression() {
        guard settings.compressOlderHistory,
              let conv = currentConversation,
              messages.count > verbatimRecentMessageCount else { return }

        let targetFoldCount = messages.count - verbatimRecentMessageCount
        let existingCount = min(conv.summarizedMessageCount, messages.count)
        guard targetFoldCount > existingCount else { return }

        let convId = conv.id
        let existingSummary = conv.historySummary
        let sliceToFold = Array(messages[existingCount..<targetFoldCount])
        let flashModel = settings.flashModelId

        historyCompressionTask?.cancel()
        historyCompressionTask = Task { [weak self] in
            guard let self else { return }
            do {
                let (newSummary, usage) = try await GeminiClient.shared.compressConversationHistory(
                    existingSummary: existingSummary,
                    newlyAgedMessages: sliceToFold,
                    modelId: flashModel
                )
                guard !Task.isCancelled, !newSummary.isEmpty else { return }
                if let usage {
                    await self.quotaTracker.record(
                        category: .reflection,
                        modelId: flashModel,
                        promptTokens: usage.prompt,
                        cachedTokens: usage.cached,
                        outputTokens: usage.candidates,
                        thoughtTokens: usage.thoughts,
                        audioOutputTokens: 0,
                        groundingCalls: 0
                    )
                }
                await self.applyUpdatedSummary(conversationId: convId, summary: newSummary, count: targetFoldCount)
            } catch {
                // Silent best-effort pre-compression
            }
        }
    }

    private func applyUpdatedSummary(conversationId: String, summary: String, count: Int) async {
        await SQLiteDB.shared.updateConversationSummary(id: conversationId, summary: summary, summarizedCount: count)
        if currentConversation?.id == conversationId {
            currentConversation?.historySummary = summary
            currentConversation?.summarizedMessageCount = count
        }
        if let idx = conversations.firstIndex(where: { $0.id == conversationId }) {
            conversations[idx].historySummary = summary
            conversations[idx].summarizedMessageCount = count
        }
    }

    // MARK: - Scene Lifecycle Energy Hygiene & Captive-Portal Network Recovery

    private func startForegroundNetworkMonitor() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        let queue = DispatchQueue(label: "com.gtalkie.network.monitor", qos: .utility)
        monitor.pathUpdateHandler = { [weak self] path in
            let ifaceNames = path.availableInterfaces.map(\.name).sorted().joined(separator: ",")
            let sig = "\(path.status)_\(ifaceNames)_\(path.isConstrained)_\(path.isExpensive)"
            let satisfied = (path.status == .satisfied)
            Task { @MainActor [weak self] in
                guard let self else { return }
                let prev = self.lastNetworkPathSignature
                self.lastNetworkPathSignature = sig
                if !prev.isEmpty && prev != sig && satisfied {
                    // Network interface or reachability recovered (e.g. airplane Wi-Fi / subway exit):
                    // drop any stale HTTP/2/QUIC sockets and poisoned DNS caches immediately.
                    await GeminiClient.shared.resetConnectionPool(force: true)
                    await OpenRouterClient.shared.resetConnectionPool(force: true)
                }
            }
        }
        monitor.start(queue: queue)
        pathMonitor = monitor
    }

    private func stopForegroundNetworkMonitor() {
        pathMonitor?.cancel()
        pathMonitor = nil
    }

    func handleScenePhaseChange(_ phase: ScenePhase) {
        switch phase {
        case .background:
            // Never keep mic/speech recognition, network monitor, or idle timers alive in background
            stopForegroundNetworkMonitor()
            if recorder.isRecording {
                cancelTapToSpeak()
            }
            idleReflectionTask?.cancel()
            idleReflectionTask = nil
            historyCompressionTask?.cancel()
            historyCompressionTask = nil
            player.handleAppDidEnterBackground()
        case .active:
            startForegroundNetworkMonitor()
            Task {
                await GeminiClient.shared.resetConnectionPoolIfNeeded()
                await OpenRouterClient.shared.resetConnectionPoolIfNeeded()
            }
            player.handleAppWillEnterForeground()
        case .inactive:
            break
        @unknown default:
            break
        }
    }

    // MARK: - Background Silent Reflection Trigger

    private func scheduleIdleReflection() {
        idleReflectionTask?.cancel()
        idleReflectionTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(45))
            guard !Task.isCancelled, let self else { return }
            self.triggerReflectionIfEligible(for: self.currentConversation, messages: self.messages)
        }
    }

    func triggerManualReflectionNow() {
        guard let conv = currentConversation else {
            memory.statusBanner = "暂无可提炼的对话。"
            return
        }
        let snapshotSettings = settings
        let snapshotMsgs = messages
        Task { [weak self] in
            guard let self else { return }
            let ok = await self.memory.reflectOnConversation(
                conversation: conv,
                messages: snapshotMsgs,
                settings: snapshotSettings,
                quotaTracker: self.quotaTracker,
                isManual: true
            )
            if ok {
                if self.currentConversation?.id == conv.id {
                    self.currentConversation?.isReflected = true
                }
                self.conversations = await SQLiteDB.shared.listConversations()
            }
        }
    }

    private func triggerReflectionIfEligible(for conversation: Conversation?, messages: [ChatMessage]) {
        guard let conv = conversation, !conv.isReflected, messages.count >= 2 else { return }
        let snapshotSettings = settings
        let snapshotMsgs = messages
        Task { [weak self] in
            guard let self else { return }
            let ok = await self.memory.reflectOnConversation(
                conversation: conv,
                messages: snapshotMsgs,
                settings: snapshotSettings,
                quotaTracker: self.quotaTracker,
                isManual: false
            )
            if ok {
                if self.currentConversation?.id == conv.id {
                    self.currentConversation?.isReflected = true
                }
                self.conversations = await SQLiteDB.shared.listConversations()
            }
        }
    }
}
