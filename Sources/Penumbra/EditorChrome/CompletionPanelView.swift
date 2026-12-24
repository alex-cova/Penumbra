@preconcurrency import AppKit
import EditorIntelligence

/// Native AppKit completion popup in the style of IntelliJ's lookup list. Each row shows a
/// colored kind icon, the label with the typed characters in bold, a dimmed tail (a method's
/// parameter list) and a right-aligned type (return type, field type, package). Deprecated items
/// are struck through. The list scrolls: at most `maxVisibleRows` rows are drawn and the
/// selected row is kept in view.
@MainActor
public final class CompletionPanelView: NSView {
    private var model: CompletionPanelModel
    private var hoveredIndex: Int?
    private let spinner = NSProgressIndicator()
    private var trackingArea: NSTrackingArea?
    /// Index of the first drawn row.
    private(set) var firstVisibleIndex = 0

    /// Called when the user clicks a row (without accepting it) -- wire this to move the host's
    /// selection index.
    public var onSelectRow: ((Int) -> Void)?
    /// Called when the user double-clicks a row -- wire this to accept that completion.
    public var onAcceptRow: ((Int) -> Void)?

    public static let rowHeight: CGFloat = 22
    public static let headerHeight: CGFloat = 18
    public static let footerHeight: CGFloat = 18
    public static let maxVisibleRows = 12
    public static let minimumWidth: CGFloat = 280
    public static let maximumWidth: CGFloat = 640
    /// Kept for source compatibility; the panel now sizes its width to its content.
    public static let defaultWidth: CGFloat = minimumWidth

    /// What the two accepting keys do: Enter inserts, Tab also replaces the rest of the identifier.
    static let keyHint = "⏎ Insert · ⇥ Replace"

