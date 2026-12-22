import SwiftUI
import UniformTypeIdentifiers

enum MemorySectionTab: String, CaseIterable, Identifiable {
    case profile = "核心档案"
    case notebooks = "资料库"
    case episodes = "对话卡片"

    var id: String { rawValue }
}

struct MemoryView: View {
    @Bindable var store: AppStore
    var onOpenSidebar: () -> Void
    var onOpenSettings: () -> Void

    @State private var activeTab: MemorySectionTab = .profile
    @State private var showProfileEditor = false
    @State private var showRevisionsSheet = false
    @State private var showBootstrapSheet = false
    @State private var showNewNotebookSheet = false
    @State private var editingNotebook: Notebook?
    @State private var showFileImporter = false
    @State private var importError: String?

    var body: some View {
        ZStack {
            GtalkieTheme.canvas.ignoresSafeArea()

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    // Clean Header Row (Aligned with TalkView floating circles)
                    HStack(spacing: 12) {
                        Button(action: onOpenSidebar) {
                            Image(systemName: "line.3.horizontal.decrease")
                                .font(.system(size: 16, weight: .medium))
                                .foregroundStyle(GtalkieTheme.ink)
                                .frame(width: 42, height: 42)
                                .background(.regularMaterial, in: Circle())
                                .overlay(Circle().strokeBorder(GtalkieTheme.hairline, lineWidth: 0.6))
                        }

                        Text("记忆与资料")
                            .font(GtalkieTheme.titleFont(size: 22, style: store.settings.fontStyle))
                            .foregroundStyle(GtalkieTheme.ink)
                            .lineLimit(1)

                        Spacer()

                        Menu {
                            Button { showBootstrapSheet = true } label: {
                                Label("从资料生成初始记忆", systemImage: "person.text.rectangle")
                            }
                            Button { showProfileEditor = true } label: {
                                Label("编辑核心档案", systemImage: "pencil")
                            }
                            Button { showRevisionsSheet = true } label: {
                                Label("演化历史", systemImage: "clock.arrow.circlepath")
                            }
                            Divider()
                            Button { showNewNotebookSheet = true } label: {
                                Label("新建笔记", systemImage: "plus")
                            }
                            Button { showFileImporter = true } label: {
                                Label("导入文档", systemImage: "doc.badge.plus")
                            }
                            Divider()
                            Button { store.triggerManualReflectionNow() } label: {
                                Label("提炼当前对话", systemImage: "sparkles")
                            }
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 16, weight: .medium))
                                .foregroundStyle(GtalkieTheme.ink)
                                .frame(width: 42, height: 42)
                                .background(.regularMaterial, in: Circle())
                                .overlay(Circle().strokeBorder(GtalkieTheme.hairline, lineWidth: 0.6))
                        }
                    }
                    .padding(.top, 8)

