import SwiftUI
import UIKit

// MARK: - Unified iOS 26/27 Native Liquid Glass Surface (with iOS 18–25 Material Fallback)

extension View {
    @ViewBuilder
    func gtalkieLiquidGlass<S: InsettableShape>(
        in shape: S,
        interactive: Bool = false,
        fallbackStroke: Color = GtalkieTheme.hairline
    ) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
        } else {
            self
                .background(.regularMaterial, in: shape)
                .overlay(shape.strokeBorder(fallbackStroke, lineWidth: 0.6))
        }
    }
}

struct GtalkieGlassGroup<Content: View>: View {
    var spacing: CGFloat = 12
    @ViewBuilder var content: () -> Content

    var body: some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content()
            }
        } else {
            content()
        }
    }
}

/// Tiny, quiet three-body orbital terracotta dots (Claude-inspired micro-motion while thinking/polishing).
/// Pauses automatically when app is inactive/backgrounded and caps at 30fps to save GPU energy on 120Hz displays.
struct GtalkieThreeBodyDots: View {
    var dotSize: CGFloat = 4.5
    var color: Color = GtalkieTheme.clay
    var speed: Double = 1.55
    var isPaused: Bool = false

    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        let paused = isPaused || scenePhase != .active
        let interval = ProcessInfo.processInfo.isLowPowerModeEnabled ? (1.0 / 15.0) : (1.0 / 30.0)

        TimelineView(.animation(minimumInterval: interval, paused: paused)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate * speed
            Canvas { ctx, size in
                let cx = size.width * 0.5
                let cy = size.height * 0.5
                let rx = (size.width - dotSize) * 0.38
                let ry = (size.height - dotSize) * 0.34

                // Sort back-to-front by pseudo-depth for soft 3D orbital weave
                let items: [(Double, CGPoint, CGFloat, Double)] = (0..<3).map { i in
                    let phase = t + Double(i) * (2.0 * .pi / 3.0)
                    let x = cx + CGFloat(cos(phase)) * rx
                    let y = cy + CGFloat(sin(phase * 2.0) * 0.52 + sin(phase) * 0.48) * ry
                    let depth = (sin(phase) + 1.0) * 0.5 // 0...1
                    let radius = dotSize * CGFloat(0.38 + 0.14 * depth)
                    let alpha = 0.45 + 0.55 * depth
                    return (depth, CGPoint(x: x, y: y), radius, alpha)
                }.sorted { $0.0 < $1.0 }

                for (_, pt, r, alpha) in items {
                    let rect = CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2)
                    ctx.opacity = alpha
                    ctx.fill(Path(ellipseIn: rect), with: .color(color))
                }
            }
        }
        .frame(width: dotSize * 5.2, height: dotSize * 3.4)
        .accessibilityHidden(true)
    }
}

/// Auto-growing multiline UITextView that expands up to `maxHeight` and scrolls internally beyond it.
struct GtalkieAutoGrowingTextView: UIViewRepresentable {
    @Binding var text: String
    @Binding var isFocused: Bool
    var placeholder: String = "输入或说话"
    var minHeight: CGFloat = 36
    var maxHeight: CGFloat = 154

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.delegate = context.coordinator
        tv.backgroundColor = .clear
        tv.font = GtalkieTheme.sansUIFont(size: 16, weight: .regular)
        tv.textColor = UIColor(GtalkieTheme.ink)
        tv.tintColor = UIColor(GtalkieTheme.clay)
        tv.textContainerInset = UIEdgeInsets(top: 6, left: 2, bottom: 4, right: 2)
        tv.textContainer.lineFragmentPadding = 0
        tv.isScrollEnabled = false
        tv.showsVerticalScrollIndicator = true
        tv.alwaysBounceVertical = false
        tv.keyboardDismissMode = .interactive
        tv.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let placeholderLabel = UILabel()
        placeholderLabel.text = placeholder
        placeholderLabel.font = tv.font
        placeholderLabel.textColor = UIColor(GtalkieTheme.tertiary)
        placeholderLabel.translatesAutoresizingMaskIntoConstraints = false
        placeholderLabel.isUserInteractionEnabled = false
        tv.addSubview(placeholderLabel)
        NSLayoutConstraint.activate([
            placeholderLabel.leadingAnchor.constraint(equalTo: tv.leadingAnchor, constant: 2),
            placeholderLabel.topAnchor.constraint(equalTo: tv.topAnchor, constant: 6),
            placeholderLabel.trailingAnchor.constraint(lessThanOrEqualTo: tv.trailingAnchor, constant: -2)
        ])
        context.coordinator.placeholderLabel = placeholderLabel
        placeholderLabel.isHidden = !text.isEmpty
        return tv
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        context.coordinator.parent = self
        uiView.textColor = UIColor(GtalkieTheme.ink)
        context.coordinator.placeholderLabel?.textColor = UIColor(GtalkieTheme.tertiary)
        context.coordinator.placeholderLabel?.text = placeholder