    private static let iconSize: CGFloat = 16
    private static let horizontalPadding: CGFloat = 6
    private static let iconGap: CGFloat = 6
    private static let columnGap: CGFloat = 16
    private static let labelFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    private static let boldLabelFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .bold)
    private static let detailFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    private static let iconFont = NSFont.systemFont(ofSize: 10, weight: .bold)

    public init(model: CompletionPanelModel) {
        self.model = model
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 4
        layer?.masksToBounds = true
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.isHidden = true
        addSubview(spinner)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Host colors for this popup; see ``PaletteChromeTheme``.
    public var chromeTheme = PaletteChromeTheme() {
        didSet {
            appearance = chromeTheme.appearance
            needsDisplay = true
        }
    }

    public override var isFlipped: Bool {
        true
    }

    public func update(model: CompletionPanelModel) {
        // Rows are compared by what they say, not by `id`: every batch from a provider builds
        // fresh items, so ids differ even when the list a user is reading has not changed.
        let itemsChanged = model.items.map(\.identityKey) != self.model.items.map(\.identityKey)
        let anchor = itemsChanged ? scrollAnchor() : nil
        let previousSelection = self.model.selectedIndex
        self.model = model
        hoveredIndex = nil
        if itemsChanged {
            restoreScroll(to: anchor)
        }
        scrollSelectionIntoView()
        if previousSelection != model.selectedIndex || itemsChanged {
            NSAccessibility.post(element: self, notification: .selectedChildrenChanged)
        }
        // Only when the arrows move through a list that stayed the same: speaking on every refresh
        // would talk over what is being typed.
        if !itemsChanged, previousSelection != model.selectedIndex,
           let selected = model.selectedIndex, model.items.indices.contains(selected) {
            VoiceOverSpeech.say(Self.accessibilityLabel(for: model.items[selected]), from: self)
        }
        refreshToolTips()
        if model.isComputing {
            spinner.startAnimation(nil)
            spinner.isHidden = false
        } else {
            spinner.stopAnimation(nil)
            spinner.isHidden = true
        }
        needsLayout = true
        needsDisplay = true
    }

    public override func layout() {
        super.layout()
        spinner.frame = NSRect(x: Self.horizontalPadding, y: bounds.height - Self.footerHeight + 2, width: 14, height: 14)
        refreshToolTips()
    }

    /// The size this panel should have for `model`: up to `maxVisibleRows` rows, and wide enough
    /// for the widest row's label, tail and type (clamped to `minimumWidth...maximumWidth`).
    public static func preferredSize(for model: CompletionPanelModel, width: CGFloat? = nil) -> NSSize {
        let rows = max(1, min(model.items.count, maxVisibleRows))
        let footer: CGFloat = model.showsFooter ? footerHeight : 0
        var headers: CGFloat = 0
        for index in 0..<min(model.items.count, maxVisibleRows) where headerBefore(model.items, at: index) {
            headers += 1
        }
        let height = CGFloat(rows) * rowHeight + headers * headerHeight + 2 + footer
        if let width {
            return NSSize(width: width, height: height)
        }
        var widest: CGFloat = 0
        for item in model.items.prefix(200) {
            widest = max(widest, contentWidth(of: item))
        }
        if model.items.isEmpty, let emptyText = model.emptyText {
            widest = (emptyText as NSString).size(withAttributes: [.font: detailFont]).width + 2 * horizontalPadding
        }
        let scrollerAllowance: CGFloat = model.items.count > maxVisibleRows ? 6 : 0
        return NSSize(width: min(maximumWidth, max(minimumWidth, ceil(widest + scrollerAllowance))), height: height)
    }

    /// The label, its tail and its origin on one line, before any truncation.
    private static func textRunWidth(of item: CompletionItem) -> CGFloat {
        var width = (item.label as NSString).size(withAttributes: [.font: boldLabelFont]).width
        if let tail = item.labelDetail, !tail.isEmpty {
            width += (tail as NSString).size(withAttributes: [.font: detailFont]).width
        }
        if let origin = item.origin, !origin.isEmpty {
            width += ("  \(origin)" as NSString).size(withAttributes: [.font: detailFont]).width
        }
        return width
    }

    private static func contentWidth(of item: CompletionItem) -> CGFloat {
        var width = horizontalPadding + iconSize + iconGap
        width += textRunWidth(of: item)
        if let detail = item.detail, !detail.isEmpty {
            width += columnGap + (detail as NSString).size(withAttributes: [.font: detailFont]).width
        }
        return width + horizontalPadding
    }

    // MARK: - Scrolling

    private var visibleRowCount: Int {
        min(model.items.count, Self.maxVisibleRows)
    }

    /// What to keep still when the list is replaced: the selected row if it is on screen, else the
    /// top row, with its distance from the top of the list.
    private func scrollAnchor() -> (key: String, offset: Int)? {
        let items = model.items
        let visible = firstVisibleIndex..<min(items.count, firstVisibleIndex + Self.maxVisibleRows)
        if let selected = model.selectedIndex, visible.contains(selected) {
            return (items[selected].identityKey, selected - firstVisibleIndex)
        }
        guard items.indices.contains(firstVisibleIndex) else { return nil }
        return (items[firstVisibleIndex].identityKey, 0)
    }

    /// Puts the anchored row back at the same distance from the top; the list starts over only
    /// when that row is gone.
    private func restoreScroll(to anchor: (key: String, offset: Int)?) {
        guard let anchor, let index = model.items.firstIndex(where: { $0.identityKey == anchor.key }) else {
            firstVisibleIndex = 0
            return
        }
        let maxFirst = max(0, model.items.count - Self.maxVisibleRows)
        firstVisibleIndex = max(0, min(index - anchor.offset, maxFirst))
    }

    private func scrollSelectionIntoView() {
        let count = model.items.count
        let maxFirst = max(0, count - Self.maxVisibleRows)
        guard let selected = model.selectedIndex, count > 0 else {
            firstVisibleIndex = min(firstVisibleIndex, maxFirst)
            return
        }
        if selected < firstVisibleIndex {
            firstVisibleIndex = selected
        } else if selected >= firstVisibleIndex + Self.maxVisibleRows {
            firstVisibleIndex = selected - Self.maxVisibleRows + 1
        }
        firstVisibleIndex = max(0, min(firstVisibleIndex, maxFirst))
    }

    public override func scrollWheel(with event: NSEvent) {
        let count = model.items.count
        guard count > Self.maxVisibleRows else { return }
        let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY / Self.rowHeight : event.scrollingDeltaY
        let rows = Int(delta.rounded(delta > 0 ? .up : .down))
        guard rows != 0 else { return }
        firstVisibleIndex = max(0, min(count - Self.maxVisibleRows, firstVisibleIndex - rows))
        refreshToolTips()
        needsDisplay = true
    }

    // MARK: - Mouse

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeInKeyWindow, .mouseEnteredAndExited], owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    public override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let newHovered = rowIndex(at: point)
        guard newHovered != hoveredIndex else { return }
        hoveredIndex = newHovered
        needsDisplay = true
    }

    public override func mouseExited(with event: NSEvent) {
        hoveredIndex = nil
        needsDisplay = true
    }

    public override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let index = rowIndex(at: point) else { return }
        if event.clickCount >= 2 {
            onAcceptRow?(index)
        } else {
            onSelectRow?(index)
        }
    }

    /// Whether a non-selectable section header is drawn above the item at `index`.
    private static func headerBefore(_ items: [CompletionItem], at index: Int) -> Bool {
        guard items.indices.contains(index), let section = items[index].section else { return false }
        if index == 0 { return true }
        return items[index - 1].section != section
    }

    private func rowIndex(at point: NSPoint) -> Int? {
        guard bounds.contains(point) else { return nil }
        if model.showsFooter, point.y >= bounds.height - Self.footerHeight { return nil }
        var y: CGFloat = 1
        for row in 0..<visibleRowCount {
            let index = firstVisibleIndex + row
            guard model.items.indices.contains(index) else { return nil }
            if Self.headerBefore(model.items, at: index) {
                if point.y >= y, point.y < y + Self.headerHeight { return nil }
                y += Self.headerHeight
            }
            if point.y >= y, point.y < y + Self.rowHeight { return index }
            y += Self.rowHeight
        }
        return nil
    }

    private func rowRect(forVisibleRow row: Int) -> NSRect {
        var y: CGFloat = 1
        for visible in 0...row {
            let index = firstVisibleIndex + visible
            if model.items.indices.contains(index), Self.headerBefore(model.items, at: index) {
                y += Self.headerHeight
            }
            if visible == row { break }
            y += Self.rowHeight
        }
        return NSRect(x: 0, y: y, width: bounds.width, height: Self.rowHeight)
    }

    private func headerRect(forVisibleRow row: Int) -> NSRect? {
        let index = firstVisibleIndex + row
        guard model.items.indices.contains(index), Self.headerBefore(model.items, at: index) else { return nil }
        let itemRect = rowRect(forVisibleRow: row)
        return NSRect(x: 0, y: itemRect.minY - Self.headerHeight, width: bounds.width, height: Self.headerHeight)
    }

    // MARK: - Drawing

    public override func draw(_ dirtyRect: NSRect) {
        CompletionLatencyTrace.noteDraw()
        super.draw(dirtyRect)
        (chromeTheme.panelBackground ?? .controlBackgroundColor).setFill()
        bounds.fill()

        if model.items.isEmpty, let emptyText = model.emptyText {
            let attributes: [NSAttributedString.Key: Any] = [.font: Self.detailFont, .foregroundColor: NSColor.secondaryLabelColor]
            let size = (emptyText as NSString).size(withAttributes: attributes)
            (emptyText as NSString).draw(
                at: NSPoint(x: Self.horizontalPadding, y: (bounds.height - size.height) / 2),
                withAttributes: attributes
            )
        }

        for row in 0..<visibleRowCount {
            let index = firstVisibleIndex + row
            guard model.items.indices.contains(index) else { break }
            if let header = headerRect(forVisibleRow: row), let section = model.items[index].section {
                NSColor.separatorColor.withAlphaComponent(0.4).setFill()
                header.fill()
                let attributes: [NSAttributedString.Key: Any] = [.font: Self.detailFont, .foregroundColor: NSColor.secondaryLabelColor]
                (section.title as NSString).draw(
                    at: NSPoint(x: Self.horizontalPadding, y: header.minY + 2), withAttributes: attributes
                )
            }
            draw(item: model.items[index], in: rowRect(forVisibleRow: row), isSelected: index == model.selectedIndex, isHovered: index == hoveredIndex)
        }

        if model.showsFooter {
            let footer = NSRect(x: 0, y: bounds.height - Self.footerHeight, width: bounds.width, height: Self.footerHeight)
            NSColor.separatorColor.setFill()
            NSRect(x: 0, y: footer.minY, width: bounds.width, height: 1).fill()
            let attributes: [NSAttributedString.Key: Any] = [.font: Self.detailFont, .foregroundColor: NSColor.secondaryLabelColor]
            let leadingX = model.isComputing ? Self.horizontalPadding + 16 : Self.horizontalPadding
            var leadingEnd = leadingX
            if let advertisement = model.advertisement, !advertisement.isEmpty {
                (advertisement as NSString).draw(at: NSPoint(x: leadingX, y: footer.minY + 2), withAttributes: attributes)
                leadingEnd += (advertisement as NSString).size(withAttributes: attributes).width
            }
            // The hint sits at the trailing edge and gives way to a long advertisement.
            if model.showsKeyHintRow {
                let hint = Self.keyHint as NSString
                let x = bounds.width - Self.horizontalPadding - hint.size(withAttributes: attributes).width
                if x >= leadingEnd + Self.columnGap {
                    hint.draw(at: NSPoint(x: x, y: footer.minY + 2), withAttributes: attributes)
                }
            }
        }

        drawScrollIndicator()

        let border = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 4, yRadius: 4)
        (chromeTheme.panelBorder ?? .separatorColor).setStroke()
        border.stroke()
    }

    private func drawScrollIndicator() {
        let count = model.items.count
        guard count > Self.maxVisibleRows else { return }
        let trackHeight = bounds.height - 4
        let thumbHeight = max(12, trackHeight * CGFloat(Self.maxVisibleRows) / CGFloat(count))
        let progress = CGFloat(firstVisibleIndex) / CGFloat(count - Self.maxVisibleRows)
        let thumb = NSRect(x: bounds.width - 5, y: 2 + (trackHeight - thumbHeight) * progress, width: 3, height: thumbHeight)
        NSColor.tertiaryLabelColor.setFill()
        NSBezierPath(roundedRect: thumb, xRadius: 1.5, yRadius: 1.5).fill()
    }

    private func draw(item: CompletionItem, in rect: NSRect, isSelected: Bool, isHovered: Bool) {
        if isSelected {
            NSColor.selectedContentBackgroundColor.setFill()
            rect.fill()
        } else if isHovered {
            NSColor.unemphasizedSelectedContentBackgroundColor.setFill()
            rect.fill()
        }

        let labelColor = isSelected ? NSColor.selectedMenuItemTextColor : NSColor.labelColor
        let secondaryColor = isSelected ? NSColor.selectedMenuItemTextColor.withAlphaComponent(0.75) : NSColor.secondaryLabelColor

        // Kind icon.
        let iconRect = NSRect(
            x: rect.minX + Self.horizontalPadding,
            y: rect.midY - Self.iconSize / 2,
            width: Self.iconSize,
            height: Self.iconSize
        )
        Self.drawIcon(for: item, in: iconRect)

        let textX = iconRect.maxX + Self.iconGap
        let rightEdge = rect.maxX - Self.horizontalPadding - (model.items.count > Self.maxVisibleRows ? 6 : 0)

        // Right-aligned type column, truncated first from the left edge budget.
        var detailWidth: CGFloat = 0
        if let detail = item.detail, !detail.isEmpty {
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .right
            paragraph.lineBreakMode = .byTruncatingHead
            let attributes: [NSAttributedString.Key: Any] = [.font: Self.detailFont, .foregroundColor: secondaryColor, .paragraphStyle: paragraph]
            let labelWidth = (item.label as NSString).size(withAttributes: [.font: Self.boldLabelFont]).width
            let available = max(40, rightEdge - textX - labelWidth - Self.columnGap)
            detailWidth = min((detail as NSString).size(withAttributes: attributes).width, available)
            let detailRect = NSRect(x: rightEdge - detailWidth, y: rect.minY + 4, width: detailWidth, height: rect.height - 4)
            (detail as NSString).draw(in: detailRect, withAttributes: attributes)
        }

        // Label (+ tail) with matched characters in bold.
        let text = NSMutableAttributedString(string: item.label, attributes: [.font: Self.labelFont, .foregroundColor: labelColor])
        if !model.prefix.isEmpty, let match = CompletionMatcher.match(model.prefix, in: item.label) {
            for range in match.matchedRanges where NSMaxRange(range) <= text.length {
                text.addAttribute(.font, value: Self.boldLabelFont, range: range)
            }
        }
        if item.isDeprecated {
            text.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: NSRange(location: 0, length: text.length))
        }
        if let tail = item.labelDetail, !tail.isEmpty {
            text.append(NSAttributedString(string: tail, attributes: [.font: Self.detailFont, .foregroundColor: secondaryColor]))
        }
        if let origin = item.origin, !origin.isEmpty {
            text.append(NSAttributedString(string: "  \(origin)", attributes: [.font: Self.detailFont, .foregroundColor: NSColor.tertiaryLabelColor]))
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        text.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: text.length))
        let labelWidth = max(20, rightEdge - textX - (detailWidth > 0 ? detailWidth + Self.columnGap : 0))
        text.draw(in: NSRect(x: textX, y: rect.minY + 3, width: labelWidth, height: rect.height - 3))
    }

    /// IntelliJ-style kind icon: a colored disc with a one-letter glyph.
    private static func drawIcon(for item: CompletionItem, in rect: NSRect) {
        if item.origin == "Full Line" {
            // The synced inline suggestion: a sparkle instead of a kind glyph.
            let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.systemIndigo]
            let glyph = "✦" as NSString
            let size = glyph.size(withAttributes: attributes)
            glyph.draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2), withAttributes: attributes)
            return
        }
        let kind = item.kind
        guard let (letter, color) = iconStyle(for: kind) else { return }
        color.setFill()
        let disc: NSBezierPath
        switch kind {
        case .keyword, .snippet, .text, .file, .package, .module:
            disc = NSBezierPath(roundedRect: rect.insetBy(dx: 1, dy: 1), xRadius: 3, yRadius: 3)
        default:
            disc = NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1))
        }
        disc.fill()
        let attributes: [NSAttributedString.Key: Any] = [.font: iconFont, .foregroundColor: NSColor.white]
        let size = (letter as NSString).size(withAttributes: attributes)
        (letter as NSString).draw(
            at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2),
            withAttributes: attributes
        )
    }

    private static func iconStyle(for kind: CompletionItemKind) -> (String, NSColor)? {
        switch kind {
        case .method, .function: return ("m", NSColor.systemRed.blended(withFraction: 0.2, of: .systemPink) ?? .systemRed)
        case .constructor: return ("m", NSColor.systemRed)
        case .field, .property: return ("f", NSColor.systemOrange)
        case .enumMember: return ("e", NSColor.systemOrange)
        case .variable: return ("v", NSColor.systemPurple)
        case .class, .type: return ("c", NSColor.systemBlue)
        case .interface: return ("i", NSColor.systemGreen)
        case .enum: return ("e", NSColor.systemTeal)
        case .annotation: return ("@", NSColor.systemGreen.blended(withFraction: 0.3, of: .systemTeal) ?? .systemGreen)
        case .keyword: return ("k", NSColor.systemGray)
        case .snippet: return ("s", NSColor.systemGray)
        case .module, .package: return ("p", NSColor.systemBrown)
        case .file: return ("•", NSColor.systemGray)
        case .text: return ("a", NSColor.systemGray.withAlphaComponent(0.6))
        case .command: return (">", NSColor.systemIndigo)
        }
    }
}