                    if let banner = store.memory.statusBanner {
                        HStack(spacing: 8) {
                            Text(banner)
                                .font(GtalkieTheme.uiFont(size: 13))
                                .foregroundStyle(GtalkieTheme.ink)
                                .multilineTextAlignment(.leading)
                            Spacer(minLength: 4)
                            Button {
                                store.memory.statusBanner = nil
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 11))
                                    .foregroundStyle(GtalkieTheme.tertiary)
                            }
                        }
                        .padding(12)
                        .background(GtalkieTheme.surfaceSunk, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }

                    if let importError {
                        Text(importError)
                            .font(GtalkieTheme.uiFont(size: 13))
                            .foregroundStyle(GtalkieTheme.errorRed)
                    }

                    if !store.settings.hasCompletedMemoryOnboarding {
                        initialMemoryOnboardingCard
                    }

                    if !store.memory.pendingDiffs.isEmpty {
                        pendingDiffsSection
                    }

                    GtalkieSegmentControl(items: MemorySectionTab.allCases, selection: $activeTab) { $0.rawValue }

                    switch activeTab {
                    case .profile:
                        coreProfileSection
                    case .notebooks:
                        notebooksSection
                    case .episodes:
                        episodesSection
                    }
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 32)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if store.shouldShowCompactPodcastBar {
                CompactPodcastBar(store: store)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 10)
                    .padding(.top, 6)
            }
        }
        .sheet(isPresented: $showBootstrapSheet) {
            MemoryBootstrapSheet(store: store)
        }
        .sheet(isPresented: $showProfileEditor) {
            CoreProfileEditorSheet(store: store)
        }
        .sheet(isPresented: $showRevisionsSheet) {
            MemoryRevisionsSheet(store: store)
        }
        .sheet(isPresented: $showNewNotebookSheet) {
            NotebookEditorSheet(store: store, existing: nil)
        }
        .sheet(item: $editingNotebook) { nb in
            NotebookEditorSheet(store: store, existing: nb)
        }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: DocumentIngestionService.supportedContentTypes,
            allowsMultipleSelection: true
        ) { result in
            handleFileImport(result)
        }
    }

    // MARK: - Compact Onboarding Card (Zero Clutter, Strict Single-Line Buttons)

    private var initialMemoryOnboardingCard: some View {
        GtalkieArtifactCard(padding: 16) {
            HStack(spacing: 12) {
                Text("初始记忆")
                    .font(GtalkieTheme.uiFont(size: 15.5, weight: .medium))
                    .foregroundStyle(GtalkieTheme.ink)
                    .lineLimit(1)

                Spacer()

                Button {
                    store.updateSettings { $0.hasCompletedMemoryOnboarding = true }
                } label: {
                    Text("跳过")
                        .font(GtalkieTheme.uiFont(size: 13.5))
                        .foregroundStyle(GtalkieTheme.tertiary)
                        .fixedSize()
                }

                Button {
                    showBootstrapSheet = true
                } label: {
                    Text("生成")
                        .font(GtalkieTheme.uiFont(size: 13.5, weight: .semibold))
                        .foregroundStyle(GtalkieTheme.ctaInk)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 7)
                        .background(GtalkieTheme.cta, in: Capsule())
                }
            }
        }
    }

    // MARK: - Pending Diffs

    private var pendingDiffsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(store.memory.pendingDiffs) { diff in
                GtalkieArtifactCard(padding: 16) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(diff.summaryNote)
                            .font(GtalkieTheme.uiFont(size: 15, weight: .medium))
                            .foregroundStyle(GtalkieTheme.ink)
                            .multilineTextAlignment(.leading)

                        ForEach(Array(diff.focusAdditions.enumerated()), id: \.offset) { _, add in
                            Text("+ \(add.topic)：\(add.context)")
                                .font(GtalkieTheme.uiFont(size: 13.5))
                                .foregroundStyle(GtalkieTheme.secondary)
                                .multilineTextAlignment(.leading)
                        }
                        ForEach(Array(diff.viewEvolutions.enumerated()), id: \.offset) { _, evo in
                            Text("↻ [\(evo.domain)] \(evo.newStance)")
                                .font(GtalkieTheme.uiFont(size: 13.5))
                                .foregroundStyle(GtalkieTheme.ink)
                                .multilineTextAlignment(.leading)
                        }

                        HStack(spacing: 10) {
                            Button {
                                Task { await store.memory.dismissPendingDiff(diff) }
                            } label: {
                                Text("忽略")
                                    .font(GtalkieTheme.uiFont(size: 14, weight: .medium))
                                    .foregroundStyle(GtalkieTheme.ink)
                                    .lineLimit(1)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 9)
                                    .background(GtalkieTheme.surfaceSunk, in: Capsule())
                            }

                            Button {
                                Task { await store.memory.applyDiff(diff) }
                            } label: {
                                Text("采纳")
                                    .font(GtalkieTheme.uiFont(size: 14, weight: .semibold))
                                    .foregroundStyle(GtalkieTheme.ctaInk)
                                    .lineLimit(1)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 9)
                                    .background(GtalkieTheme.cta, in: Capsule())
                            }
                        }
                        .padding(.top, 2)
                    }
                }
            }
        }
    }

    // MARK: - Core Profile

    private var coreProfileSection: some View {
        let profile = store.memory.coreProfile
        let activeFocus = profile.activeFocusWithDecay()

        return VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("背景")
                        .font(GtalkieTheme.uiFont(size: 13, weight: .medium))
                        .foregroundStyle(GtalkieTheme.tertiary)
                    Spacer()
                    Button("编辑") { showProfileEditor = true }
                        .font(GtalkieTheme.uiFont(size: 13.5, weight: .medium))
                        .foregroundStyle(GtalkieTheme.ink)
                        .fixedSize()
                }

                Text(profile.identity)
                    .font(GtalkieTheme.voiceFont(size: 16, style: store.settings.fontStyle))
                    .foregroundStyle(GtalkieTheme.ink)
                    .lineSpacing(6)
                    .multilineTextAlignment(.leading)
            }

            Rectangle().fill(GtalkieTheme.hairline).frame(height: 0.5)

            VStack(alignment: .leading, spacing: 6) {
                Text("偏好")
                    .font(GtalkieTheme.uiFont(size: 13, weight: .medium))
                    .foregroundStyle(GtalkieTheme.tertiary)

                Text(profile.preferences)
                    .font(GtalkieTheme.voiceFont(size: 16, style: store.settings.fontStyle))
                    .foregroundStyle(GtalkieTheme.ink)
                    .lineSpacing(6)
                    .multilineTextAlignment(.leading)
            }

            if !activeFocus.isEmpty {
                Rectangle().fill(GtalkieTheme.hairline).frame(height: 0.5)

                VStack(alignment: .leading, spacing: 10) {
                    Text("近期聚焦")
                        .font(GtalkieTheme.uiFont(size: 13, weight: .medium))
                        .foregroundStyle(GtalkieTheme.tertiary)

                    ForEach(Array(activeFocus.enumerated()), id: \.element.id) { idx, item in
                        HStack(alignment: .top, spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.topic)
                                    .font(GtalkieTheme.rowTitleFont(size: 15.5))
                                    .foregroundStyle(GtalkieTheme.ink)
                                if !item.context.isEmpty {
                                    Text(item.context)
                                        .font(GtalkieTheme.uiFont(size: 14))
                                        .foregroundStyle(GtalkieTheme.secondary)
                                        .lineSpacing(4)
                                }
                            }
                            Spacer()
                            Text("\(Int((item.weight * 100).rounded()))%")
                                .font(GtalkieTheme.numFont(size: 17))
                                .foregroundStyle(idx == 0 ? GtalkieTheme.clay : GtalkieTheme.tertiary)
                                .fixedSize()
                        }
                        .padding(.vertical, 6)
                        if idx < activeFocus.count - 1 {
                            Rectangle().fill(GtalkieTheme.hairline).frame(height: 0.5)
                        }
                    }
                }
            }

            if !profile.evolvingViews.isEmpty {
                Rectangle().fill(GtalkieTheme.hairline).frame(height: 0.5)

                VStack(alignment: .leading, spacing: 10) {
                    Text("观点")
                        .font(GtalkieTheme.uiFont(size: 13, weight: .medium))
                        .foregroundStyle(GtalkieTheme.tertiary)

                    ForEach(Array(profile.evolvingViews.enumerated()), id: \.element.id) { idx, view in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(view.domain)
                                .font(GtalkieTheme.rowTitleFont(size: 15))
                                .foregroundStyle(GtalkieTheme.ink)
                            Text(view.stance)
                                .font(GtalkieTheme.uiFont(size: 14.5))
                                .foregroundStyle(GtalkieTheme.secondary)
                                .lineSpacing(4)
                        }
                        .padding(.vertical, 4)
                        if idx < profile.evolvingViews.count - 1 {
                            Rectangle().fill(GtalkieTheme.hairline).frame(height: 0.5)
                        }
                    }
                }
            }

            HStack {
                Button {
                    showRevisionsSheet = true
                } label: {
                    Text("演化历史 · \(store.memory.revisions.count)")
                        .font(GtalkieTheme.uiFont(size: 13.5, weight: .medium))
                        .foregroundStyle(GtalkieTheme.tertiary)
                        .lineLimit(1)
                }
                Spacer()
                if store.memory.isReflecting {
                    ProgressView().scaleEffect(0.75)
                }
            }
        }
    }

    // MARK: - Notebooks

    private var notebooksSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Button { showNewNotebookSheet = true } label: {
                    Text("新建")
                        .font(GtalkieTheme.uiFont(size: 14, weight: .semibold))
                        .foregroundStyle(GtalkieTheme.ctaInk)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background(GtalkieTheme.cta, in: Capsule())
                }

                Button { showFileImporter = true } label: {
                    Text("导入文件")
                        .font(GtalkieTheme.uiFont(size: 14, weight: .medium))
                        .foregroundStyle(GtalkieTheme.ink)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background(GtalkieTheme.surfaceSunk, in: Capsule())
                }

                Spacer()
            }

            if store.memory.isIndexingNotebook {
                HStack(spacing: 8) {
                    ProgressView().scaleEffect(0.8)
                    Text("正在索引…")
                        .font(GtalkieTheme.uiFont(size: 13))
                        .foregroundStyle(GtalkieTheme.tertiary)
                }
            }

            if store.memory.notebooks.isEmpty {
                Text("暂无资料")
                    .font(GtalkieTheme.uiFont(size: 14))
                    .foregroundStyle(GtalkieTheme.tertiary)
                    .padding(.vertical, 8)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(store.memory.notebooks.enumerated()), id: \.element.id) { idx, nb in
                        HStack(alignment: .center, spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(nb.title)
                                        .font(GtalkieTheme.rowTitleFont(size: 15.5))
                                        .foregroundStyle(GtalkieTheme.ink)
                                        .lineLimit(1)
                                    if nb.isDefaultPinned {
                                        Circle()
                                            .fill(GtalkieTheme.clay)
                                            .frame(width: 6, height: 6)
                                    }
                                }
                                Text("\(nb.chunkCount) 段 · \(nb.rawContent.count) 字")
                                    .font(GtalkieTheme.uiFont(size: 12.5).monospacedDigit())
                                    .foregroundStyle(GtalkieTheme.tertiary)
                                    .lineLimit(1)
                            }
                            .contentShape(Rectangle())
                            .onTapGesture { editingNotebook = nb }

                            Spacer()

                            Button {
                                Task { await store.memory.toggleNotebookDefaultPinned(nb) }
                            } label: {
                                Image(systemName: nb.isDefaultPinned ? "pin.fill" : "pin")
                                    .font(.system(size: 14))
                                    .foregroundStyle(nb.isDefaultPinned ? GtalkieTheme.clay : GtalkieTheme.tertiary)
                                    .frame(width: 32, height: 32)
                            }

                            Button {
                                Task { await store.memory.deleteNotebook(nb) }
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 14))
                                    .foregroundStyle(GtalkieTheme.tertiary)
                                    .frame(width: 32, height: 32)
                            }
                        }
                        .padding(.vertical, 12)

                        if idx < store.memory.notebooks.count - 1 {
                            Rectangle().fill(GtalkieTheme.hairline).frame(height: 0.5)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Episodes

    private var episodesSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            if store.memory.episodes.isEmpty {
                Text("暂无对话记忆卡片。")
                    .font(GtalkieTheme.uiFont(size: 14))
                    .foregroundStyle(GtalkieTheme.tertiary)
                    .padding(.vertical, 8)
            } else {
                ForEach(Array(store.memory.episodes.enumerated()), id: \.element.id) { idx, ep in
                    let linkedConv = store.conversations.first(where: { $0.id == ep.conversationId })
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(ep.title)
                                .font(GtalkieTheme.rowTitleFont(size: 15.5))
                                .foregroundStyle(GtalkieTheme.ink)
                                .lineLimit(1)
                            Spacer()
                            Text(ep.createdAt.formatted(.dateTime.month(.twoDigits).day(.twoDigits)))
                                .font(GtalkieTheme.numFont(size: 14))
                                .foregroundStyle(GtalkieTheme.tertiary)
                                .fixedSize()
                            if linkedConv != nil {
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(GtalkieTheme.tertiary)
                            }
                        }

                        Text(ep.summary)
                            .font(GtalkieTheme.uiFont(size: 14))
                            .foregroundStyle(GtalkieTheme.secondary)
                            .lineSpacing(4)
                            .multilineTextAlignment(.leading)

                        if !ep.keywords.isEmpty {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 6) {
                                    ForEach(Array(ep.keywords.enumerated()), id: \.offset) { _, kw in
                                        GtalkieCitationChip(text: kw)
                                    }
                                }
                            }
                        }
                    }
                    .padding(.vertical, 14)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        guard let conv = linkedConv else { return }
                        Task {
                            store.selectedTab = 0
                            await store.selectConversation(conv)
                        }
                    }

                    if idx < store.memory.episodes.count - 1 {
                        Rectangle().fill(GtalkieTheme.hairline).frame(height: 0.5)
                    }
                }
            }
        }
    }

    private func handleFileImport(_ result: Result<[URL], Error>) {
        importError = nil
        switch result {
        case .success(let urls):
            guard !urls.isEmpty else { return }
            Task {
                var errors: [String] = []
                for url in urls {
                    do {
                        let material = try DocumentIngestionService.ingestFile(at: url)
                        try await store.memory.saveIngestedMaterialAsNotebook(
                            material,
                            isDefaultPinned: false,
                            settings: store.settings,
                            quotaTracker: store.quotaTracker
                        )
                    } catch {
                        errors.append(error.localizedDescription)
                    }
                }
                if !errors.isEmpty {
                    importError = errors.joined(separator: "\n")
                }
                activeTab = .notebooks
            }
        case .failure(let err):
            importError = "导入失败：\(err.localizedDescription)"
        }
    }
}

