@preconcurrency import AppKit
import EditorIntelligence

/// Native AppKit parameter hints view that renders a `ParameterHintsModel`.
@MainActor
public final class ParameterHintsView: NSView {
    private var model: ParameterHintsModel

    /// Host colors for this popup; see ``PaletteChromeTheme``.
    public var chromeTheme = PaletteChromeTheme() {
        didSet {
            appearance = chromeTheme.appearance
            needsDisplay = true
        }
    }

    public init(model: ParameterHintsModel) {
        self.model = model
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func update(model: ParameterHintsModel) {
        self.model = model
        setNeedsDisplay(bounds)
    }

    /// The height that fits every listed overload (at most six rows, with the active one kept in
    /// view), so the panel can show all overloads instead of only the active signature.
    public static func preferredHeight(for model: ParameterHintsModel) -> CGFloat {
        CGFloat(max(1, min(model.signatures.count, 6))) * 16 + 12
    }

    public override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        (chromeTheme.panelBackground ?? .controlBackgroundColor).setFill()
        dirtyRect.fill()
        let border = NSBezierPath(rect: bounds)
        (chromeTheme.panelBorder ?? .separatorColor).setStroke()
        border.stroke()
        guard !model.signatures.isEmpty else { return }
        let active = model.signatures.indices.contains(model.activeSignature) ? model.activeSignature : 0
        let visibleCount = min(model.signatures.count, 6)
        var first = max(0, active - visibleCount + 1)
        first = min(first, max(0, model.signatures.count - visibleCount))
        let regular: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor
        ]
        let selected: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: NSColor.labelColor
        ]
        for row in 0..<visibleCount {
            let index = first + row
            let isActive = index == active
            if isActive {
                NSColor.selectedContentBackgroundColor.withAlphaComponent(0.18).setFill()
                NSRect(x: 2, y: bounds.height - CGFloat(row + 1) * 16 - 4, width: bounds.width - 4, height: 16).fill()
            }
            let signature = model.signatures[index]
            signature.draw(
                at: NSPoint(x: 8, y: bounds.height - CGFloat(row + 1) * 16 - 2),
                withAttributes: isActive ? selected : regular
            )
        }
    }
}