        // Never overwrite while Chinese/IME marked text composition is active
        if uiView.markedTextRange == nil && uiView.text != text {
            uiView.text = text
            uiView.invalidateIntrinsicContentSize()
        }
        context.coordinator.placeholderLabel?.isHidden = !uiView.text.isEmpty

        if isFocused && !uiView.isFirstResponder {
            DispatchQueue.main.async {
                uiView.becomeFirstResponder()
                let end = uiView.endOfDocument
                uiView.selectedTextRange = uiView.textRange(from: end, to: end)
            }
        } else if !isFocused && uiView.isFirstResponder {
            DispatchQueue.main.async {
                uiView.resignFirstResponder()
            }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        let width = max(40, proposal.width ?? uiView.bounds.width)
        let fitting = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        let shouldScroll = fitting.height > maxHeight + 1
        if uiView.isScrollEnabled != shouldScroll {
            uiView.isScrollEnabled = shouldScroll
        }
        let clamped = min(max(minHeight, ceil(fitting.height)), maxHeight)
        return CGSize(width: width, height: clamped)
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: GtalkieAutoGrowingTextView
        weak var placeholderLabel: UILabel?

        init(_ parent: GtalkieAutoGrowingTextView) {
            self.parent = parent
        }

        func textViewDidChange(_ textView: UITextView) {
            placeholderLabel?.isHidden = !textView.text.isEmpty
            if parent.text != textView.text {
                parent.text = textView.text
            }
            textView.invalidateIntrinsicContentSize()
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            if !parent.isFocused {
                DispatchQueue.main.async {
                    self.parent.isFocused = true
                }
            }
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            if parent.isFocused {
                DispatchQueue.main.async {
                    self.parent.isFocused = false
                }
            }
        }
    }
}

/// Draft 3 · Harmonic Threads: 9 fine woven warm-terracotta silk strings with transparent background.
/// Automatically pauses when backgrounded, covered by sheets/sidebar, or on another tab; capped at 30fps (15fps in Low Power Mode).
struct GtalkieHarmonicWaveform: View {
    var voiceLevel: CGFloat = 0
    var isPaused: Bool = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase

    private let threadCount = 9
    private let sampleSteps = 64

    var body: some View {
        let paused = isPaused || scenePhase != .active
        let interval = ProcessInfo.processInfo.isLowPowerModeEnabled ? (1.0 / 15.0) : (1.0 / 30.0)

        TimelineView(.animation(minimumInterval: interval, paused: paused)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            let isDark = (colorScheme == .dark)
            let boost = 1.0 + min(1.0, max(0.0, Double(voiceLevel))) * 0.42

            Canvas { ctx, size in
                let w = size.width
                let h = size.height
                guard w > 10, h > 10 else { return }

                let cy = h * 0.52
                let padX = w * 0.04
                let span = w - padX * 2

                for k in 0..<threadCount {
                    let frac = Double(k) / Double(threadCount - 1) // 0...1
                    let centered = abs(frac - 0.5) * 2.0            // 0 at center, 1 at outer
                    let alpha = (isDark ? 0.86 : 0.78) * (1.0 - centered * 0.58)

                    let r = (217.0 + (1.0 - frac) * 28.0) / 255.0
                    let g = (108.0 + frac * 48.0) / 255.0
                    let b = (78.0 + frac * 34.0) / 255.0

                    let spread = 0.36 + centered * 0.14
                    let phaseShift = Double(k) * 0.42
                    let ampScale = (0.36 - centered * 0.085) * boost

                    var path = Path()
                    for i in 0...sampleSteps {
                        let u = Double(i) / Double(sampleSteps)
                        let x = padX + CGFloat(u) * span

                        let d = (u - 0.5) * 2.0
                        let envelope = exp(-(d * d) / spread) * pow(sin(u * .pi), 1.35)
                        let wave = sin(u * .pi * 3.2 + t * 0.85 + phaseShift) * 0.62
                            + sin(u * .pi * 5.6 - t * 0.62 + phaseShift * 1.4) * 0.38
                        let y = cy + CGFloat(wave * envelope * ampScale) * h

                        if i == 0 {
                            path.move(to: CGPoint(x: x, y: y))
                        } else {
                            path.addLine(to: CGPoint(x: x, y: y))
                        }
                    }

                    let lineWidth = max(0.75, CGFloat(1.45 - centered * 0.58))
                    ctx.stroke(
                        path,
                        with: .color(Color(red: r, green: g, blue: b, opacity: alpha)),
                        style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round)
                    )
                }
            }
        }
        .accessibilityHidden(true)
    }
}

/// Original Gtalkie acoustic pulse mark (5 fine editorial vertical bars, never Claude's logo).
struct GtalkieAcousticMark: View {
    var size: CGFloat = 16
    var color: Color = GtalkieTheme.clay

    private let ratios: [CGFloat] = [0.36, 0.72, 1.0, 0.62, 0.42]

    var body: some View {
        HStack(alignment: .center, spacing: size * 0.12) {
            ForEach(Array(ratios.enumerated()), id: \.offset) { _, r in
                Capsule(style: .continuous)
                    .fill(color)
                    .frame(width: max(1.6, size * 0.12), height: size * r)
            }
        }
        .frame(height: size)
        .accessibilityHidden(true)
    }
}

