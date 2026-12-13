@preconcurrency import AppKit
import Foundation

open class EditorScrollView: EditorView {
    open var contentSize: CGSize = .zero {
        didSet {
            guard contentSize != oldValue else { return }
            updateDocumentViewFrame()
        }
    }
    private var storedContentOffset: CGPoint = .zero
    open var contentOffset: CGPoint {
        get {
            storedContentOffset
        }
        set {
            animatedScrollTarget = nil
            guard newValue != storedContentOffset else {
                syncClipViewWithContentOffset()
                return
            }
            storedContentOffset = newValue
            // NSClipView posts a synchronous bounds notification while scrolling.
            // Publish once below, including when AppKit clamps the requested offset.
            isApplyingContentOffset = true
            clipView.scroll(to: newValue)
            isApplyingContentOffset = false
            onDidScroll?()
        }
    }
    /// The target of an in-flight animated scroll, during which the clip view legitimately lags
    /// `contentOffset`.
    private var animatedScrollTarget: CGPoint?

    /// The clip view's actual bounds origin. Equal to `contentOffset` for direct scrolls, but
    /// during an animated `setContentOffset(_:animationDuration:)` this tracks the in-flight
    /// position while `contentOffset` already holds the target. Read-only — the minimap uses it
    /// to keep its indicator glued to the text while an animated scroll is still gliding.
    open var visibleContentOffset: CGPoint {
        clipView.bounds.origin
    }

    /// Invoked once per direct offset change and as the clip moves during animated scrolling.
    open var onDidScroll: (() -> Void)?