// MARK: - Core Profile Editor Sheet

struct CoreProfileEditorSheet: View {
    @Bindable var store: AppStore
    @Environment(\.dismiss) private var dismiss

    @State private var identity: String = ""
    @State private var preferences: String = ""
    @State private var newFocusTopic: String = ""
    @State private var newFocusContext: String = ""
    @State private var activeFocus: [ActiveFocusItem] = []
    @State private var evolvingViews: [EvolvingViewItem] = []
    @State private var newViewDomain: String = ""
    @State private var newViewStance: String = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("背景") {
                    TextEditor(text: $identity).frame(minHeight: 100)
                }
                Section("偏好") {
                    TextEditor(text: $preferences).frame(minHeight: 100)
                }
                Section("近期聚焦") {
                    ForEach(activeFocus) { item in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.topic).font(.headline)
                            Text(item.context).font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .onDelete { activeFocus.remove(atOffsets: $0) }

                    TextField("新增聚焦", text: $newFocusTopic)
                    TextField("简短说明", text: $newFocusContext)
                    Button("添加") {
                        let t = newFocusTopic.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !t.isEmpty else { return }
                        activeFocus.insert(ActiveFocusItem(
                            id: UUID().uuidString,
                            topic: t,
                            context: newFocusContext.trimmingCharacters(in: .whitespacesAndNewlines),
                            lastMentionedAt: Date(),
                            weight: 1.0
                        ), at: 0)
                        newFocusTopic = ""
                        newFocusContext = ""
                    }
                    .disabled(newFocusTopic.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                Section("观点") {
                    ForEach(evolvingViews) { v in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(v.domain).font(.headline)
                            Text(v.stance).font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .onDelete { evolvingViews.remove(atOffsets: $0) }

                    TextField("领域", text: $newViewDomain)
                    TextField("观点", text: $newViewStance)
                    Button("添加") {
                        let d = newViewDomain.trimmingCharacters(in: .whitespacesAndNewlines)
                        let s = newViewStance.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !d.isEmpty && !s.isEmpty else { return }
                        evolvingViews.insert(EvolvingViewItem(
                            id: UUID().uuidString,
                            domain: d,
                            stance: s,
                            updatedAt: Date(),
                            evolutionNote: "手动记录"
                        ), at: 0)
                        newViewDomain = ""
                        newViewStance = ""
                    }
                    .disabled(newViewDomain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || newViewStance.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .scrollContentBackground(.hidden)
            .background(GtalkieTheme.canvas)
            .navigationTitle("编辑核心档案")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("保存") {
                        var updated = store.memory.coreProfile
                        updated.identity = identity
                        updated.preferences = preferences
                        updated.activeFocus = activeFocus
                        updated.evolvingViews = evolvingViews
                        Task {
                            await store.memory.saveManualProfileEdit(updated)
                            dismiss()
                        }
                    }
                    .fontWeight(.semibold)
                }
            }
            .onAppear {
                let p = store.memory.coreProfile
                identity = p.identity
                preferences = p.preferences
                activeFocus = p.activeFocus
                evolvingViews = p.evolvingViews
            }
        }
    }
}

// MARK: - Memory Revisions Sheet

struct MemoryRevisionsSheet: View {
    @Bindable var store: AppStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ZStack {
                GtalkieTheme.canvas.ignoresSafeArea()
                if store.memory.revisions.isEmpty {
                    ContentUnavailableView("暂无演化历史", systemImage: "clock.arrow.circlepath")
                } else {
                    List {
                        ForEach(store.memory.revisions) { rev in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(rev.summaryNote)
                                    .font(GtalkieTheme.uiFont(size: 15, weight: .medium))
                                    .foregroundStyle(GtalkieTheme.ink)
                                Text(rev.createdAt.formatted(date: .abbreviated, time: .shortened))
                                    .font(GtalkieTheme.uiFont(size: 12))
                                    .foregroundStyle(GtalkieTheme.tertiary)
                                Button("回滚到此版本前") {
                                    Task {
                                        await store.memory.rollback(to: rev)
                                        dismiss()
                                    }
                                }
                                .font(GtalkieTheme.uiFont(size: 13, weight: .medium))
                                .foregroundStyle(GtalkieTheme.clay)
                                .buttonStyle(.plain)
                            }
                            .padding(.vertical, 4)
                            .listRowBackground(GtalkieTheme.canvas)
                            .listRowSeparatorTint(GtalkieTheme.hairline)
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                }
            }
            .navigationTitle("演化历史")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("关闭") { dismiss() } }
            }
        }
    }
}