/// Editorial top kicker (replaces generic iOS navigation bars).
struct GtalkieKickerBar<Trailing: View>: View {
    let label: String
    var showMark: Bool = true
    @ViewBuilder var trailing: () -> Trailing

    init(_ label: String = "Gtalkie", showMark: Bool = true, @ViewBuilder trailing: @escaping () -> Trailing = { EmptyView() }) {
        self.label = label
        self.showMark = showMark
        self.trailing = trailing
    }

    var body: some View {
        HStack(spacing: 7) {
            if showMark {
                GtalkieAcousticMark(size: 13)
            }
            Text(label)
                .font(GtalkieTheme.uiFont(size: 13, weight: .regular))
                .foregroundStyle(GtalkieTheme.tertiary)
            Spacer()
            trailing()
        }
    }
}

/// White artifact card: r18, 0.75pt hairline, zero drop shadow.
struct GtalkieArtifactCard<Content: View>: View {
    var padding: CGFloat = 16
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(GtalkieTheme.surface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(GtalkieTheme.hairline, lineWidth: 0.75)
            )
    }
}

/// Text-only segment control: active = sunk surface capsule + ink semibold, inactive = tertiary regular, no stroke.
struct GtalkieSegmentControl<Item: Hashable & Identifiable>: View {
    let items: [Item]
    @Binding var selection: Item
    let title: (Item) -> String

    var body: some View {
        HStack(spacing: 6) {
            ForEach(items) { item in
                let active = item == selection
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        selection = item
                    }
                } label: {
                    Text(title(item))
                        .font(GtalkieTheme.uiFont(size: 14, weight: active ? .semibold : .regular))
                        .foregroundStyle(active ? GtalkieTheme.ink : GtalkieTheme.tertiary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(
                            Capsule().fill(active ? GtalkieTheme.surfaceSunk : .clear)
                        )
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 0)
        }
    }
}

/// Citation chip: height 22, sunk fill, 5pt dot + 12pt secondary text.
struct GtalkieCitationChip: View {
    let text: String
    var dotColor: Color = GtalkieTheme.tertiary

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(dotColor)
                .frame(width: 5, height: 5)
            Text(text)
                .font(GtalkieTheme.uiFont(size: 12, weight: .regular))
                .foregroundStyle(GtalkieTheme.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 9)
        .frame(height: 24)
        .background(GtalkieTheme.surfaceSunk, in: Capsule())
    }
}

/// Quiet icon-only bottom tab bar (solid ivory + 0.5pt top hairline + subtle fade above, no text labels, no filled icons).
enum GtalkieTab: Int, CaseIterable, Identifiable {
    case talk = 0
    case memory = 1
    case settings = 2

    var id: Int { rawValue }

    var symbolName: String {
        switch self {
        case .talk: return "bubble.left"
        case .memory: return "book"
        case .settings: return "slider.horizontal.3"
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .talk: return "对话"
        case .memory: return "记忆与资料"
        case .settings: return "设置与额度"
        }
    }
}

struct GtalkieTabBar: View {
    @Binding var selectedTab: GtalkieTab
    var memoryBadgeCount: Int = 0

    var body: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(GtalkieTheme.hairline)
                .frame(height: 0.5)

            HStack(spacing: 0) {
                ForEach(GtalkieTab.allCases) { tab in
                    let isSelected = selectedTab == tab
                    Button {
                        selectedTab = tab
                    } label: {
                        VStack(spacing: 5) {
                            ZStack(alignment: .topTrailing) {
                                Image(systemName: tab.symbolName)
                                    .font(.system(size: 20, weight: isSelected ? .semibold : .regular))
                                    .foregroundStyle(isSelected ? GtalkieTheme.ink : GtalkieTheme.tertiary)

                                if tab == .memory && memoryBadgeCount > 0 {
                                    Circle()
                                        .fill(GtalkieTheme.clay)
                                        .frame(width: 6, height: 6)
                                        .offset(x: 4, y: -2)
                                }
                            }

                            Circle()
                                .fill(isSelected ? GtalkieTheme.ink : .clear)
                                .frame(width: 3.5, height: 3.5)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 11)
                        .padding(.bottom, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(tab.accessibilityLabel)
                }
            }
            .background(GtalkieTheme.canvas.ignoresSafeArea(edges: .bottom))
        }
    }
}

/// Centered editorial colophon at bottom of Settings / Memory.
struct GtalkieColophon: View {
    var body: some View {
        VStack(spacing: 8) {
            GtalkieAcousticMark(size: 20)
            Text("Gtalkie")
                .font(GtalkieTheme.voiceFont(size: 15, style: .serif))
                .foregroundStyle(GtalkieTheme.ink)
            Text("随身深度播客 · 1.0.0")
                .font(GtalkieTheme.uiFont(size: 12))
                .foregroundStyle(GtalkieTheme.tertiary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
    }
}
