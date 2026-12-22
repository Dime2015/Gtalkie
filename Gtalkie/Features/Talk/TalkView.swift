import SwiftUI

struct TalkView: View {
    @Bindable var store: AppStore
    var onOpenSidebar: () -> Void
    var onOpenSettings: () -> Void

    @State private var showNotebookMountSheet = false
    @State private var showMemoryBootstrapSheet = false
    @State private var showModelPickerSheet = false
    @State private var showErrorDetailSheet = false
    @State private var draftText = ""
    @State private var expandedThoughtIds: Set<String> = []
    @State private var editablePolishedText = ""
    @State private var showRawTranscript = false
    @State private var copiedMessageId: String?
    @State private var editingUserMessageId: String?
    @State private var isComposerFocused = false
    @State private var isKeyboardVisible = false
    @State private var shouldAutoScrollToBottom = true
    @State private var hasScrolledAwayFromBottom = false

    private var hasMessages: Bool { !store.messages.isEmpty }

    private var timeGreeting: String {
        let hour = Calendar.current.component(.hour, from: Date())
        switch hour {
        case 5..<11: return "早上好，聊点什么？"
        case 11..<14: return "中午好，一切都好吗？"
        case 14..<18: return "下午好，聊点什么？"
        default: return "晚上好，一切都好吗？"
        }
    }

    var body: some View {
        ZStack {
            GtalkieTheme.canvas.ignoresSafeArea()

            if hasMessages {
                conversationScrollBody
            } else {
                emptyClaudeCanvas
            }
        }
        // Floating top chrome (Calibrated to IMG_3700 / IMG_3705 / IMG_3706)
        .overlay(alignment: .top) {
            floatingTopChrome
        }
        // Bottom composer pinned above native Liquid Glass TabView bar (or directly above home indicator when tab bar is hidden in active chat)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            bottomComposerDock
        }
        .toolbar(hasMessages ? .hidden : .visible, for: .tabBar)
        .animation(.easeInOut(duration: 0.22), value: hasMessages)
        .sheet(isPresented: $showNotebookMountSheet) {
            NotebookMountSheet(store: store, isPresented: $showNotebookMountSheet)
        }
        .sheet(isPresented: $showMemoryBootstrapSheet) {
            MemoryBootstrapSheet(store: store)
        }
        .sheet(isPresented: $showModelPickerSheet) {
            ModelPickerSheet(store: store)
                .presentationDetents([.height(352)])
                .presentationDragIndicator(.visible)
                .presentationCornerRadius(28)
                .presentationBackground(GtalkieTheme.canvas)
        }
        .sheet(isPresented: $showErrorDetailSheet) {
            if let fullErr = store.errorBanner ?? store.player.lastError {
                ErrorDetailSheet(
                    errorText: fullErr,
                    canRetryTTS: store.player.hasFailedChunks,
                    onRetryTTS: {
                        store.player.retryFailedSynthesis()
                        showErrorDetailSheet = false
                    },
                    onDismissError: {
                        store.errorBanner = nil
                        store.player.lastError = nil
                        showErrorDetailSheet = false
                    }
                )
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .presentationCornerRadius(28)
                .presentationBackground(GtalkieTheme.canvas)
            }
        }
        .onChange(of: store.pendingVoiceDraft) { _, newValue in
            if let newValue {
                editablePolishedText = newValue.polishedQuestion
                showRawTranscript = false
            }
        }
        .onChange(of: store.currentConversation?.id) { _, _ in
            shouldAutoScrollToBottom = true
            hasScrolledAwayFromBottom = false
            if editingUserMessageId != nil {
                editingUserMessageId = nil
                draftText = ""
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            isKeyboardVisible = true
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            isKeyboardVisible = false
        }
    }

    // MARK: - Top Floating Native Glass Chrome

