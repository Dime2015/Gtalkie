import SwiftUI

/// Claude-calibrated bottom-sheet Settings hub (IMG_3702 / IMG_3704).
/// Ultra-clean grouped drill-down menu: zero wrapped buttons, zero verbose walls of copy.
struct SettingsSheetView: View {
    @Bindable var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State private var showAboutAlert = false

    private var shortChatModelName: String {
        switch store.settings.chatModelId {
        case "gemini-4-neon": return "Neon"
        case "gemini-4-carbon": return "Carbon"
        case "gemini-4-hydrogen": return "Hydrogen"
        case "gemini-3.1-pro-preview": return "3.1 Pro"
        default: return "3.8 Flash"
        }
    }

    private var apiKeySummary: String {
        switch (store.hasAPIKey, store.hasOpenRouterAPIKey) {
        case (true, true): return "Gemini · OpenRouter"
        case (true, false): return "Gemini"
        case (false, true): return "OpenRouter"
        case (false, false): return "未配置"
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    // Profile & Monthly Spend Quick Card
                    NavigationLink {
                        QuotaDetailView(store: store)
                    } label: {
                        HStack(spacing: 14) {
                            Image(systemName: "person")
                                .font(.system(size: 17, weight: .medium))
                                .foregroundStyle(GtalkieTheme.ink)
                                .frame(width: 44, height: 44)
                                .background(GtalkieTheme.surfaceSunk, in: Circle())

                            VStack(alignment: .leading, spacing: 3) {
                                Text("个人")
                                    .font(GtalkieTheme.uiFont(size: 16, weight: .medium))
                                    .foregroundStyle(GtalkieTheme.ink)
                                    .lineLimit(1)
                                Text(String(format: "本月预估 $%.2f / $%.0f", store.quotaTracker.totalMonthlyUSD, store.settings.monthlyCreditReferenceUSD))
                                    .font(GtalkieTheme.uiFont(size: 13.5).monospacedDigit())
                                    .foregroundStyle(GtalkieTheme.tertiary)
                                    .lineLimit(1)
                            }

                            Spacer()

                            Image(systemName: "chevron.right")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(GtalkieTheme.tertiary)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)
                        .background(GtalkieTheme.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    }
                    .buttonStyle(.plain)

                    // Group 1: Key & Quota
                    settingsCardGroup {
                        settingsNavRow(
                            icon: "key",
                            title: "API 密钥",
                            value: apiKeySummary,
                            valueColor: store.hasAPIKey ? GtalkieTheme.tertiary : GtalkieTheme.clay
                        ) {
                            APIKeySettingsView(store: store)
                        }
                        cardHairline
                        settingsNavRow(
                            icon: "creditcard",
                            title: "额度与熔断",
                            value: String(format: "$%.2f", store.quotaTracker.totalMonthlyUSD)
                        ) {
                            QuotaDetailView(store: store)
                        }
                    }

                    // Group 2: Voice, Models, Transcription, Memory, Appearance
                    settingsCardGroup {
                        settingsNavRow(
                            icon: "waveform",
                            title: "播客语音",
                            value: store.settings.activeVoiceDisplayName
                        ) {
                            VoicePodcastSettingsView(store: store)
                        }
                        cardHairline
                        settingsNavRow(
                            icon: "sparkles",
                            title: "模型与搜索",
                            value: "\(shortChatModelName) · \(store.settings.thinkingLevel.shortLabel)"
                        ) {
                            ModelAndSearchSettingsView(store: store)
                        }
                        cardHairline
                        settingsNavRow(
                            icon: "mic",
                            title: "语音转写",
                            value: store.settings.voicePolishModelId.contains("hydrogen") ? "Hydrogen" : "Flash"
                        ) {
                            TranscriptionSettingsView(store: store)
                        }
                        cardHairline
                        settingsNavRow(
                            icon: "lock.shield",
                            title: "记忆与缓存",
                            value: store.settings.autoApplyMemoryDiff ? "自动演化" : "轻确认"
                        ) {
                            MemoryAndCacheSettingsView(store: store)
                        }
                        cardHairline
                        settingsNavRow(
                            icon: "paintpalette",
                            title: "外观",
                            value: store.settings.fontStyle == .sans ? "苹方" : "宋体"
                        ) {
                            AppearanceSettingsView(store: store)
                        }
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 12)
                .padding(.bottom, 32)
            }
            .background(GtalkieTheme.canvas.ignoresSafeArea())
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(GtalkieTheme.ink)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showAboutAlert = true } label: {
                        Image(systemName: "info.circle")
                            .font(.system(size: 16))
                            .foregroundStyle(GtalkieTheme.ink)
                    }
                }
            }
            .alert("Gtalkie 1.0", isPresented: $showAboutAlert) {
                Button("好", role: .cancel) {}
            } message: {
                Text("随身深度播客对话客户端\n数据与 Key 均仅保存在本机。")
            }
        }
    }

    private func settingsCardGroup<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 0) {
            content()
        }
        .background(GtalkieTheme.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private var cardHairline: some View {
        Rectangle()
            .fill(GtalkieTheme.hairline)
            .frame(height: 0.5)
            .padding(.leading, 54)
    }

    private func settingsNavRow<Dest: View>(
        icon: String,
        title: String,
        value: String,
        valueColor: Color = GtalkieTheme.tertiary,
        @ViewBuilder destination: () -> Dest
    ) -> some View {
        NavigationLink(destination: destination) {
            HStack(spacing: 14) {
                Image(systemName: icon)
                    .font(.system(size: 17, weight: .regular))
                    .foregroundStyle(GtalkieTheme.secondary)
                    .frame(width: 24)

                Text(title)
                    .font(GtalkieTheme.uiFont(size: 16))
                    .foregroundStyle(GtalkieTheme.ink)
                    .lineLimit(1)

                Spacer(minLength: 8)

                Text(value)
                    .font(GtalkieTheme.uiFont(size: 14).monospacedDigit())
                    .foregroundStyle(valueColor)
                    .lineLimit(1)

                Image(systemName: "chevron.right")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(GtalkieTheme.tertiary)
            }
            .padding(.horizontal, 16)
            .frame(height: 54)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Subpage 1: API Key

private struct APIKeySettingsView: View {
    @Bindable var store: AppStore
    @State private var geminiDraft = ""
    @State private var geminiFeedback: String?
    @State private var openRouterDraft = ""
    @State private var openRouterFeedback: String?

    var body: some View {
        Form {
            Section {
                SecureField(store.hasAPIKey ? "输入新 Key 以更新" : "粘贴 Gemini API Key", text: $geminiDraft)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                Button("保存至 Keychain") {
                    let ok = store.saveAPIKey(geminiDraft)
                    if ok {
                        geminiDraft = ""
                        geminiFeedback = "已保存"
                    } else {
                        geminiFeedback = "保存失败"
                    }
                }
                .disabled(geminiDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                if store.hasAPIKey {
                    Button("清除 Key", role: .destructive) {
                        _ = store.saveAPIKey("")
                        geminiFeedback = "已清除"
                    }
                }
            } header: {
                Text("Gemini")
            } footer: {
                if let geminiFeedback {
                    Text(geminiFeedback)
                }
            }

            Section {
                SecureField(store.hasOpenRouterAPIKey ? "输入新 Key 以更新" : "粘贴 OpenRouter API Key", text: $openRouterDraft)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                Button("保存至 Keychain") {
                    let ok = store.saveOpenRouterAPIKey(openRouterDraft)
                    if ok {
                        openRouterDraft = ""
                        openRouterFeedback = "已保存"
                    } else {
                        openRouterFeedback = "保存失败"
                    }
                }
                .disabled(openRouterDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                if store.hasOpenRouterAPIKey {
                    Button("清除 Key", role: .destructive) {
                        _ = store.saveOpenRouterAPIKey("")
                        openRouterFeedback = "已清除"
                    }
                }
            } header: {
                Text("OpenRouter")
            } footer: {
                if let openRouterFeedback {
                    Text(openRouterFeedback)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(GtalkieTheme.canvas)
        .navigationTitle("API 密钥")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Subpage 2: Quota & Hard Fuse

private struct QuotaDetailView: View {
    @Bindable var store: AppStore
    @State private var showResetConfirm = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                // Big New York figure header
                HStack(alignment: .bottom, spacing: 20) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("本月预估")
                            .font(GtalkieTheme.uiFont(size: 13))
                            .foregroundStyle(GtalkieTheme.tertiary)
                        Text(String(format: "$%.2f", store.quotaTracker.totalMonthlyUSD))
                            .font(GtalkieTheme.figureFont(size: 52))
                            .foregroundStyle(GtalkieTheme.ink)
                            .tracking(-1.5)
                            .lineLimit(1)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 4) {
                        Text(String(format: "赠金 $%.0f", store.settings.monthlyCreditReferenceUSD))
                            .font(GtalkieTheme.uiFont(size: 13.5).monospacedDigit())
                            .foregroundStyle(GtalkieTheme.secondary)
                        Text(String(format: "熔断 $%.0f", store.settings.hardStopUSD))
                            .font(GtalkieTheme.uiFont(size: 13.5).monospacedDigit())
                            .foregroundStyle(GtalkieTheme.tertiary)
                    }
                }

                // 14-day bar chart
                let days = store.quotaTracker.dailySpendLast14Days()
                let maxVal = max(0.05, days.map(\.usd).max() ?? 0.05)
                GtalkieArtifactCard(padding: 16) {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text("近 14 天每日消耗")
                                .font(GtalkieTheme.uiFont(size: 12.5))
                                .foregroundStyle(GtalkieTheme.tertiary)
                            Spacer()
                            Text("\(store.quotaTracker.monthlyEntries.count) 次调用")
                                .font(GtalkieTheme.uiFont(size: 12.5).monospacedDigit())
                                .foregroundStyle(GtalkieTheme.tertiary)
                        }
                        HStack(alignment: .bottom, spacing: 6) {
                            ForEach(Array(days.enumerated()), id: \.offset) { _, d in
                                let ratio = d.usd > 0 ? max(0.10, d.usd / maxVal) : 0.06
                                VStack(spacing: 4) {
                                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                                        .fill(d.isToday ? GtalkieTheme.clay : GtalkieTheme.hairline)
                                        .frame(maxWidth: .infinity)
                                        .frame(height: max(5, 72 * ratio))
                                    Text(d.dayLabel)
                                        .font(GtalkieTheme.uiFont(size: 10).monospacedDigit())
                                        .foregroundStyle(d.isToday ? GtalkieTheme.ink : GtalkieTheme.tertiary)
                                }
                            }
                        }
                        .frame(height: 92)
                    }
                }

                // Category breakdown
                let breakdown = store.quotaTracker.spendByCategory()
                if !breakdown.isEmpty {
                    VStack(spacing: 0) {
                        ForEach(Array(breakdown.enumerated()), id: \.offset) { idx, item in
                            HStack {
                                Text(item.0.displayName)
                                    .font(GtalkieTheme.uiFont(size: 15))
                                    .foregroundStyle(GtalkieTheme.ink)
                                Spacer()
                                Text(String(format: "$%.4f", item.1))
                                    .font(GtalkieTheme.numFont(size: 16))
                                    .foregroundStyle(GtalkieTheme.secondary)
                            }
                            .padding(.horizontal, 16)
                            .frame(height: 48)
                            if idx < breakdown.count - 1 {
                                Rectangle().fill(GtalkieTheme.hairline).frame(height: 0.5).padding(.leading, 16)
                            }
                        }
                    }
                    .background(GtalkieTheme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                }

                // Guard controls
                VStack(spacing: 0) {
                    Toggle("硬熔断保护", isOn: Binding(
                        get: { store.settings.hardStopEnabled },
                        set: { v in store.updateSettings { $0.hardStopEnabled = v } }
                    ))
                    .font(GtalkieTheme.uiFont(size: 15.5))
                    .tint(GtalkieTheme.clay)
                    .padding(.horizontal, 16)
                    .frame(height: 52)

                    Rectangle().fill(GtalkieTheme.hairline).frame(height: 0.5).padding(.leading, 16)

                    Stepper(
                        value: Binding(
                            get: { store.settings.softWarningUSD },
                            set: { v in store.updateSettings { $0.softWarningUSD = min(v, $0.hardStopUSD) } }
                        ),
                        in: 5...max(5, store.settings.hardStopUSD),
                        step: 1
                    ) {
                        Text(String(format: "提醒线 $%.0f", store.settings.softWarningUSD))
                            .font(GtalkieTheme.uiFont(size: 15.5).monospacedDigit())
                    }
                    .padding(.horizontal, 16)
                    .frame(height: 52)

                    Rectangle().fill(GtalkieTheme.hairline).frame(height: 0.5).padding(.leading, 16)

                    Stepper(
                        value: Binding(
                            get: { store.settings.hardStopUSD },
                            set: { v in store.updateSettings { $0.hardStopUSD = v } }
                        ),
                        in: 10...40,
                        step: 1
                    ) {
                        Text(String(format: "熔断线 $%.0f", store.settings.hardStopUSD))
                            .font(GtalkieTheme.uiFont(size: 15.5).monospacedDigit())
                    }
                    .padding(.horizontal, 16)
                    .frame(height: 52)
                }
                .background(GtalkieTheme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))

                if case .hardStopped = store.quotaTracker.state(for: store.settings) {
                    Button {
                        store.quotaTracker.temporaryBypassGranted = true
                    } label: {
                        Text("本次临时放行")
                            .font(GtalkieTheme.uiFont(size: 15, weight: .medium))
                            .foregroundStyle(GtalkieTheme.clay)
                            .frame(maxWidth: .infinity)
                            .frame(height: 48)
                            .background(GtalkieTheme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                }

                Button("重置本月统计", role: .destructive) {
                    showResetConfirm = true
                }
                .font(GtalkieTheme.uiFont(size: 15))
                .frame(maxWidth: .infinity)
                .frame(height: 48)
                .background(GtalkieTheme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 16)
        }
        .background(GtalkieTheme.canvas.ignoresSafeArea())
        .navigationTitle("额度与熔断")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("清零本月统计？", isPresented: $showResetConfirm, titleVisibility: .visible) {
            Button("清零", role: .destructive) {
                Task { await store.quotaTracker.resetMonth() }
            }
            Button("取消", role: .cancel) {}
        }
    }
}

// MARK: - Subpage 3: Voice & Podcast

private struct VoicePodcastSettingsView: View {
    @Bindable var store: AppStore
    @State private var isAuditioning = false
    @State private var auditionError: String?

    private var canAudition: Bool {
        store.settings.ttsProvider == .openRouter ? store.hasOpenRouterAPIKey : store.hasAPIKey
    }

    var body: some View {
        Form {
            Section {
                Picker("语音引擎", selection: Binding(
                    get: { store.settings.ttsProvider },
                    set: { v in store.updateSettings { $0.ttsProvider = v } }
                )) {
                    ForEach(TTSProviderOption.allCases) { p in
                        Text(p.displayName).tag(p)
                    }
                }

                if store.settings.ttsProvider == .openRouter {
                    Picker("语音模型", selection: Binding(
                        get: { store.settings.openRouterTTSModelId },
                        set: { v in
                            store.updateSettings { s in
                                s.openRouterTTSModelId = v
                                let voices = VoiceOption.openRouterVoices(for: v)
                                if !voices.contains(where: { $0.id == s.openRouterVoiceName }),
                                   let first = voices.first {
                                    s.openRouterVoiceName = first.id
                                }
                            }
                        }
                    )) {
                        ForEach(TTSModelOption.openRouterAll) { opt in
                            Text(opt.name).tag(opt.id)
                        }
                    }

                    Picker("音色", selection: Binding(
                        get: { store.settings.openRouterVoiceName },
                        set: { v in store.updateSettings { $0.openRouterVoiceName = v } }
                    )) {
                        ForEach(VoiceOption.openRouterVoices(for: store.settings.openRouterTTSModelId)) { v in
                            Text(v.name).tag(v.id)
                        }
                    }

                    if !store.hasOpenRouterAPIKey {
                        NavigationLink {
                            APIKeySettingsView(store: store)
                        } label: {
                            Text("配置 OpenRouter Key")
                                .foregroundStyle(GtalkieTheme.clay)
                        }
                    }
                } else {
                    Picker("语音模型", selection: Binding(
                        get: { store.settings.ttsModelId },
                        set: { v in store.updateSettings { $0.ttsModelId = v } }
                    )) {
                        ForEach(TTSModelOption.all) { opt in
                            Text(opt.name).tag(opt.id)
                        }
                    }

                    Picker("音色", selection: Binding(
                        get: { store.settings.voiceName },
                        set: { v in store.updateSettings { $0.voiceName = v } }
                    )) {
                        ForEach(VoiceOption.all) { v in
                            Text(v.name).tag(v.id)
                        }
                    }
                }

                Button {
                    Task { await audition() }
                } label: {
                    HStack {
                        Text("试听")
                        Spacer()
                        if isAuditioning { ProgressView().scaleEffect(0.8) }
                    }
                }
                .disabled(isAuditioning || !canAudition)

                if let auditionError {
                    Text(auditionError)
                        .font(.caption)
                        .foregroundStyle(GtalkieTheme.errorRed)
                }
            }

            Section {
                Picker("语速", selection: Binding<Float>(
                    get: {
                        let options: [Float] = [0.8, 1.0, 1.2, 1.4, 1.6, 1.8, 2.0]
                        return options.min(by: { abs($0 - store.settings.playbackRate) < abs($1 - store.settings.playbackRate) }) ?? 1.0
                    },
                    set: { v in store.updateSettings { $0.playbackRate = v } }
                )) {
                    ForEach([Float(0.8), 1.0, 1.2, 1.4, 1.6, 1.8, 2.0], id: \.self) { rate in
                        Text(String(format: "%.1f×", rate)).tag(rate)
                    }
                }

                Picker("风格", selection: Binding(
                    get: { store.settings.deliveryStyle },
                    set: { v in store.updateSettings { $0.deliveryStyle = v } }
                )) {
                    ForEach(DeliveryStylePreset.allCases) { p in
                        Text(p.displayName).tag(p)
                    }
                }

                TextField("自定义风格", text: Binding(
                    get: { store.settings.customStyleOverride },
                    set: { v in store.updateSettings { $0.customStyleOverride = v } }
                ))

                Toggle("自动开播", isOn: Binding(
                    get: { store.settings.autoPlayResponses },
                    set: { v in store.updateSettings { $0.autoPlayResponses = v } }
                ))
                .tint(GtalkieTheme.clay)
            }
        }
        .scrollContentBackground(.hidden)
        .background(GtalkieTheme.canvas)
        .navigationTitle("播客语音")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func audition() async {
        isAuditioning = true
        auditionError = nil
        defer { isAuditioning = false }
        do {
            try await store.player.auditionVoice(
                voiceName: store.settings.activeVoiceId,
                settings: store.settings,
                quotaTracker: store.quotaTracker
            )
        } catch {
            auditionError = error.localizedDescription
        }
    }
}

// MARK: - Subpage 4: Model & Search

private struct ModelAndSearchSettingsView: View {
    @Bindable var store: AppStore

    var body: some View {
        Form {
            Section {
                Picker("主模型", selection: Binding(
                    get: { store.settings.chatModelId },
                    set: { v in store.updateSettings { $0.chatModelId = v } }
                )) {
                    ForEach(ChatModelOption.all) { m in
                        Text(m.name).tag(m.id)
                    }
                }

                Picker("思考深度", selection: Binding(
                    get: { store.settings.thinkingLevel },
                    set: { v in store.updateSettings { $0.thinkingLevel = v } }
                )) {
                    ForEach(ThinkingLevelOption.allCases) { lv in
                        Text(lv.shortLabel).tag(lv)
                    }
                }

                Toggle("默认联网", isOn: Binding(
                    get: { store.settings.enableSearchGrounding },
                    set: { v in store.updateSettings { $0.enableSearchGrounding = v } }
                ))
                .tint(GtalkieTheme.clay)
            }

            Section {
                Toggle("旧轮次摘要压缩", isOn: Binding(
                    get: { store.settings.compressOlderHistory },
                    set: { v in store.updateSettings { $0.compressOlderHistory = v } }
                ))
                .tint(GtalkieTheme.clay)

                Toggle("追问自动轻思考", isOn: Binding(
                    get: { store.settings.smartFollowupThinking },
                    set: { v in store.updateSettings { $0.smartFollowupThinking = v } }
                ))
                .tint(GtalkieTheme.clay)
            }
        }
        .scrollContentBackground(.hidden)
        .background(GtalkieTheme.canvas)
        .navigationTitle("模型与搜索")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Subpage 5: Transcription

private struct TranscriptionSettingsView: View {
    @Bindable var store: AppStore

    var body: some View {
        Form {
            Section {
                Picker("转写模式", selection: Binding(
                    get: { store.settings.voicePipelineMode },
                    set: { v in store.updateSettings { $0.voicePipelineMode = v } }
                )) {
                    ForEach(VoicePipelineMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }

                Picker("整理模型", selection: Binding(
                    get: { store.settings.voicePolishModelId },
                    set: { v in store.updateSettings { $0.voicePolishModelId = v } }
                )) {
                    ForEach(VoicePolishModelOption.all) { opt in
                        Text(opt.name).tag(opt.id)
                    }
                }

                Toggle("口语轻润色", isOn: Binding(
                    get: { store.settings.enableVoicePolish },
                    set: { v in store.updateSettings { $0.enableVoicePolish = v } }
                ))
                .tint(GtalkieTheme.clay)

                Toggle("发前确认", isOn: Binding(
                    get: { store.settings.confirmBeforeSendVoice },
                    set: { v in store.updateSettings { $0.confirmBeforeSendVoice = v } }
                ))
                .tint(GtalkieTheme.clay)
            }

            Section("术语词表") {
                TextEditor(text: Binding(
                    get: { store.settings.customGlossaryTerms },
                    set: { v in store.updateSettings { $0.customGlossaryTerms = v } }
                ))
                .frame(minHeight: 80)
            }
        }
        .scrollContentBackground(.hidden)
        .background(GtalkieTheme.canvas)
        .navigationTitle("语音转写")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Subpage 6: Memory & Cache

private struct MemoryAndCacheSettingsView: View {
    @Bindable var store: AppStore
    @State private var cacheBytes: Int64 = 0

    var body: some View {
        Form {
            Section {
                Toggle("自动演化记忆", isOn: Binding(
                    get: { store.settings.autoApplyMemoryDiff },
                    set: { v in store.updateSettings { $0.autoApplyMemoryDiff = v } }
                ))
                .tint(GtalkieTheme.clay)
            }

            Section {
                HStack {
                    Text("音频缓存")
                    Spacer()
                    Text(ByteCountFormatter.string(fromByteCount: cacheBytes, countStyle: .file))
                        .foregroundStyle(GtalkieTheme.tertiary)
                        .monospacedDigit()
                }
                Button("清空缓存", role: .destructive) {
                    store.player.stop()
                    AudioDiskCache.shared.clearAllCache()
                    Task {
                        await SQLiteDB.shared.clearAllAudioChunksAndDurations()
                        for idx in store.messages.indices {
                            store.messages[idx].totalAudioDuration = 0
                        }
                        cacheBytes = AudioDiskCache.shared.totalCacheSizeBytes()
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(GtalkieTheme.canvas)
        .navigationTitle("记忆与缓存")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            cacheBytes = AudioDiskCache.shared.totalCacheSizeBytes()
        }
    }
}

// MARK: - Subpage 7: Appearance

private struct AppearanceSettingsView: View {
    @Bindable var store: AppStore

    var body: some View {
        Form {
            Section("正文字体") {
                Picker("字体", selection: Binding(
                    get: { store.settings.fontStyle },
                    set: { v in store.updateSettings { $0.fontStyle = v } }
                )) {
                    ForEach(ResponseFontStyle.allCases) { st in
                        Text(st.displayName).tag(st)
                    }
                }
                .pickerStyle(.segmented)

                Text("古罗马引水渠不仅是 engineering 奇迹，更是一套把公共生活做成帝国软实力的政治制度。")
                    .font(GtalkieTheme.voiceFont(size: 16.0, style: store.settings.fontStyle))
                    .foregroundStyle(GtalkieTheme.ink)
                    .lineSpacing(6.5)
                    .padding(.vertical, 6)
            }
        }
        .scrollContentBackground(.hidden)
        .background(GtalkieTheme.canvas)
        .navigationTitle("外观")
        .navigationBarTitleDisplayMode(.inline)
    }
}
