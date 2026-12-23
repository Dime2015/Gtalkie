import SwiftUI
import UIKit

/// Editorial read-only TextKit paragraph view with:
/// 1. Double-tap ANY word to jump & play (zero conflict with scrolling, scroll-braking, or single-tap)
/// 2. Native iOS long-press text selection & edit menu with custom "引用" (Quote) action alongside Copy
/// 3. Zero-rebuild rounded-corner warm terracotta highlight pill behind the active spoken word
struct GtalkieSyncedParagraphView: UIViewRepresentable {
    let paragraph: MessageParagraph
    let fontStyle: ResponseFontStyle
    let activeWordRangeUTF16: Range<Int>?
    let isKeyboardOpen: Bool
    let isScrollInteracting: Bool
    let onDismissKeyboard: () -> Void
    let onDoubleTapWord: (Int) -> Void
    let onQuoteText: (String) -> Void
    let onSelectionActiveChanged: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> SyncedParagraphTextView {
        let tv = SyncedParagraphTextView()
        tv.delegate = context.coordinator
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

        // Double-tap any word -> exact jump & play (coexists cleanly with scroll & long-press)
        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        doubleTap.cancelsTouchesInView = false
        doubleTap.delaysTouchesBegan = false
        doubleTap.delaysTouchesEnded = false
        doubleTap.delegate = context.coordinator
        tv.addGestureRecognizer(doubleTap)
        context.coordinator.doubleTapGesture = doubleTap

        // Lightweight single-tap strictly for dismissing open keyboard (never triggers playback, never wipes active selection on long-press)
        let dismissTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleDismissKeyboardTap(_:)))
        dismissTap.numberOfTapsRequired = 1
        dismissTap.cancelsTouchesInView = false
        dismissTap.delaysTouchesBegan = false
        dismissTap.delaysTouchesEnded = false
        dismissTap.delegate = context.coordinator
        dismissTap.require(toFail: doubleTap)
        tv.addGestureRecognizer(dismissTap)
        context.coordinator.dismissTapGesture = dismissTap

        // Disable UITextView's built-in double-tap-to-select so our double-tap-to-play owns double-tap cleanly,
        // while keeping native long-press text selection + Copy/Quote edit menu 100% intact.
        for gr in tv.gestureRecognizers ?? [] {
            if let tap = gr as? UITapGestureRecognizer,
               tap !== doubleTap,
               tap !== dismissTap,
               tap.numberOfTapsRequired == 2 {
                tap.isEnabled = false
            }
        }

        applyText(to: tv, coordinator: context.coordinator)
        applyHighlight(to: tv)
        return tv
    }

    func updateUIView(_ uiView: SyncedParagraphTextView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.bindScrollViewPanIfNeeded(for: uiView)
        applyText(to: uiView, coordinator: context.coordinator)
        applyHighlight(to: uiView)
    }

    static func dismantleUIView(_ uiView: SyncedParagraphTextView, coordinator: Coordinator) {
        coordinator.clearSelectionIfReported()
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

    final class Coordinator: NSObject, UIGestureRecognizerDelegate, UITextViewDelegate {
        var parent: GtalkieSyncedParagraphView
        var lastRenderedText: String = ""
        var lastFontStyle: ResponseFontStyle?
        weak var doubleTapGesture: UITapGestureRecognizer?
        weak var dismissTapGesture: UITapGestureRecognizer?
        private weak var boundScrollView: UIScrollView?
        private var lastReportedSelectionActive: Bool = false

        init(_ parent: GtalkieSyncedParagraphView) {
            self.parent = parent
        }

        func bindScrollViewPanIfNeeded(for tv: UIView) {
            guard boundScrollView == nil, let sv = enclosingScrollView(of: tv) else { return }
            boundScrollView = sv
            doubleTapGesture?.require(toFail: sv.panGestureRecognizer)
            dismissTapGesture?.require(toFail: sv.panGestureRecognizer)
        }

        private func enclosingScrollView(of view: UIView) -> UIScrollView? {
            var cur = view.superview
            while let v = cur {
                if let sv = v as? UIScrollView {
                    return sv
                }
                cur = v.superview
            }
            return nil
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            if let sv = boundScrollView ?? gestureRecognizer.view.flatMap({ enclosingScrollView(of: $0) }) {
                // Never trigger word jump when user is scrolling or braking scroll inertia
                if sv.isDragging || sv.isDecelerating {
                    return false
                }
            }
            if gestureRecognizer === dismissTapGesture {
                return parent.isKeyboardOpen
            }
            if gestureRecognizer === doubleTapGesture {
                if parent.isScrollInteracting { return false }
                if let tv = gestureRecognizer.view as? UITextView, tv.selectedRange.length > 0 {
                    return false
                }
                return true
            }
            return true
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            // Never run simultaneously with scrolling pan or long-press text selection
            if otherGestureRecognizer is UIPanGestureRecognizer {
                return false
            }
            if otherGestureRecognizer is UILongPressGestureRecognizer {
                return false
            }
            return false
        }

        @objc func handleDismissKeyboardTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended, parent.isKeyboardOpen else { return }
            parent.onDismissKeyboard()
        }

        @objc func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended,
                  let tv = recognizer.view as? SyncedParagraphTextView else {
                return
            }

            if let sv = boundScrollView ?? enclosingScrollView(of: tv),
               sv.isDragging || sv.isDecelerating {
                return
            }
            if parent.isScrollInteracting {
                return
            }
            if parent.isKeyboardOpen {
                parent.onDismissKeyboard()
                return
            }

            // Ensure double-tap never leaves accidental text selection behind
            if tv.selectedRange.length > 0 {
                tv.selectedTextRange = nil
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
            parent.onDoubleTapWord(parent.paragraph.utf16Start + snappedLocal)
        }

        func clearSelectionIfReported() {
            if lastReportedSelectionActive {
                lastReportedSelectionActive = false
                let cb = parent.onSelectionActiveChanged
                DispatchQueue.main.async {
                    cb(false)
                }
            }
        }

        // MARK: - UITextViewDelegate (Native Copy + Custom "引用" Action in Long-Press Menu)

        func textViewDidChangeSelection(_ textView: UITextView) {
            let active = textView.selectedRange.length > 0
            if active != lastReportedSelectionActive {
                lastReportedSelectionActive = active
                DispatchQueue.main.async { [weak self] in
                    self?.parent.onSelectionActiveChanged(active)
                }
            }
        }

        func textView(
            _ textView: UITextView,
            editMenuForTextIn range: NSRange,
            suggestedActions: [UIMenuElement]
        ) -> UIMenu? {
            guard range.length > 0, let full = textView.text as NSString? else {
                return UIMenu(children: suggestedActions)
            }
            let safeLoc = max(0, min(full.length, range.location))
            let safeLen = max(0, min(full.length - safeLoc, range.length))
            let selected = full.substring(with: NSRange(location: safeLoc, length: safeLen))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !selected.isEmpty else {
                return UIMenu(children: suggestedActions)
            }

            let quoteAction = UIAction(
                title: "引用",
                image: UIImage(systemName: "quote.opening")
            ) { [weak self, weak textView] _ in
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                textView?.selectedTextRange = nil
                textView?.resignFirstResponder()
                self?.parent.onQuoteText(selected)
            }

            return UIMenu(children: [quoteAction] + suggestedActions)
        }
    }
}

final class SyncedParagraphTextView: UITextView {
    private var highlightedNSRange: NSRange?
    private var highlightViews: [UIView] = []

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if let coord = delegate as? GtalkieSyncedParagraphView.Coordinator {
            coord.bindScrollViewPanIfNeeded(for: self)
        }
    }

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
