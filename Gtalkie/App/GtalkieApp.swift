import SwiftUI

@main
struct GtalkieApp: App {
    @State private var store = AppStore()

    init() {
        GtalkieTheme.registerBundledFonts()
    }

    var body: some Scene {
        WindowGroup {
            RootShellView(store: store)
                .tint(GtalkieTheme.ink)
                .task {
                    await store.bootstrap()
                }
        }
    }
}

struct RootShellView: View {
    private enum SidebarDragLock {
        case undecided
        case active
        case ignored
    }

    @Bindable var store: AppStore
    @Environment(\.scenePhase) private var scenePhase
    @State private var dragOffset: CGFloat = 0
    @State private var dragLock: SidebarDragLock = .undecided

    var body: some View {
        GeometryReader { geo in
            let drawerWidth = min(geo.size.width * 0.82, 330)
            let progress = sidebarProgress(drawerWidth: drawerWidth)

            ZStack(alignment: .leading) {
                // Full-bleed sidebar background behind the sliding main card (exact Claude IMG_3703 style)
                GtalkieTheme.sidebarBg.ignoresSafeArea()

                // Sidebar Drawer sitting cleanly underneath on the left
                SidebarDrawerView(
                    store: store,
                    onClose: { closeSidebar() },
                    onOpenSettings: {
                        closeSidebar()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.20) {
                            store.showSettingsSheet = true
                        }
                    }
                )
                .frame(width: drawerWidth)
                .opacity(0.6 + 0.4 * progress)
                .offset(x: -24 * (1 - progress))

                // Main Content slides right as a crisp bright rounded card (NO muddy gray scrim!)
                ZStack {
                    TabView(selection: $store.selectedTab) {
                        TalkView(
                            store: store,
                            onOpenSidebar: { openSidebar() },
                            onOpenSettings: { store.showSettingsSheet = true }
                        )
                        .tabItem {
                            Label("对话", systemImage: "bubble.left")
                        }
                        .tag(0)

                        MemoryView(
                            store: store,
                            onOpenSidebar: { openSidebar() },
                            onOpenSettings: { store.showSettingsSheet = true }
                        )
                        .toolbar(.visible, for: .tabBar)
                        .tabItem {
                            Label("记忆与资料", systemImage: "books.vertical")
                        }
                        .badge(store.memory.pendingDiffs.count)
                        .tag(1)
                    }
                    .allowsHitTesting(!store.isSidebarOpen)

                    // Transparent tap-catcher on the pushed-aside card to glide back smoothly
                    if store.isSidebarOpen {
                        Color.clear
                            .contentShape(Rectangle())
                            .onTapGesture { closeSidebar() }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: progress > 0.001 ? progress * 42 : 0, style: .continuous))
                .overlay {
                    if progress > 0.001 {
                        RoundedRectangle(cornerRadius: progress * 42, style: .continuous)
                            .strokeBorder(GtalkieTheme.sidebarBorder.opacity(progress), lineWidth: 0.75)
                    }
                }
                .shadow(
                    color: progress > 0.001 ? Color.black.opacity(0.10 * progress) : .clear,
                    radius: progress > 0.001 ? 20 : 0,
                    x: progress > 0.001 ? -6 : 0,
                    y: 0
                )
                .offset(x: progress * drawerWidth)
                .ignoresSafeArea()
            }
            .simultaneousGesture(
                DragGesture(minimumDistance: 16, coordinateSpace: .local)
                    .onChanged { value in
                        let dx = value.translation.width
                        let dy = value.translation.height

                        if dragLock == .undecided {
                            if !store.isSidebarOpen {
                                // Only open from a strict left-edge horizontal rightward swipe (<= 28pt edge hot zone)
                                if value.startLocation.x <= 28 && dx > 12 && dx > abs(dy) * 1.8 {
                                    dragLock = .active
                                } else if abs(dy) > 10 || abs(dx) > 12 {
                                    dragLock = .ignored
                                }
                            } else {
                                // When open, allow horizontal leftward swipe anywhere to dismiss
                                if dx < -10 && abs(dx) > abs(dy) * 1.5 {
                                    dragLock = .active
                                } else if abs(dy) > 12 || dx > 12 {
                                    dragLock = .ignored
                                }
                            }
                        }

                        guard dragLock == .active else { return }

                        if !store.isSidebarOpen {
                            dragOffset = max(0, min(drawerWidth, dx))
                        } else {
                            dragOffset = min(0, max(-drawerWidth, dx))
                        }
                    }
                    .onEnded { value in
                        let wasActive = (dragLock == .active)
                        dragLock = .undecided
                        guard wasActive else {
                            if dragOffset != 0 {
                                withAnimation(.spring(response: 0.25, dampingFraction: 0.90)) {
                                    dragOffset = 0
                                }
                            }
                            return
                        }

                        if !store.isSidebarOpen {
                            if dragOffset > drawerWidth * 0.32 || (dragOffset > 28 && value.predictedEndTranslation.width > drawerWidth * 0.50) {
                                openSidebar()
                            } else {
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                                    dragOffset = 0
                                }
                            }
                        } else {
                            if dragOffset < -drawerWidth * 0.25 || (dragOffset < -24 && value.predictedEndTranslation.width < -drawerWidth * 0.45) {
                                closeSidebar()
                            } else {
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                                    dragOffset = 0
                                }
                            }
                        }
                    }
            )
        }
        .onChange(of: scenePhase) { _, newPhase in
            store.handleScenePhaseChange(newPhase)
        }
        // Cancel invisible background mic recording if user switches tabs or opens sidebar
        .onChange(of: store.selectedTab) { _, _ in
            if store.recorder.isRecording {
                store.cancelTapToSpeak()
            }
        }
        .onChange(of: store.isSidebarOpen) { _, open in
            if open {
                dismissKeyboard()
                if store.recorder.isRecording {
                    store.cancelTapToSpeak()
                }
            } else {
                dismissKeyboard()
            }
        }
        .sheet(isPresented: $store.showSettingsSheet) {
            SettingsSheetView(store: store)
        }
        .sheet(isPresented: $store.showPodcastPlayerSheet) {
            PodcastPlayerSheet(store: store)
                .presentationDragIndicator(.visible)
        }
    }

    private func sidebarProgress(drawerWidth: CGFloat) -> CGFloat {
        if store.isSidebarOpen {
            return max(0, min(1, 1 + dragOffset / drawerWidth))
        } else {
            return max(0, min(1, dragOffset / drawerWidth))
        }
    }

    private func openSidebar() {
        withAnimation(.spring(response: 0.30, dampingFraction: 0.88)) {
            store.isSidebarOpen = true
            dragOffset = 0
        }
    }

    private func closeSidebar() {
        withAnimation(.spring(response: 0.28, dampingFraction: 0.90)) {
            store.isSidebarOpen = false
            dragOffset = 0
        }
    }

    private func dismissKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
}