    private var floatingTopChrome: some View {
        HStack {
            Button(action: onOpenSidebar) {
                Image(systemName: "line.3.horizontal.decrease")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(GtalkieTheme.ink)
                    .frame(width: 42, height: 42)
                    .background(.regularMaterial, in: Circle())
                    .overlay(Circle().strokeBorder(GtalkieTheme.hairline, lineWidth: 0.6))
            }
            .accessibilityLabel("侧边栏")

            Spacer()

            if hasMessages {
                HStack(spacing: 14) {
                    Button {
                        Task { await store.startNewConversation() }
                    } label: {
                        Image(systemName: "square.and.pencil")
                            .font(.system(size: 16, weight: .regular))
                            .foregroundStyle(GtalkieTheme.ink)
                    }

                    Menu {
                        if let conv = store.currentConversation {
                            Button {
                                Task { await store.togglePinConversation(conv) }
                            } label: {
                                Label(conv.isPinned ? "取消置顶" : "置顶对话", systemImage: conv.isPinned ? "pin.slash" : "pin")
                            }
                        }
                        Button {
                            showNotebookMountSheet = true
                        } label: {
                            Label("挂载资料", systemImage: "paperclip")
                        }
                        Button {
                            store.updateSettings { $0.thinkingLevel = $0.thinkingLevel.nextCycled }
                        } label: {
                            Label(
                                "思考：\(store.settings.thinkingLevel.nextCycled.shortLabel)",
                                systemImage: "sparkles"
                            )
                        }
                        Button {
                            store.triggerManualReflectionNow()
                        } label: {
                            Label("提炼记忆", systemImage: "brain")
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(GtalkieTheme.ink)
                    }
                }
                .padding(.horizontal, 14)
                .frame(height: 42)
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(GtalkieTheme.hairline, lineWidth: 0.6))
            } else {
                Button(action: onOpenSettings) {
                    Image(systemName: "person")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(GtalkieTheme.ink)
                        .frame(width: 42, height: 42)
                        .background(.regularMaterial, in: Circle())
                        .overlay(Circle().strokeBorder(GtalkieTheme.hairline, lineWidth: 0.6))
                }
                .accessibilityLabel("设置")
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 8)
    }

    // MARK: - Clean Empty Dialogue Canvas (IMG_3700)

    private var isWelcomeWaveformPaused: Bool {
        store.selectedTab != 0
            || store.isSidebarOpen
            || store.showSettingsSheet
            || store.showPodcastPlayerSheet
            || showModelPickerSheet
            || showMemoryBootstrapSheet
            || showNotebookMountSheet
    }

    private var emptyClaudeCanvas: some View {
        VStack(spacing: 14) {
            Spacer()

            GtalkieHarmonicWaveform(
                voiceLevel: store.recorder.isRecording ? CGFloat(store.recorder.normalizedLevel) : 0,
                isPaused: isWelcomeWaveformPaused
            )
            .frame(maxWidth: 320)
            .frame(height: 88)

            Text(timeGreeting)
                .font(GtalkieTheme.greetingSerifFont(size: 27))
                .foregroundStyle(GtalkieTheme.ink)
                .multilineTextAlignment(.center)

            if !store.hasAPIKey {
                Button(action: onOpenSettings) {
                    Text("配置 API 密钥")
                        .font(GtalkieTheme.uiFont(size: 14, weight: .medium))
                        .foregroundStyle(GtalkieTheme.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 9)
                        .background(GtalkieTheme.surfaceSunk, in: Capsule())
                }
                .buttonStyle(.plain)
            } else if !store.settings.hasCompletedMemoryOnboarding {
                Button {
                    showMemoryBootstrapSheet = true
                } label: {
                    Text("生成初始记忆")
                        .font(GtalkieTheme.uiFont(size: 13.5, weight: .medium))
                        .foregroundStyle(GtalkieTheme.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background(GtalkieTheme.surfaceSunk, in: Capsule())
                }
                .buttonStyle(.plain)
            }

            Spacer()
            Spacer()
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .onTapGesture {
            if isComposerFocused || isKeyboardVisible {
                dismissKeyboard()
            }
        }
    }

    // MARK: - Active Conversation Stream (IMG_3705 / IMG_3706)

    private var conversationScrollBody: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 24) {
                    Color.clear.frame(height: 54)

                    ForEach(store.messages) { msg in
                        messageRow(msg)
                            .id(msg.id)
                    }

                    if store.isGeneratingResponse {
                        HStack(spacing: 8) {
                            GtalkieThreeBodyDots(
                                dotSize: 4.5,
                                isPaused: store.selectedTab != 0 || store.isSidebarOpen
                            )
                            if store.activityPhase != .streamingAnswer, let phaseLabel = store.activityPhase.label {
                                Text(phaseLabel)
                                    .font(GtalkieTheme.uiFont(size: 13.5))
                                    .foregroundStyle(GtalkieTheme.tertiary)
                                    .lineLimit(1)
                            }
                            Spacer()
                        }
                        .padding(.vertical, 4)
                        .transition(.opacity)
                        .id("activity_indicator")
                    }

                    Color.clear.frame(height: 24).id("bottom_anchor")
                }
                .padding(.horizontal, 20)
            }
            .scrollDismissesKeyboard(.interactively)
            .contentShape(Rectangle())
            .onTapGesture {
                if isComposerFocused || isKeyboardVisible {
                    dismissKeyboard()
                }
            }
            .onScrollPhaseChange { _, newPhase in
                // Yield auto-scroll immediately the instant the user starts dragging/moving the screen
                if newPhase == .interacting {
                    shouldAutoScrollToBottom = false
                }
            }
            .onScrollGeometryChange(for: Bool.self) { geo in
                let maxOffset = max(0, geo.contentSize.height - geo.containerSize.height)
                let currentOffset = geo.contentOffset.y + geo.contentInsets.top
                return (maxOffset - currentOffset) < 20
            } action: { _, isAtBottom in
                if !isAtBottom {
                    hasScrolledAwayFromBottom = true
                } else if hasScrolledAwayFromBottom && !shouldAutoScrollToBottom {
                    hasScrolledAwayFromBottom = false
                    shouldAutoScrollToBottom = true
                }
            }
            .onChange(of: store.messages.count) { oldCount, newCount in
                if newCount > oldCount {
                    // New message sent or new turn started -> re-enable auto-scroll
                    shouldAutoScrollToBottom = true
                    hasScrolledAwayFromBottom = false
                    withAnimation(.easeOut(duration: 0.25)) {
                        proxy.scrollTo("bottom_anchor", anchor: .bottom)
                    }
                }
            }
            .onChange(of: store.messages.last?.content.count ?? 0) { oldLen, newLen in
                guard shouldAutoScrollToBottom else { return }
                if newLen - oldLen > 40 || (oldLen == 0 && newLen > 0) {
                    proxy.scrollTo("bottom_anchor", anchor: .bottom)
                }
            }
            .onChange(of: store.activityPhase) { _, phase in
                guard shouldAutoScrollToBottom, phase != .idle else { return }
                withAnimation(.easeOut(duration: 0.2)) {
                    proxy.scrollTo("bottom_anchor", anchor: .bottom)
                }
            }
            .task(id: store.scrollToMessageId) {
                guard let targetId = store.scrollToMessageId else { return }
                try? await Task.sleep(for: .milliseconds(90))
                if store.messages.contains(where: { $0.id == targetId }) {
                    withAnimation(.easeOut(duration: 0.28)) {
                        proxy.scrollTo(targetId, anchor: .top)
                    }
                }
                store.scrollToMessageId = nil
            }
        }
    }

    @ViewBuilder
    private func messageRow(_ msg: ChatMessage) -> some View {
        if msg.role == .user {
            VStack(alignment: .trailing, spacing: 6) {
                HStack {
                    Spacer(minLength: 48)
                    Text(msg.content)
                        .font(GtalkieTheme.uiFont(size: 16))
                        .foregroundStyle(GtalkieTheme.ink)
                        .lineSpacing(5)
                        .multilineTextAlignment(.leading)
                        .textSelection(.enabled)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .background(
                            RoundedRectangle(cornerRadius: 20, style: .continuous)
                                .fill(GtalkieTheme.userBubble)
                        )
                        .onTapGesture {
                            if isComposerFocused || isKeyboardVisible {
                                dismissKeyboard()
                            }
                        }
                }

                // Subtle action icons under user bubble: Copy, Edit, Retry
                HStack(spacing: 16) {
                    Spacer()

                    Button {
                        UIPasteboard.general.string = msg.content
                        copiedMessageId = msg.id
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            if copiedMessageId == msg.id { copiedMessageId = nil }
                        }
                    } label: {
                        Image(systemName: copiedMessageId == msg.id ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 13.5))
                            .foregroundStyle(GtalkieTheme.tertiary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("复制")

                    Button {
                        if store.isGeneratingResponse {
                            store.cancelCurrentGeneration()
                        }
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.88)) {
                            editingUserMessageId = msg.id
                            draftText = msg.content
                        }
                        isComposerFocused = true
                    } label: {
                        Image(systemName: "pencil")
                            .font(.system(size: 13.5))
                            .foregroundStyle(editingUserMessageId == msg.id ? GtalkieTheme.clay : GtalkieTheme.tertiary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("编辑")

                    if !store.isGeneratingResponse {
                        Button {
                            if editingUserMessageId == msg.id {
                                editingUserMessageId = nil
                                draftText = ""
                            }
                            Task { await store.retryFromUserMessage(msg) }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 13.5))
                                .foregroundStyle(GtalkieTheme.tertiary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("重试")
                    }
                }
                .padding(.trailing, 4)
            }
        } else {
            assistantEditorialBlock(msg)
        }
    }

    private func assistantEditorialBlock(_ msg: ChatMessage) -> some View {
        let isThisPlaying = store.player.activeMessageId == msg.id
        let paragraphs = msg.indexedParagraphs
        let activeWordRange = isThisPlaying ? store.player.activeWordUTF16Range : nil

        return VStack(alignment: .leading, spacing: 14) {
            // Single-line quiet Thinking Toggle (Calibrated to IMG_3706)
            if !msg.thoughtSummary.isEmpty {
                Button {
                    toggleSet(&expandedThoughtIds, msg.id)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "clock")
                            .font(.system(size: 13))
                        Text(thoughtPreviewTitle(msg.thoughtSummary))
                            .font(GtalkieTheme.uiFont(size: 14))
                            .lineLimit(1)
                        Image(systemName: expandedThoughtIds.contains(msg.id) ? "chevron.down" : "chevron.right")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(GtalkieTheme.tertiary)
                }
                .buttonStyle(.plain)

                if expandedThoughtIds.contains(msg.id) {
                    Text(msg.thoughtSummary)
                        .font(GtalkieTheme.uiFont(size: 13.5))
                        .foregroundStyle(GtalkieTheme.secondary)
                        .lineSpacing(5)
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(GtalkieTheme.surfaceSunk, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
            }

            // Editorial response text directly on canvas (no bubble!) with word-level tap & subtle highlight
            VStack(alignment: .leading, spacing: 15) {
                ForEach(paragraphs) { paragraph in
                    let isActiveSpoken = isThisPlaying &&
                        (store.player.isPlaying || store.player.currentTime > 0 || activeWordRange != nil) &&
                        store.player.currentParagraphIndex == paragraph.index

                    HStack(alignment: .top, spacing: 0) {
                        if isActiveSpoken {
                            RoundedRectangle(cornerRadius: 1.5)
                                .fill(GtalkieTheme.clay)
                                .frame(width: 2.5)
                                .padding(.trailing, 10)
                                .padding(.vertical, 3)
                        }

                        GtalkieSyncedParagraphView(
                            paragraph: paragraph,
                            fontStyle: store.settings.fontStyle,
                            activeWordRangeUTF16: activeWordRange,
                            isKeyboardOpen: isComposerFocused || isKeyboardVisible,
                            onDismissKeyboard: { dismissKeyboard() },
                            onTapWord: { globalUTF16 in
                                guard !msg.isStreaming || isThisPlaying else { return }
                                Task {
                                    await store.player.loadAndPlayMessage(
                                        message: msg,
                                        conversationTitle: store.currentConversation?.title ?? "Gtalkie",
                                        settings: store.settings,
                                        quotaTracker: store.quotaTracker,
                                        targetUTF16Offset: globalUTF16
                                    )
                                }
                            }
                        )
                    }
                    .padding(.vertical, isActiveSpoken ? 6 : 0)
                    .padding(.horizontal, isActiveSpoken ? 8 : 0)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(isActiveSpoken ? GtalkieTheme.activeParagraphWash : .clear)
                    )
                }
            }

            // Citation chips (Grounding sources + Recalled memories)
            if !msg.groundingSources.isEmpty || !msg.retrievedSnippets.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(msg.retrievedSnippets) { snip in
                            GtalkieCitationChip(text: snip.sourceTitle, dotColor: GtalkieTheme.clay)
                        }
                        ForEach(msg.groundingSources.prefix(5)) { src in
                            if let url = URL(string: src.uri) {
                                Link(destination: url) {
                                    GtalkieCitationChip(text: src.hostLabel)
                                }
                            }
                        }
                    }
                }
            }

            // Crisp Claude-style line-icon action row (IMG_3705)
            if !msg.isStreaming && !msg.content.isEmpty {
                HStack(spacing: 22) {
                    Button {
                        UIPasteboard.general.string = msg.content
                        copiedMessageId = msg.id
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            if copiedMessageId == msg.id { copiedMessageId = nil }
                        }
                    } label: {
                        Image(systemName: copiedMessageId == msg.id ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 15))
                            .foregroundStyle(GtalkieTheme.tertiary)
                    }
                    .accessibilityLabel("复制回答")

                    Button {
                        Task { await store.retryAssistantMessage(msg) }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 15))
                            .foregroundStyle(GtalkieTheme.tertiary)
                    }
                    .disabled(store.isBusy)
                    .accessibilityLabel("重新生成")

                    Button {
                        Task {
                            await store.player.loadAndPlayMessage(
                                message: msg,
                                conversationTitle: store.currentConversation?.title ?? "Gtalkie",
                                settings: store.settings,
                                quotaTracker: store.quotaTracker
                            )
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: (isThisPlaying && store.player.isEffectivelyPlaying) ? "pause" : "play")
                                .font(.system(size: 15))
                            if msg.totalAudioDuration > 0 {
                                Text(formatTime(msg.totalAudioDuration))
                                    .font(GtalkieTheme.uiFont(size: 12).monospacedDigit())
                                    .lineLimit(1)
                                    .fixedSize()
                            }
                        }
                        .foregroundStyle(isThisPlaying ? GtalkieTheme.ink : GtalkieTheme.tertiary)
                    }
                    .accessibilityLabel("播放")

                    Button {
                        store.showPodcastPlayerSheet = true
                    } label: {
                        Image(systemName: "headphones")
                            .font(.system(size: 15))
                            .foregroundStyle(GtalkieTheme.tertiary)
                    }
                    .accessibilityLabel("播客播放器")

                    Spacer()
                }
                .padding(.top, 2)
            }
        }
    }

    // MARK: - Bottom Composer Dock (Above Native Liquid Glass Tab Bar)

    private var bottomComposerDock: some View {
        VStack(spacing: 8) {
            if let err = store.errorBanner ?? store.player.lastError {
                HStack(spacing: 8) {
                    Button {
                        showErrorDetailSheet = true
                    } label: {
                        HStack(spacing: 6) {
                            Text(err.replacingOccurrences(of: "\n", with: " "))
                                .font(GtalkieTheme.uiFont(size: 12.5))
                                .foregroundStyle(GtalkieTheme.errorRed)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(GtalkieTheme.tertiary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if store.player.hasFailedChunks {
                        Button("重试") {
                            store.player.retryFailedSynthesis()
                        }
                        .font(GtalkieTheme.uiFont(size: 12.5, weight: .semibold))
                        .foregroundStyle(GtalkieTheme.clay)
                        .fixedSize()
                    }

                    Button("关闭") {
                        store.errorBanner = nil
                        store.player.lastError = nil
                    }
                    .font(GtalkieTheme.uiFont(size: 12.5, weight: .medium))
                    .foregroundStyle(GtalkieTheme.ink)
                    .fixedSize()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(GtalkieTheme.hairline, lineWidth: 0.6))
                .padding(.horizontal, 16)
            }

            if let draft = store.pendingVoiceDraft {
                voicePolishConfirmCard(draft)
                    .padding(.horizontal, 16)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            if editingUserMessageId != nil {
                HStack(spacing: 8) {
                    Image(systemName: "pencil")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(GtalkieTheme.clay)
                    Text("编辑消息")
                        .font(GtalkieTheme.uiFont(size: 12.5, weight: .medium))
                        .foregroundStyle(GtalkieTheme.secondary)
                    Spacer()
                    Button {
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.88)) {
                            editingUserMessageId = nil
                            draftText = ""
                        }
                        isComposerFocused = false
                    } label: {
                        Text("取消")
                            .font(GtalkieTheme.uiFont(size: 12.5))
                            .foregroundStyle(GtalkieTheme.tertiary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(GtalkieTheme.hairline, lineWidth: 0.6))
                .padding(.horizontal, 16)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            if store.shouldShowCompactPodcastBar {
                CompactPodcastBar(store: store)
                    .padding(.horizontal, 16)
            }

            floatingCapsuleComposer
                .padding(.horizontal, 16)
                .padding(.bottom, 10)
        }
        .padding(.top, 6)
        .animation(.spring(response: 0.30, dampingFraction: 0.86), value: store.pendingVoiceDraft != nil)
        .animation(.spring(response: 0.28, dampingFraction: 0.86), value: store.recorder.isRecording)
        .animation(.spring(response: 0.28, dampingFraction: 0.86), value: store.activityPhase == .transcribing)
        .animation(.spring(response: 0.25, dampingFraction: 0.88), value: editingUserMessageId != nil)
    }

    // MARK: - Floating Full-Width Two-Row Composer (Zero Side Dead Space)

    private var floatingCapsuleComposer: some View {
        let hasDraft = !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let recording = store.recorder.isRecording
        let polishing = !recording && store.activityPhase == .transcribing

        return VStack(alignment: .leading, spacing: 6) {
            // Top Row: Full-width text / live speech / polishing preview
            Group {
                if recording {
                    VStack(alignment: .leading, spacing: 3) {
                        if store.recorder.liveTranscript.isEmpty {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(GtalkieTheme.clay)
                                    .frame(width: 7, height: 7)
                                    .scaleEffect(1.0 + CGFloat(store.recorder.normalizedLevel) * 0.6)
                                    .animation(.easeOut(duration: 0.08), value: store.recorder.normalizedLevel)
                                Text(String(format: "正在倾听 %.1fs", store.recorder.duration))
                                    .font(GtalkieTheme.uiFont(size: 15.5).monospacedDigit())
                                    .foregroundStyle(GtalkieTheme.secondary)
                                    .lineLimit(1)
                            }
                        } else {
                            Text(store.recorder.liveTranscript)
                                .font(GtalkieTheme.uiFont(size: 16))
                                .foregroundStyle(GtalkieTheme.ink)
                                .lineSpacing(4)
                                .lineLimit(5)
                                .multilineTextAlignment(.leading)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                    .padding(.vertical, 4)
                } else if polishing {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("正在整理文字…")
                            .font(GtalkieTheme.uiFont(size: 13.5, weight: .medium))
                            .foregroundStyle(GtalkieTheme.clay)
                            .lineLimit(1)
                        if !store.voicePolishingPreview.isEmpty {
                            Text(store.voicePolishingPreview)
                                .font(GtalkieTheme.uiFont(size: 15))
                                .foregroundStyle(GtalkieTheme.tertiary)
                                .lineLimit(3)
                                .multilineTextAlignment(.leading)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                    .padding(.vertical, 4)
                    .transition(.opacity)
                } else {
                    GtalkieAutoGrowingTextView(
                        text: $draftText,
                        isFocused: $isComposerFocused,
                        placeholder: editingUserMessageId != nil ? "修改消息…" : "输入或说话",
                        minHeight: 32,
                        maxHeight: 160
                    )
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)

            // Bottom Row: Action Toolbar
            HStack(spacing: 8) {
                if recording {
                    Button {
                        store.cancelTapToSpeak()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(GtalkieTheme.secondary)
                            .frame(width: 34, height: 34)
                            .background(GtalkieTheme.surfaceSunk, in: Circle())
                    }
                } else if polishing {
                    ZStack {
                        Circle()
                            .fill(GtalkieTheme.surfaceSunk)
                            .frame(width: 34, height: 34)
                        GtalkieThreeBodyDots(dotSize: 3.6)
                    }
                } else {
                    Menu {
                        Button {
                            showNotebookMountSheet = true
                        } label: {
                            Label("挂载个人资料", systemImage: "paperclip")
                        }
                        Button {
                            showMemoryBootstrapSheet = true
                        } label: {
                            Label("导入资料生成初始记忆", systemImage: "person.text.rectangle")
                        }
                        Button {
                            store.updateSettings { $0.thinkingLevel = $0.thinkingLevel.nextCycled }
                        } label: {
                            Label(
                                "思考：\(store.settings.thinkingLevel.nextCycled.shortLabel)",
                                systemImage: "sparkles"
                            )
                        }
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(GtalkieTheme.secondary)
                            .frame(width: 34, height: 34)
                            .background(GtalkieTheme.surfaceSunk, in: Circle())
                    }

                    // Compact Model + Thinking Pill -> opens compact minimalist bottom sheet
                    Button {
                        isComposerFocused = false
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        showModelPickerSheet = true
                    } label: {
                        HStack(spacing: 4) {
                            Text(ChatModelOption.pillName(for: store.settings.chatModelId))
                                .font(GtalkieTheme.uiFont(size: 13, weight: .medium))
                                .foregroundStyle(GtalkieTheme.secondary)
                            Text(store.settings.thinkingLevel.shortLabel)
                                .font(GtalkieTheme.uiFont(size: 12.5))
                                .foregroundStyle(GtalkieTheme.tertiary)
                        }
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 11)
                        .frame(height: 34)
                        .background(GtalkieTheme.surfaceSunk, in: Capsule())
                    }
                    .buttonStyle(.plain)

                    // 1-Tap Web Search Toggle (Default OFF to save $0.035/query!)
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        store.updateSettings { $0.enableSearchGrounding.toggle() }
                    } label: {
                        Image(systemName: "globe")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(store.settings.enableSearchGrounding ? GtalkieTheme.clay : GtalkieTheme.tertiary)
                            .frame(width: 34, height: 34)
                            .background(
                                Circle().fill(store.settings.enableSearchGrounding ? GtalkieTheme.surfaceSunk : .clear)
                            )
                    }
                    .accessibilityLabel(store.settings.enableSearchGrounding ? "联网已开" : "联网已关")
                }

                Spacer()

                if recording {
                    Button {
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        store.finishTapToSpeak()
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 12.5, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                            .background(GtalkieTheme.clay, in: Circle())
                    }
                    .accessibilityLabel("结束说话")
                } else if polishing {
                    Button {
                        store.cancelVoicePolishing()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(GtalkieTheme.secondary)
                            .frame(width: 36, height: 36)
                            .background(GtalkieTheme.surfaceSunk, in: Circle())
                    }
                    .accessibilityLabel("取消整理")
                } else if store.isGeneratingResponse {
                    Button {
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        store.cancelCurrentGeneration()
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(GtalkieTheme.ctaInk)
                            .frame(width: 36, height: 36)
                            .background(GtalkieTheme.cta, in: Circle())
                    }
                    .accessibilityLabel("停止生成")
                } else if hasDraft {
                    Button {
                        isComposerFocused = false
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        Task { await store.toggleTapToSpeak() }
                    } label: {
                        Image(systemName: "mic")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(GtalkieTheme.secondary)
                            .frame(width: 34, height: 34)
                            .background(GtalkieTheme.surfaceSunk, in: Circle())
                    }
                    .accessibilityLabel("点击说话")

                    Button {
                        let text = draftText
                        let editId = editingUserMessageId
                        draftText = ""
                        editingUserMessageId = nil
                        isComposerFocused = false
                        Task {
                            if let editId {
                                await store.submitEditedUserMessage(messageId: editId, newText: text)
                            } else {
                                await store.sendPrompt(text)
                            }
                        }
                    } label: {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(GtalkieTheme.ctaInk)
                            .frame(width: 36, height: 36)
                            .background(GtalkieTheme.cta, in: Circle())
                    }
                } else {
                    Button {
                        isComposerFocused = false
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        Task { await store.toggleTapToSpeak() }
                    } label: {
                        Image(systemName: "mic")
                            .font(.system(size: 15.5, weight: .medium))
                            .foregroundStyle(GtalkieTheme.ctaInk)
                            .frame(width: 36, height: 36)
                            .background(GtalkieTheme.cta, in: Circle())
                    }
                    .accessibilityLabel("点击说话")
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 8)
        }
        .background(GtalkieTheme.composerSurface, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(polishing ? GtalkieTheme.clay.opacity(0.65) : GtalkieTheme.inputBorder, lineWidth: polishing ? 1.0 : 0.8)
        )
    }

    // MARK: - Voice Light-Polish Confirmation Card

    private func voicePolishConfirmCard(_ draft: VoicePolishResult) -> some View {
        GtalkieArtifactCard(padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("语音整理")
                        .font(GtalkieTheme.uiFont(size: 13, weight: .semibold))
                        .foregroundStyle(GtalkieTheme.secondary)
                    Spacer()
                    Button(showRawTranscript ? "隐藏原话" : "看原话") {
                        showRawTranscript.toggle()
                    }
                    .font(GtalkieTheme.uiFont(size: 12.5))
                    .foregroundStyle(GtalkieTheme.tertiary)
                    .fixedSize()

                    Button {
                        store.pendingVoiceDraft = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(GtalkieTheme.tertiary)
                    }
                }

                TextEditor(text: $editablePolishedText)
                    .font(GtalkieTheme.uiFont(size: 15))
                    .foregroundStyle(GtalkieTheme.ink)
                    .scrollContentBackground(.hidden)
                    .frame(minHeight: 52, maxHeight: 104)
                    .padding(8)
                    .background(GtalkieTheme.surfaceSunk, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                if showRawTranscript {
                    Text(draft.rawTranscript)
                        .font(GtalkieTheme.uiFont(size: 12.5))
                        .foregroundStyle(GtalkieTheme.tertiary)
                }

                HStack(spacing: 10) {
                    Button {
                        let raw = draft.rawTranscript
                        Task { await store.sendPrompt(raw) }
                    } label: {
                        Text("发原话")
                            .font(GtalkieTheme.uiFont(size: 14, weight: .medium))
                            .foregroundStyle(GtalkieTheme.ink)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(GtalkieTheme.surfaceSunk, in: Capsule())
                    }

                    Button {
                        let text = editablePolishedText
                        Task { await store.sendPrompt(text) }
                    } label: {
                        Text("发送")
                            .font(GtalkieTheme.uiFont(size: 14, weight: .semibold))
                            .foregroundStyle(GtalkieTheme.ctaInk)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(GtalkieTheme.cta, in: Capsule())
                    }
                }
            }
        }
    }

    private func thoughtPreviewTitle(_ raw: String) -> String {
        let firstLine = raw
            .replacingOccurrences(of: "*", with: "")
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? "思考过程"
        return String(firstLine.prefix(24))
    }

    private func toggleSet(_ set: inout Set<String>, _ id: String) {
        if set.contains(id) { set.remove(id) } else { set.insert(id) }
    }

    private func dismissKeyboard() {
        isComposerFocused = false
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
}

func formatTime(_ seconds: Double) -> String {
    guard seconds.isFinite && seconds >= 0 else { return "0:00" }
    let total = Int(seconds.rounded())
    return String(format: "%d:%02d", total / 60, total % 60)
}

// MARK: - Expandable Full Error Detail Sheet

private struct ErrorDetailSheet: View {
    let errorText: String
    let canRetryTTS: Bool
    let onRetryTTS: () -> Void
    let onDismissError: () -> Void

    @State private var copied = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(errorText)
                        .font(GtalkieTheme.uiFont(size: 14))
                        .foregroundStyle(GtalkieTheme.ink)
                        .lineSpacing(5)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                        .background(GtalkieTheme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(GtalkieTheme.hairline, lineWidth: 0.75))

                    HStack(spacing: 10) {
                        Button {
                            UIPasteboard.general.string = errorText
                            copied = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                        } label: {
                            Text(copied ? "已复制" : "复制全文")
                                .font(GtalkieTheme.uiFont(size: 14, weight: .medium))
                                .foregroundStyle(GtalkieTheme.ink)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 11)
                                .background(GtalkieTheme.surfaceSunk, in: Capsule())
                        }
                        .buttonStyle(.plain)

                        if canRetryTTS {
                            Button(action: onRetryTTS) {
                                Text("重试语音合成")
                                    .font(GtalkieTheme.uiFont(size: 14, weight: .semibold))
                                    .foregroundStyle(GtalkieTheme.ctaInk)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 11)
                                    .background(GtalkieTheme.cta, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(18)
            }
            .background(GtalkieTheme.canvas)
            .navigationTitle("错误详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("清除", action: onDismissError)
                        .foregroundStyle(GtalkieTheme.secondary)
                }
            }
        }
    }
}

// MARK: - Reusable Compact Podcast Bar (Tap 1: Jump to Source Chat -> Tap 2: Open Full Player; Scrubbable Full-Article Timeline)

struct CompactPodcastBar: View {
    @Bindable var store: AppStore
    @State private var isScrubbing = false
    @State private var scrubFraction: Double = 0

    var body: some View {
        let totalDur = max(store.player.virtualTotalDuration, store.player.totalDuration)
        let displayTime = isScrubbing ? (totalDur * scrubFraction) : store.player.currentTime
        let progress = totalDur > 0 ? min(1.0, max(0.0, displayTime / totalDur)) : 0
        let bufferedRatio = totalDur > 0 ? min(1.0, max(0.0, store.player.totalDuration / totalDur)) : 0
        let showsReturnCue = !store.isViewingActivePodcastConversation && store.player.activeConversationId != nil

        VStack(spacing: 4) {
            HStack(spacing: 10) {
                Button {
                    store.player.togglePlayPause()
                } label: {
                    Image(systemName: store.player.isEffectivelyPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(GtalkieTheme.ink)
                        .frame(width: 28, height: 28)
                        .background(GtalkieTheme.surfaceSunk, in: Circle())
                }
                .disabled(store.player.chunks.isEmpty && !store.player.isWaitingForFirstAudio && totalDur <= 0)

                HStack(spacing: 5) {
                    Text(store.player.isWaitingForFirstAudio ? "思考中…" : store.player.activeTitle)
                        .font(GtalkieTheme.uiFont(size: 13.5, weight: .medium))
                        .foregroundStyle(GtalkieTheme.ink)
                        .lineLimit(1)

                    if showsReturnCue {
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(GtalkieTheme.clay)
                    }

                    Spacer(minLength: 4)

                    Text(totalDur > 0
                         ? "\(formatTime(displayTime)) / \(formatTime(totalDur))"
                         : "缓冲中")
                        .font(GtalkieTheme.uiFont(size: 12).monospacedDigit())
                        .foregroundStyle(isScrubbing ? GtalkieTheme.clay : GtalkieTheme.tertiary)
                        .lineLimit(1)
                        .fixedSize()
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    Task { await store.handleCompactPodcastBarTap() }
                }

                Button {
                    store.player.stop()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(GtalkieTheme.tertiary)
                        .frame(width: 22, height: 22)
                }
            }

            // Directly scrubbable full-article progress bar with generous 18pt touch target
            GeometryReader { geo in
                let width = max(1, geo.size.width)
                let trackH: CGFloat = isScrubbing ? 4.5 : 3.0
                let thumbD: CGFloat = isScrubbing ? 11.0 : 7.0
                let clampedX = min(width, max(0, width * progress))

                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(GtalkieTheme.hairline)
                        .frame(height: trackH)

                    if bufferedRatio > 0 && bufferedRatio < 0.99 {
                        Capsule()
                            .fill(GtalkieTheme.clay.opacity(0.22))
                            .frame(width: width * bufferedRatio, height: trackH)
                    }

                    Capsule()
                        .fill(GtalkieTheme.clay)
                        .frame(width: max(trackH, clampedX), height: trackH)

                    if totalDur > 0 {
                        Circle()
                            .fill(GtalkieTheme.clay)
                            .frame(width: thumbD, height: thumbD)
                            .offset(x: min(width - thumbD, max(0, clampedX - thumbD * 0.5)))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                .contentShape(Rectangle())
                .highPriorityGesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard totalDur > 0 else { return }
                            let frac = min(1.0, max(0.0, Double(value.location.x / width)))
                            if !isScrubbing {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                isScrubbing = true
                            }
                            scrubFraction = frac
                            store.player.previewScrub(to: totalDur * frac)
                        }
                        .onEnded { value in
                            guard totalDur > 0 else {
                                isScrubbing = false
                                return
                            }
                            let frac = min(1.0, max(0.0, Double(value.location.x / width)))
                            isScrubbing = false
                            store.player.seek(to: totalDur * frac)
                        }
                )
            }
            .frame(height: 18)
            .animation(.easeOut(duration: 0.12), value: isScrubbing)
        }
        .padding(.horizontal, 14)
        .padding(.top, 9)
        .padding(.bottom, 4)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(GtalkieTheme.hairline, lineWidth: 0.6))
    }
}

// MARK: - Compact Model & Thinking Bottom Sheet

private struct ModelPickerSheet: View {
    @Bindable var store: AppStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 12) {
            // Models card: bold + soft highlight + tiny terracotta dot (no checkmarks, no subtitles)
            VStack(spacing: 2) {
                ForEach(ChatModelOption.all) { m in
                    let selected = store.settings.chatModelId == m.id
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        store.updateSettings { $0.chatModelId = m.id }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
                            dismiss()
                        }
                    } label: {
                        HStack {
                            Text(m.name)
                                .font(GtalkieTheme.uiFont(size: 15.5, weight: selected ? .semibold : .regular))
                                .foregroundStyle(selected ? GtalkieTheme.ink : GtalkieTheme.secondary)
                                .lineLimit(1)
                            Spacer()
                            if selected {
                                Circle()
                                    .fill(GtalkieTheme.clay)
                                    .frame(width: 6, height: 6)
                            }
                        }
                        .padding(.horizontal, 14)
                        .frame(height: 44)
                        .background(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(selected ? GtalkieTheme.surfaceSunk : .clear)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(6)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(GtalkieTheme.surface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(GtalkieTheme.hairline, lineWidth: 0.75)
            )

            // Thinking level single-tap segmented bar
            HStack {
                Text("思考深度")
                    .font(GtalkieTheme.uiFont(size: 14.5))
                    .foregroundStyle(GtalkieTheme.secondary)

                Spacer()

                HStack(spacing: 3) {
                    ForEach(ThinkingLevelOption.allCases) { lv in
                        let selected = store.settings.thinkingLevel == lv
                        Button {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            withAnimation(.easeInOut(duration: 0.16)) {
                                store.updateSettings { $0.thinkingLevel = lv }
                            }
                        } label: {
                            Text(lv.shortLabel)
                                .font(GtalkieTheme.uiFont(size: 13.5, weight: selected ? .semibold : .regular))
                                .foregroundStyle(selected ? GtalkieTheme.ink : GtalkieTheme.tertiary)
                                .lineLimit(1)
                                .fixedSize()
                                .padding(.horizontal, 12)
                                .frame(height: 30)
                                .background(
                                    Capsule()
                                        .fill(selected ? GtalkieTheme.surface : .clear)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(3)
                .background(GtalkieTheme.surfaceSunk, in: Capsule())
            }
            .padding(.horizontal, 16)
            .frame(height: 52)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(GtalkieTheme.surface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(GtalkieTheme.hairline, lineWidth: 0.75)
            )

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.top, 22)
        .padding(.bottom, 12)
        .background(GtalkieTheme.canvas)
    }
}

// MARK: - Mount Notebook Sheet

struct NotebookMountSheet: View {
    @Bindable var store: AppStore
    @Binding var isPresented: Bool

    var body: some View {
        NavigationStack {
            ZStack {
                GtalkieTheme.canvas.ignoresSafeArea()
                if store.memory.notebooks.isEmpty {
                    ContentUnavailableView("暂无资料", systemImage: "books.vertical")
                } else {
                    List {
                        ForEach(store.memory.notebooks) { nb in
                            let isPinned = store.currentConversation?.pinnedNotebookIds.contains(nb.id) == true
                            Button {
                                Task { await store.togglePinnedNotebookInCurrentConversation(nb.id) }
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: isPinned ? "checkmark.circle.fill" : "circle")
                                        .font(.system(size: 19))
                                        .foregroundStyle(isPinned ? GtalkieTheme.ink : GtalkieTheme.tertiary)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(nb.title)
                                            .font(GtalkieTheme.rowTitleFont(size: 15.5))
                                            .foregroundStyle(GtalkieTheme.ink)
                                            .lineLimit(1)
                                        Text("\(nb.chunkCount) 段")
                                            .font(GtalkieTheme.uiFont(size: 12))
                                            .foregroundStyle(GtalkieTheme.tertiary)
                                    }
                                    Spacer()
                                }
                                .padding(.vertical, 4)
                            }
                            .listRowBackground(GtalkieTheme.canvas)
                            .listRowSeparatorTint(GtalkieTheme.hairline)
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                }
            }
            .navigationTitle("挂载资料")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { isPresented = false }
                }
            }
        }
    }
}