// MARK: - Notebook Editor Sheet

struct NotebookEditorSheet: View {
    @Bindable var store: AppStore
    let existing: Notebook?
    @Environment(\.dismiss) private var dismiss

    @State private var title: String = ""
    @State private var content: String = ""
    @State private var isDefaultPinned: Bool = false

    var body: some View {
        NavigationStack {
            Form {
                Section("标题") {
                    TextField("笔记标题", text: $title)
                }
                Section {
                    Toggle("新对话默认常驻挂载", isOn: $isDefaultPinned)
                        .tint(GtalkieTheme.clay)
                }
                Section("正文") {
                    TextEditor(text: $content).frame(minHeight: 280)
                }
            }
            .scrollContentBackground(.hidden)
            .background(GtalkieTheme.canvas)
            .navigationTitle(existing == nil ? "新建笔记" : "编辑笔记")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("保存") {
                        Task {
                            await store.memory.saveNotebook(
                                existingId: existing?.id,
                                title: title,
                                content: content,
                                isDefaultPinned: isDefaultPinned,
                                settings: store.settings,
                                quotaTracker: store.quotaTracker
                            )
                            dismiss()
                        }
                    }
                    .fontWeight(.semibold)
                    .disabled(content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear {
                if let existing {
                    title = existing.title
                    content = existing.rawContent
                    isDefaultPinned = existing.isDefaultPinned
                }
            }
        }
    }
}