    private var isApplyingContentOffset = false
    private var isInLayout = false
    open var contentInset: NSEdgeInsets = .zero
    open var adjustedContentInset: NSEdgeInsets { contentInset }
    open var isDragging = false
    open var isDecelerating = false
    open var panGestureRecognizer = EditorPanGestureRecognizer()
    private let clipView = FlippedClipView()
    private let documentContainer = EditorView(frame: .zero)

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipView.wantsLayer = true
        clipView.drawsBackground = false
        clipView.documentView = documentContainer
        // Frame-based layout only. Mixing Auto Layout edges with
        // `clipView.frame = bounds` in layout() causes an AppKit
        // "Update Constraints in Window" feedback loop when TextView
        // is hosted in SwiftUI's NSHostingView.
        clipView.translatesAutoresizingMaskIntoConstraints = true
        clipView.autoresizingMask = [.width, .height]
        clipView.frame = bounds
        super.addSubview(clipView)
        // Strictly read-only: the handler only calls `onDidScroll` (never mutates scroll state or
        // a frame, never triggers layout), scoped to this clip view, so an animated scroll's
        // in-flight frames reach the minimap without any of the re-entrancy the frame-mutating
        // paths in this file guard against.
        clipView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(clipViewBoundsDidChange),
            name: NSView.boundsDidChangeNotification,
            object: clipView
        )
    }
    required public init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func clipViewBoundsDidChange(_ notification: Notification) {
        guard !isInLayout, !isApplyingContentOffset else { return }
        onDidScroll?()
    }
    open override func addSubview(_ view: NSView) { documentContainer.addSubview(view) }
    /// Adds a view directly to the scroll view itself, outside the scrollable document
    /// container, so it stays fixed on screen instead of scrolling with content. `addSubview(_:)`
    /// always routes into the scrolling document container, so this is the only way to add a
    /// viewport-anchored overlay (e.g. a minimap) as a child of an `EditorScrollView`.
    open func addFixedOverlaySubview(_ view: NSView) { super.addSubview(view) }
    /// Reorders a fixed overlay without routing it into the scrolling document container.
    open func bringFixedOverlaySubviewToFront(_ view: NSView) {
        insertFixedOverlaySubview(view, positioned: .above, relativeTo: nil)
    }

    /// Inserts or reorders a fixed overlay relative to another direct child of the scroll view.
    /// `addSubview(_:positioned:relativeTo:)` must go through this path; the 1-argument
    /// `addSubview(_:)` override routes into the scrolling document container.
    open func insertFixedOverlaySubview(
        _ view: NSView,
        positioned place: NSWindow.OrderingMode,
        relativeTo otherView: NSView?
    ) {
        super.addSubview(view, positioned: place, relativeTo: otherView)
    }
    open func gestureRecognizerShouldBegin(_ gestureRecognizer: EditorGestureRecognizer) -> Bool { true }

    /// Scrolls to `offset`, optionally animating the AppKit clip view with an ease-out curve.
    open func setContentOffset(_ offset: CGPoint, animationDuration: TimeInterval) {
        guard animationDuration > 0, !MotionPreference.reduceMotion, offset != storedContentOffset else {
            contentOffset = offset
            return
        }
        storedContentOffset = offset
        animatedScrollTarget = offset
        onDidScroll?()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = animationDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            clipView.animator().setBoundsOrigin(offset)
        } completionHandler: { [weak self] in
            // AppKit calls this on the main thread; the closure itself is `@Sendable` and not isolated.
            MainActor.assumeIsolated {
                guard let self, self.animatedScrollTarget == offset else { return }
                self.animatedScrollTarget = nil
                self.syncClipViewWithContentOffset()
            }
        }
    }

    /// Stops a pending animated scroll at the current target.
    open func cancelAnimatedScrolling() {
        animatedScrollTarget = nil
        clipView.layer?.removeAllAnimations()
        clipView.scroll(to: storedContentOffset)
    }

    /// AppKit re-clamps the clip view's origin when the document container shrinks (a restored
    /// scroll position followed by a `setState` or a resize that briefly shortens the content),
    /// but nothing moves it back when the content grows again. `contentOffset` drives layout and
    /// the fixed Metal canvas, the clip view shows the views inside the container — gutter line
    /// numbers, line markers — so the two then disagree: the gutter is shifted and the rows above
    /// the laid-out band are blank. Keep the clip view at `contentOffset`.
    private func syncClipViewWithContentOffset() {
        guard animatedScrollTarget == nil, clipView.bounds.origin != storedContentOffset else { return }
        clipView.scroll(to: storedContentOffset)
    }
    private func updateDocumentViewFrame() {
        // AppKit hit-tests against the document view's frame. For short or empty
        // documents, contentSize is only ~one line tall, so clicks in the empty
        // editor area below that miss TextInputView and never focus. Grow the
        // document container to at least the visible bounds; contentSize still
        // drives scroll metrics via maximumContentOffset.
        let size = CGSize(
            width: max(contentSize.width, bounds.width),
            height: max(contentSize.height, bounds.height)
        )
        let next = CGRect(origin: .zero, size: size)
        if documentContainer.frame != next {
            documentContainer.frame = next
        }
        if clipView.documentView !== documentContainer {
            clipView.documentView = documentContainer
        }
        syncClipViewWithContentOffset()
    }
    override open func layout() {
        isInLayout = true
        defer { isInLayout = false }
        layoutSubviews()
        if clipView.frame != bounds {
            clipView.frame = bounds
        }
        updateDocumentViewFrame()
    }

    /// NSClipView only receives wheel events when it is hit-tested. Text input
    /// sits above it in the document, so forward wheel deltas into contentOffset.
    override open func scrollWheel(with event: NSEvent) {
        let dx = event.hasPreciseScrollingDeltas ? event.scrollingDeltaX : event.deltaX * 10
        let dy = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.deltaY * 10
        let minOffset = minimumContentOffset
        let maxOffset = maximumContentOffset
        let next = CGPoint(
            x: min(max(contentOffset.x - dx, minOffset.x), maxOffset.x),
            y: min(max(contentOffset.y - dy, minOffset.y), maxOffset.y)
        )
        if next != contentOffset {
            contentOffset = next
        } else {
            nextResponder?.scrollWheel(with: event)
        }
    }
}

private final class FlippedClipView: NSClipView { override var isFlipped: Bool { true } }

extension EditorScrollView {
    public var minimumContentOffset: CGPoint { CGPoint(x: adjustedContentInset.left * -1, y: adjustedContentInset.top * -1) }
    public var maximumContentOffset: CGPoint {
        CGPoint(x: max(contentSize.width - bounds.width + adjustedContentInset.right, adjustedContentInset.left * -1),
                y: max(contentSize.height - bounds.height + adjustedContentInset.bottom, adjustedContentInset.top * -1))
    }
}
