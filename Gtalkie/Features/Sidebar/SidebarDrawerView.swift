import SwiftUI

struct SidebarDrawerView: View {
    @Bindable var store: AppStore
    var onClose: () -> Void
    var onOpenSettings: () -> Void

    @State private var isSearching = false
    @State private var searchQuery = ""
    @State private var showPinnedSection = true
    @State private var expandedFolderIds: Set<String> = []

    @State private var showNewFolderAlert = false
    @State private var newFolderName = ""
    @State private var renamingConversation: Conversation?
    @State private var renameDraft = ""

    private var filteredConversations: [Conversation] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return store.conversations }
        return store.conversations.filter { $0.title.localizedCaseInsensitiveContains(q) }
    }

    private var pinnedConversations: [Conversation] {
        filteredConversations.filter(\.isPinned)
    }

    private var recentUnfiledConversations: [Conversation] {
        filteredConversations.filter { !$0.isPinned && $0.folderId == nil }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Top Brand + Search Circle (Calibrated to IMG_3701 / IMG_3703)
            HStack(spacing: 12) {
                if isSearching {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 14))
                            .foregroundStyle(GtalkieTheme.tertiary)
                        TextField("搜索对话", text: $searchQuery)
                            .font(GtalkieTheme.uiFont(size: 15))
                            .foregroundStyle(GtalkieTheme.ink)
                        Button {
                            searchQuery = ""
                            withAnimation(.easeInOut(duration: 0.18)) { isSearching = false }
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 15))
                                .foregroundStyle(GtalkieTheme.tertiary)
                        }
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 40)
                    .background(GtalkieTheme.surface, in: Capsule())
                    .overlay(Capsule().strokeBorder(GtalkieTheme.sidebarBorder, lineWidth: 0.75))
                } else {
                    Text("Gtalkie")
                        .font(GtalkieTheme.brandSerifFont(size: 26))
                        .foregroundStyle(GtalkieTheme.ink)
                        .lineLimit(1)

                    Spacer()

                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) { isSearching = true }
                    } label: {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 17, weight: .regular))
                            .foregroundStyle(GtalkieTheme.ink)
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                            .gtalkieLiquidGlass(in: Circle(), interactive: true, fallbackStroke: GtalkieTheme.sidebarBorder)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 14)
            .padding(.bottom, 16)

            // Scrollable Pinned / Folders / Recent List
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    // Direct shortcut to Memory & Notebooks (always reachable even when tab bar is hidden in active chat)
                    Button {
                        store.selectedTab = 1
                        onClose()
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "books.vertical")
                                .font(.system(size: 15, weight: .regular))
                                .foregroundStyle(store.selectedTab == 1 ? GtalkieTheme.clay : GtalkieTheme.secondary)
                                .frame(width: 20)

                            Text("记忆与资料")
                                .font(GtalkieTheme.uiFont(size: 15.5, weight: store.selectedTab == 1 ? .semibold : .regular))
                                .foregroundStyle(GtalkieTheme.ink)
                                .lineLimit(1)

                            Spacer()

                            if store.memory.pendingDiffs.count > 0 {
                                Text("\(store.memory.pendingDiffs.count)")
                                    .font(GtalkieTheme.uiFont(size: 11.5, weight: .semibold).monospacedDigit())
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 6.5)
                                    .padding(.vertical, 2)
                                    .background(GtalkieTheme.clay, in: Capsule())
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(store.selectedTab == 1 ? GtalkieTheme.surfaceSunk : .clear)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 10)

                    // Pinned Section
                    if !pinnedConversations.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Button {
                                withAnimation(.easeInOut(duration: 0.18)) { showPinnedSection.toggle() }
                            } label: {
                                HStack {
                                    Text("已置顶")
                                        .font(GtalkieTheme.uiFont(size: 13.5, weight: .medium))
                                        .foregroundStyle(GtalkieTheme.tertiary)
                                    Spacer()
                                    Image(systemName: showPinnedSection ? "chevron.up" : "chevron.down")
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(GtalkieTheme.tertiary)
                                }
                                .padding(.horizontal, 20)
                                .padding(.vertical, 4)
                            }
                            .buttonStyle(.plain)

                            if showPinnedSection {
                                ForEach(pinnedConversations) { conv in
                                    conversationRow(conv)
                                }
                            }
                        }
                    }

                    // Folders Section
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("文件夹")
                                .font(GtalkieTheme.uiFont(size: 13.5, weight: .medium))
                                .foregroundStyle(GtalkieTheme.tertiary)
                            Spacer()
                            Button {
                                newFolderName = ""
                                showNewFolderAlert = true
                            } label: {
                                Image(systemName: "folder.badge.plus")
                                    .font(.system(size: 14))
                                    .foregroundStyle(GtalkieTheme.tertiary)
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 4)

                        if store.folders.isEmpty {
                            Button {
                                newFolderName = ""
                                showNewFolderAlert = true
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "plus")
                                        .font(.system(size: 14))
                                        .foregroundStyle(GtalkieTheme.tertiary)
                                        .frame(width: 22)
                                    Text("新建文件夹")
                                        .font(GtalkieTheme.uiFont(size: 14.5))
                                        .foregroundStyle(GtalkieTheme.tertiary)
                                        .lineLimit(1)
                                    Spacer()
                                }
                                .padding(.horizontal, 20)
                                .padding(.vertical, 9)
                            }
                            .buttonStyle(.plain)
                        } else {
                            ForEach(store.folders) { folder in
                                let items = filteredConversations.filter { !$0.isPinned && $0.folderId == folder.id }
                                let isExpanded = expandedFolderIds.contains(folder.id)

                                VStack(alignment: .leading, spacing: 2) {
                                    Button {
                                        withAnimation(.easeInOut(duration: 0.16)) {
                                            if isExpanded { expandedFolderIds.remove(folder.id) }
                                            else { expandedFolderIds.insert(folder.id) }
                                        }
                                    } label: {
                                        HStack(spacing: 12) {
                                            Image(systemName: isExpanded ? "folder.fill" : "folder")
                                                .font(.system(size: 15))
                                                .foregroundStyle(GtalkieTheme.secondary)
                                                .frame(width: 22)
                                            Text(folder.name)
                                                .font(GtalkieTheme.uiFont(size: 15.5, weight: .medium))
                                                .foregroundStyle(GtalkieTheme.ink)
                                                .lineLimit(1)
                                            Spacer()
                                            Text("\(items.count)")
                                                .font(GtalkieTheme.uiFont(size: 12.5).monospacedDigit())
                                                .foregroundStyle(GtalkieTheme.tertiary)
                                        }
                                        .padding(.horizontal, 20)
                                        .padding(.vertical, 10)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .contextMenu {
                                        Button(role: .destructive) {
                                            Task { await store.deleteFolder(folder) }
                                        } label: {
                                            Label("删除文件夹", systemImage: "trash")
                                        }
                                    }

                                    if isExpanded {
                                        ForEach(items) { conv in
                                            conversationRow(conv, indented: true)
                                        }
                                    }
                                }
                            }
                        }
                    }

                    // Recent Section
                    VStack(alignment: .leading, spacing: 6) {
                        Text("最近")
                            .font(GtalkieTheme.uiFont(size: 13.5, weight: .medium))
                            .foregroundStyle(GtalkieTheme.tertiary)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 4)

                        if recentUnfiledConversations.isEmpty {
                            Text("暂无对话记录")
                                .font(GtalkieTheme.uiFont(size: 14))
                                .foregroundStyle(GtalkieTheme.tertiary)
                                .padding(.horizontal, 20)
                                .padding(.vertical, 8)
                        } else {
                            ForEach(recentUnfiledConversations) { conv in
                                conversationRow(conv)
                            }
                        }
                    }
                }
                .padding(.bottom, 24)
            }

            // Bottom Footer: Left Avatar Circle (Opens Settings Sheet) + Right '+ 新建对话' Pill
            HStack(spacing: 12) {
                Button {
                    onOpenSettings()
                } label: {
                    Image(systemName: "person")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(GtalkieTheme.ink)
                        .frame(width: 46, height: 46)
                        .contentShape(Circle())
                        .gtalkieLiquidGlass(in: Circle(), interactive: true, fallbackStroke: GtalkieTheme.sidebarBorder)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("设置")

                Spacer()

                Button {
                    Task {
                        store.selectedTab = 0
                        await store.startNewConversation()
                        onClose()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "plus")
                            .font(.system(size: 14, weight: .semibold))
                        Text("新建对话")
                            .font(GtalkieTheme.uiFont(size: 15, weight: .semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .foregroundStyle(GtalkieTheme.ctaInk)
                    .padding(.horizontal, 20)
                    .frame(height: 46)
                    .background(GtalkieTheme.cta, in: Capsule())
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 14)
            .background(
                LinearGradient(
                    colors: [GtalkieTheme.sidebarBg.opacity(0), GtalkieTheme.sidebarBg],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
        }
        .frame(maxHeight: .infinity)
        .background(GtalkieTheme.sidebarBg.ignoresSafeArea())
        .onChange(of: store.isSidebarOpen) { _, isOpen in
            if !isOpen {
                isSearching = false
                searchQuery = ""
            }
        }
        .alert("新建文件夹", isPresented: $showNewFolderAlert) {
            TextField("文件夹名称", text: $newFolderName)
            Button("取消", role: .cancel) {}
            Button("创建") {
                let name = newFolderName
                Task {
                    if let newId = await store.createFolder(name: name) {
                        expandedFolderIds.insert(newId)
                    }
                }
            }
        }
        .alert("重命名对话", isPresented: Binding(
            get: { renamingConversation != nil },
            set: { if !$0 { renamingConversation = nil } }
        )) {
            TextField("对话标题", text: $renameDraft)
            Button("取消", role: .cancel) { renamingConversation = nil }
            Button("保存") {
                if let conv = renamingConversation {
                    let title = renameDraft
                    Task { await store.renameConversation(conv, title: title) }
                }
                renamingConversation = nil
            }
        }
    }

    private func conversationRow(_ conv: Conversation, indented: Bool = false) -> some View {
        let isSelected = store.selectedTab == 0 && store.currentConversation?.id == conv.id && !store.messages.isEmpty
        return Button {
            Task {
                store.selectedTab = 0
                await store.selectConversation(conv)
                onClose()
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "bubble.left")
                    .font(.system(size: 15, weight: .regular))
                    .foregroundStyle(GtalkieTheme.secondary)
                    .frame(width: 22)

                Text(conv.title)
                    .font(GtalkieTheme.uiFont(size: 15.5, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(GtalkieTheme.ink)
                    .lineLimit(1)
                    .multilineTextAlignment(.leading)

                Spacer(minLength: 4)
            }
            .padding(.leading, indented ? 36 : 20)
            .padding(.trailing, 16)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(isSelected ? GtalkieTheme.sidebarActive : .clear)
                    .padding(.horizontal, 10)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                Task { await store.togglePinConversation(conv) }
            } label: {
                Label(conv.isPinned ? "取消置顶" : "置顶对话", systemImage: conv.isPinned ? "pin.slash" : "pin")
            }

            if !store.folders.isEmpty {
                Menu {
                    Button {
                        Task { await store.moveConversation(conv, toFolderId: nil) }
                    } label: {
                        Label("移出文件夹", systemImage: "tray")
                    }
                    ForEach(store.folders) { f in
                        Button {
                            expandedFolderIds.insert(f.id)
                            Task { await store.moveConversation(conv, toFolderId: f.id) }
                        } label: {
                            Label(f.name, systemImage: "folder")
                        }
                    }
                } label: {
                    Label("移入文件夹", systemImage: "folder")
                }
            }

            Button {
                renameDraft = conv.title
                renamingConversation = conv
            } label: {
                Label("重命名", systemImage: "pencil")
            }

            Divider()

            Button(role: .destructive) {
                Task { await store.deleteConversation(conv) }
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }
}
