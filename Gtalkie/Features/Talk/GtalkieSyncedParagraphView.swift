import SwiftUI
import UIKit

/// Editorial read-only TextKit paragraph view with:
/// 1. Exact tap-any-word UTF-16 hit-testing (snaps to natural word boundary)
/// 2. Native long-press text selection / copy preserved cleanly
/// 3. Zero-rebuild rounded-corner warm terracotta highlight pill behind the active spoken word
struct GtalkieSyncedParagraphView: UIViewRepresentable {
    let paragraph: MessageParagraph
    let fontStyle: ResponseFontStyle
    let activeWordRangeUTF16: Range<Int>?
    let isKeyboardOpen: Bool
    let onDismissKeyboard: () -> Void
    let onTapWord: (Int) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> SyncedParagraphTextView {
        let tv = SyncedParagraphTextView()
        tv.isEditable = false
        tv.isSelectable = true
        tv.isScrollEnabled = false
        tv.backgroundColor = .clear
        tv.textContainerInset = .zero
        tv.textContainer.lineFragmentPadding = 0
        tv.textContainer.widthTracksTextView = true
        tv.dataDetectorTypes = []
        tv.tintColor = UIColor(GtalkieTheme.clay)
        tv.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        tv.setContentHuggingPriority(.required, for: .vertical)

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        tap.cancelsTouchesInView = false
        tap.delaysTouchesBegan = false
        tap.delaysTouchesEnded = false
        tap.delegate = context.coordinator
        tv.addGestureRecognizer(tap)

        applyText(to: tv, coordinator: context.coordinator)
        applyHighlight(to: tv)
        return tv
    }

    func updateUIView(_ uiView: SyncedParagraphTextView, context: Context) {
        context.coordinator.parent = self
        applyText(to: uiView, coordinator: context.coordinator)
        applyHighlight(to: uiView)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: SyncedParagraphTextView, context: Context) -> CGSize? {
        let width = max(40, proposal.width ?? uiView.bounds.width)
        let fitting = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: width, height: ceil(fitting.height))
    }

    private func applyText(to tv: SyncedParagraphTextView, coordinator: Coordinator) {
        guard coordinator.lastRenderedText != paragraph.text || coordinator.lastFontStyle != fontStyle else {
            return
        }
        coordinator.lastRenderedText = paragraph.text
        coordinator.lastFontStyle = fontStyle

        let paraStyle = NSMutableParagraphStyle()
        paraStyle.lineSpacing = 6.5
        paraStyle.alignment = .natural

        let attrs: [NSAttributedString.Key: Any] = [
            .font: GtalkieTheme.voiceUIFont(size: 16.0, style: fontStyle),
            .foregroundColor: UIColor(GtalkieTheme.ink),
            .paragraphStyle: paraStyle
        ]
        tv.attributedText = NSAttributedString(string: paragraph.text, attributes: attrs)
        tv.invalidateIntrinsicContentSize()
    }

    private func applyHighlight(to tv: SyncedParagraphTextView) {
        let localRange: NSRange?
        if let active = activeWordRangeUTF16,
           active.lowerBound < paragraph.utf16End,
           active.upperBound > paragraph.utf16Start {
            let s = max(0, active.lowerBound - paragraph.utf16Start)
            let e = min(paragraph.utf16End - paragraph.utf16Start, active.upperBound - paragraph.utf16Start)
            localRange = e > s ? NSRange(location: s, length: e - s) : nil
        } else {
            localRange = nil
        }
        tv.setHighlightedRange(localRange)
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: GtalkieSyncedParagraphView
        var lastRenderedText: String = ""
        var lastFontStyle: ResponseFontStyle?

        init(_ parent: GtalkieSyncedParagraphView) {
            self.parent = parent
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            // Allow ScrollView scrolling and native long-press text selection to coexist smoothly
            true
        }

        @objc func handleTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended,
                  let tv = recognizer.view as? SyncedParagraphTextView else {
                return
            }

            if parent.isKeyboardOpen {
                parent.onDismissKeyboard()
                return
            }

            // If user had an active copy selection, let tap dismiss selection instead of jumping audio
            if tv.selectedRange.length > 0 {
                tv.selectedTextRange = nil
                return
            }

            let text = parent.paragraph.text
            let utf16Len = (text as NSString).length
            guard utf16Len > 0 else { return }

            let pt = recognizer.location(in: tv)
            guard let pos = tv.closestPosition(to: pt) else { return }
            let rawLocal = tv.offset(from: tv.beginningOfDocument, to: pos)
            let clampedLocal = max(0, min(utf16Len - 1, rawLocal))
            let snappedLocal = WordAlignmentService.snapToWordStart(localUTF16: clampedLocal, in: text)

            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            parent.onTapWord(parent.paragraph.utf16Start + snappedLocal)
        }
    }
}

final class SyncedParagraphTextView: UITextView {
    private var highlightedNSRange: NSRange?
    private var highlightViews: [UIView] = []

    func setHighlightedRange(_ range: NSRange?) {
        guard highlightedNSRange != range else { return }
        highlightedNSRange = range
        updateHighlightRects(animated: true)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if highlightedNSRange != nil {
            updateHighlightRects(animated: false)
        }
    }

    private func updateHighlightRects(animated: Bool) {
        guard let range = highlightedNSRange,
              let startPos = position(from: beginningOfDocument, offset: range.location),
              let endPos = position(from: startPos, offset: range.length),
              let textRange = textRange(from: startPos, to: endPos) else {
            for v in highlightViews { v.isHidden = true }
            return
        }

        let rects = selectionRects(for: textRange)
            .map(\.rect)
            .filter { $0.width > 0.5 && $0.height > 0.5 }

        guard !rects.isEmpty else {
            for v in highlightViews { v.isHidden = true }
            return
        }

        while highlightViews.count < rects.count {
            let v = UIView()
            v.isUserInteractionEnabled = false
            v.backgroundColor = UIColor(GtalkieTheme.clay).withAlphaComponent(0.18)
            v.layer.cornerRadius = 5
            v.layer.cornerCurve = .continuous
            insertSubview(v, at: 0)
            highlightViews.append(v)
        }

        for i in highlightViews.indices {
            let view = highlightViews[i]
            if i < rects.count {
                let targetFrame = rects[i].insetBy(dx: -2.0, dy: -1.0)
                let wasHidden = view.isHidden
                view.isHidden = false
                if animated && !wasHidden {
                    UIView.animate(withDuration: 0.11, delay: 0, options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction]) {
                        view.frame = targetFrame
                    }
                } else {
                    view.frame = targetFrame
                }
            } else {
                view.isHidden = true
            }
        }
    }
}
