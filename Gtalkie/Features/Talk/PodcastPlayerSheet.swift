import SwiftUI

struct PodcastPlayerSheet: View {
    @Bindable var store: AppStore
    @Environment(\.dismiss) private var dismiss

    @State private var isScrubbing = false
    @State private var scrubTime: Double = 0
    @State private var showChapters = false

    private let speedOptions: [Float] = [0.8, 1.0, 1.2, 1.4, 1.6, 1.8, 2.0]

    private var activeChunkText: String {
        if let ch = store.player.chunks.first(where: { $0.chunkIndex == store.player.currentChunkIndex }) {
            return ch.text
        }
        return store.player.isWaitingForFirstAudio ? "思考中…" : "准备播放"
    }

    var body: some View {
        NavigationStack {
            ZStack {
                GtalkieTheme.canvas.ignoresSafeArea()

                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("\(store.player.activeVoiceName) · \(store.settings.deliveryStyle.displayName)")
                                    .font(GtalkieTheme.uiFont(size: 13))
                                    .foregroundStyle(GtalkieTheme.tertiary)
                                    .lineLimit(1)
                                Spacer()
                                Text("\(store.player.chunks.count)/\(max(1, store.player.totalExpectedChunks)) 段")
                                    .font(GtalkieTheme.uiFont(size: 12.5).monospacedDigit())
                                    .foregroundStyle(GtalkieTheme.tertiary)
                                    .fixedSize()
                            }

                            Text(store.player.activeTitle)
                                .font(GtalkieTheme.titleFont(size: 23, style: store.settings.fontStyle))
                                .foregroundStyle(GtalkieTheme.ink)
                                .lineSpacing(4)
                        }
                        .padding(.top, 4)

                        if let err = store.player.lastError {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(err)
                                    .font(GtalkieTheme.uiFont(size: 12.5))
                                    .foregroundStyle(GtalkieTheme.errorRed)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                if store.player.hasFailedChunks {
                                    Button("重试失败段落") {
                                        store.player.retryFailedSynthesis()
                                    }
                                    .font(GtalkieTheme.uiFont(size: 13, weight: .semibold))
                                    .foregroundStyle(GtalkieTheme.clay)
                                }
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(GtalkieTheme.surfaceSunk, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }

                        let fullDuration = max(store.player.virtualTotalDuration, store.player.totalDuration)
                        GtalkieArtifactCard(padding: 18) {
                            VStack(alignment: .leading, spacing: 14) {
                                HStack {
                                    Text("第 \(store.player.currentChunkIndex + 1) 段")
                                        .font(GtalkieTheme.uiFont(size: 12.5))
                                        .foregroundStyle(GtalkieTheme.tertiary)
                                    Spacer()
                                    Text(formatTime(fullDuration))
                                        .font(GtalkieTheme.numFont(size: 16))
                                        .foregroundStyle(GtalkieTheme.ink)
                                }

                                Text(activeChunkText)
                                    .font(GtalkieTheme.voiceFont(size: 16.0, style: store.settings.fontStyle))
                                    .foregroundStyle(GtalkieTheme.ink)
                                    .lineSpacing(6.5)

                                VStack(spacing: 4) {
                                    Slider(
                                        value: Binding(
                                            get: { isScrubbing ? scrubTime : store.player.currentTime },
                                            set: { newVal in
                                                isScrubbing = true
                                                scrubTime = newVal
                                                store.player.previewScrub(to: newVal)
                                            }
                                        ),
                                        in: 0...max(1, fullDuration),
                                        onEditingChanged: { editing in
                                            if editing {
                                                scrubTime = store.player.currentTime
                                                isScrubbing = true
                                            } else if isScrubbing {
                                                isScrubbing = false
                                                store.player.seek(to: scrubTime)
                                            }
                                        }
                                    )
                                    .tint(GtalkieTheme.clay)
                                    .disabled(fullDuration <= 0)

                                    HStack {
                                        Text(formatTime(isScrubbing ? scrubTime : store.player.currentTime))
                                        Spacer()
                                        Text("-\(formatTime(max(0, fullDuration - (isScrubbing ? scrubTime : store.player.currentTime))))")
                                    }
                                    .font(GtalkieTheme.uiFont(size: 12).monospacedDigit())
                                    .foregroundStyle(GtalkieTheme.tertiary)
                                }
                            }
                        }

                        HStack(spacing: 42) {
                            Spacer()
                            Button {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                store.player.skip(by: -15)
                            } label: {
                                Image(systemName: "gobackward.15")
                                    .font(.system(size: 26))
                                    .foregroundStyle(GtalkieTheme.ink)
                                    .frame(width: 52, height: 52)
                            }

                            Button {
                                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                                store.player.togglePlayPause()
                            } label: {
                                ZStack {
                                    Circle()
                                        .fill(GtalkieTheme.cta)
                                        .frame(width: 70, height: 70)
                                    Image(systemName: store.player.isEffectivelyPlaying ? "pause.fill" : "play.fill")
                                        .font(.system(size: 25, weight: .semibold))
                                        .foregroundStyle(GtalkieTheme.ctaInk)
                                        .offset(x: store.player.isEffectivelyPlaying ? 0 : 2)
                                }
                            }
                            .disabled(store.player.chunks.isEmpty && !store.player.isWaitingForFirstAudio)

                            Button {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                store.player.skip(by: 15)
                            } label: {
                                Image(systemName: "goforward.15")
                                    .font(.system(size: 26))
                                    .foregroundStyle(GtalkieTheme.ink)
                                    .frame(width: 52, height: 52)
                            }
                            Spacer()
                        }

                        // Speed Selector
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(speedOptions, id: \.self) { rate in
                                    let selected = abs(store.player.playbackRate - rate) < 0.05
                                    Button {
                                        store.updateSettings { $0.playbackRate = rate }
                                    } label: {
                                        Text(String(format: "%.1f×", rate))
                                            .font(GtalkieTheme.uiFont(size: 14, weight: selected ? .semibold : .regular).monospacedDigit())
                                            .foregroundStyle(selected ? GtalkieTheme.ink : GtalkieTheme.tertiary)
                                            .lineLimit(1)
                                            .fixedSize()
                                            .padding(.horizontal, 13)
                                            .padding(.vertical, 7)
                                            .background(Capsule().fill(selected ? GtalkieTheme.surfaceSunk : .clear))
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }

                        // Chapters
                        if !store.player.chunks.isEmpty {
                            VStack(alignment: .leading, spacing: 0) {
                                Button {
                                    withAnimation(.easeInOut(duration: 0.2)) { showChapters.toggle() }
                                } label: {
                                    HStack {
                                        Text("段落目录")
                                            .font(GtalkieTheme.rowTitleFont(size: 15))
                                            .foregroundStyle(GtalkieTheme.ink)
                                        Spacer()
                                        Image(systemName: showChapters ? "chevron.up" : "chevron.down")
                                            .font(.system(size: 12))
                                            .foregroundStyle(GtalkieTheme.tertiary)
                                    }
                                    .padding(.vertical, 12)
                                }
                                .buttonStyle(.plain)

                                Rectangle().fill(GtalkieTheme.hairline).frame(height: 0.5)

                                if showChapters {
                                    ForEach(store.player.chunks) { ch in
                                        let active = ch.chunkIndex == store.player.currentChunkIndex
                                        Button {
                                            store.player.jumpToChunk(index: ch.chunkIndex)
                                        } label: {
                                            HStack(alignment: .top, spacing: 12) {
                                                Text(String(format: "%02d", ch.chunkIndex + 1))
                                                    .font(GtalkieTheme.numFont(size: 14))
                                                    .foregroundStyle(active ? GtalkieTheme.clay : GtalkieTheme.tertiary)
                                                    .frame(width: 24, alignment: .leading)

                                                Text(ch.text)
                                                    .font(GtalkieTheme.voiceFont(size: 14.5, style: store.settings.fontStyle))
                                                    .foregroundStyle(active ? GtalkieTheme.ink : GtalkieTheme.secondary)
                                                    .lineLimit(2)
                                                    .multilineTextAlignment(.leading)

                                                Spacer()
                                                Text(formatTime(ch.duration))
                                                    .font(GtalkieTheme.numFont(size: 13.5))
                                                    .foregroundStyle(GtalkieTheme.tertiary)
                                                    .fixedSize()
                                            }
                                            .padding(.vertical, 12)
                                        }
                                        .buttonStyle(.plain)
                                        Rectangle().fill(GtalkieTheme.hairline).frame(height: 0.5)
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 20)
                }
            }
            // Tap-to-Speak Follow-Up pinned cleanly at bottom
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 0) {
                    Rectangle().fill(GtalkieTheme.hairline).frame(height: 0.5)
                    HStack(spacing: 10) {
                        if store.recorder.isRecording {
                            Button {
                                store.cancelTapToSpeak()
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(GtalkieTheme.secondary)
                                    .frame(width: 40, height: 40)
                                    .background(GtalkieTheme.surfaceSunk, in: Circle())
                            }

                            Text(store.recorder.liveTranscript.isEmpty
                                 ? String(format: "正在倾听 %.1fs", store.recorder.duration)
                                 : store.recorder.liveTranscript)
                                .font(GtalkieTheme.uiFont(size: 14.5))
                                .foregroundStyle(GtalkieTheme.ink)
                                .lineLimit(2)
                                .frame(maxWidth: .infinity, alignment: .leading)

                            Button {
                                let ctx = activeChunkText
                                store.selectedTab = 0
                                store.finishTapToSpeak(interruptContextParagraph: ctx)
                                dismiss()
                            } label: {
                                Image(systemName: "stop.fill")
                                    .font(.system(size: 13))
                                    .foregroundStyle(.white)
                                    .frame(width: 40, height: 40)
                                    .background(GtalkieTheme.clay, in: Circle())
                            }
                        } else {
                            Button {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                Task { await store.beginTapToSpeak() }
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "mic")
                                        .font(.system(size: 15))
                                    Text("追问")
                                        .font(GtalkieTheme.uiFont(size: 14.5, weight: .medium))
                                        .lineLimit(1)
                                }
                                .foregroundStyle(GtalkieTheme.ink)
                                .frame(maxWidth: .infinity)
                                .frame(height: 46)
                                .contentShape(Capsule())
                                .gtalkieLiquidGlass(in: Capsule(), interactive: true)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                    .background(GtalkieTheme.canvas)
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if let activeId = store.player.activeMessageId,
                       let msg = store.messages.first(where: { $0.id == activeId }) {
                        Button {
                            Task {
                                await store.player.loadAndPlayMessage(
                                    message: msg,
                                    conversationTitle: store.currentConversation?.title ?? "Gtalkie",
                                    settings: store.settings,
                                    quotaTracker: store.quotaTracker,
                                    forceResynthesize: true
                                )
                            }
                        } label: {
                            Text("重合成")
                                .font(GtalkieTheme.uiFont(size: 14))
                                .foregroundStyle(GtalkieTheme.secondary)
                        }
                        .accessibilityLabel("重新合成语音")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("收起") { dismiss() }
                        .foregroundStyle(GtalkieTheme.secondary)
                }
            }
        }
    }
}