// MARK: - Accessibility

extension CompletionPanelView {
    /// What VoiceOver reads for a row: the name with its parameters, then the type or package.
    static func accessibilityLabel(for item: CompletionItem) -> String {
        var parts = [item.label + (item.labelDetail ?? "")]
        if let detail = item.detail, !detail.isEmpty { parts.append(detail) }
        if item.isDeprecated { parts.append("deprecated") }
        return parts.joined(separator: ", ")
    }

    public override func isAccessibilityElement() -> Bool { true }

    public override func accessibilityRole() -> NSAccessibility.Role? { .list }

    public override func accessibilityLabel() -> String? { "Completions" }

    /// One element per row on screen. They are rebuilt on every query, so frames follow scrolling.
    public override func accessibilityChildren() -> [Any]? {
        accessibilityRowElements()
    }

    public override func accessibilitySelectedChildren() -> [Any]? {
        accessibilityRowElements().filter { $0.isAccessibilitySelected() }
    }

    func accessibilityRowElements() -> [NSAccessibilityElement] {
        (0..<visibleRowCount).compactMap { row in
            let index = firstVisibleIndex + row
            guard model.items.indices.contains(index) else { return nil }
            let rect = rowRect(forVisibleRow: row)
            let element = NSAccessibilityElement()
            element.setAccessibilityRole(.row)
            element.setAccessibilityLabel(Self.accessibilityLabel(for: model.items[index]))
            element.setAccessibilityParent(self)
            element.setAccessibilityFrame(window.map { $0.convertToScreen(convert(rect, to: nil)) } ?? rect)
            element.setAccessibilitySelected(index == model.selectedIndex)
            return element
        }
    }
}

// MARK: - Tooltips for clipped rows

extension CompletionPanelView: NSViewToolTipOwner {
    /// Whether the row's label run or type column does not fit at the panel's current width.
    func isTruncated(_ item: CompletionItem) -> Bool {
        let textX = Self.horizontalPadding + Self.iconSize + Self.iconGap
        let rightEdge = bounds.width - Self.horizontalPadding - (model.items.count > Self.maxVisibleRows ? 6 : 0)
        let labelWidth = (item.label as NSString).size(withAttributes: [.font: Self.boldLabelFont]).width
        var detailWidth: CGFloat = 0
        if let detail = item.detail, !detail.isEmpty {
            let natural = (detail as NSString).size(withAttributes: [.font: Self.detailFont]).width
            if natural > max(40, rightEdge - textX - labelWidth - Self.columnGap) { return true }
            detailWidth = natural
        }
        let allowed = max(20, rightEdge - textX - (detailWidth > 0 ? detailWidth + Self.columnGap : 0))
        return Self.textRunWidth(of: item) > allowed
    }

    /// Rebuilds the tooltip rectangles: one per visible row that is clipped, none for the rest.
    func refreshToolTips() {
        removeAllToolTips()
        guard bounds.width > 0 else { return }
        for row in 0..<visibleRowCount {
            let index = firstVisibleIndex + row
            guard model.items.indices.contains(index), isTruncated(model.items[index]) else { continue }
            addToolTip(rowRect(forVisibleRow: row), owner: self, userData: nil)
        }
    }

    public func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData data: UnsafeMutableRawPointer?) -> String {
        guard let index = rowIndex(at: point), model.items.indices.contains(index) else { return "" }
        let item = model.items[index]
        return [item.label + (item.labelDetail ?? ""), item.detail ?? ""]
            .filter { !$0.isEmpty }
            .joined(separator: " — ")
    }
}
