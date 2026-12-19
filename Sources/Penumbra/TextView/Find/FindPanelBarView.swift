import Foundation
@preconcurrency import AppKit

/// The find/replace bar's content, laid out like IntelliJ's and Zed's:
///
///     ⌄ [ Find…                          Aa  W  .* ]   3/12   ↑ ↓  ⟲  ✕
///       [ Replace with…                           ]   [Replace] [Replace All]
///
/// The chevron shows and hides the replace row; the match options sit inside the find field.
/// Every color comes from the active `Theme`'s `findBar*` members (see `Theme.swift`) via
/// `apply(theme:)`, so it always matches the host app's palette instead of falling back to stock
/// AppKit chrome — no bezeled system text fields, titled `NSButton`s or checkboxes.
final class FindPanelBarView: NSView, NSTextFieldDelegate {
    var onFindTextChanged: ((String) -> Void)?
    var onReplaceTextChanged: ((String) -> Void)?
    var onPrevious: (() -> Void)?
    var onNext: (() -> Void)?
    var onReplace: (() -> Void)?
    var onReplaceAll: (() -> Void)?
    var onClose: (() -> Void)?
    var onModeChanged: ((FindPanelMode) -> Void)?
    var onMatchCaseChanged: ((Bool) -> Void)?
    var onWholeWordChanged: ((Bool) -> Void)?
    var onWrapAroundChanged: ((Bool) -> Void)?
    var onUsesRegularExpressionChanged: ((Bool) -> Void)?

    var mode: FindPanelMode = .find {
        didSet {
            let showsReplace = mode == .replace
            replaceFieldContainer.isHidden = !showsReplace
            replaceButton.isHidden = !showsReplace
            replaceAllButton.isHidden = !showsReplace
            updateDisclosureButton()
            invalidateIntrinsicContentSize()
            needsLayout = true
        }
    }

    var matchLabelText: String = "" {
        didSet {
            matchLabel.stringValue = matchLabelText
        }
    }
    /// Said by the match label's tooltip and to VoiceOver when the result may be incomplete.
    var matchLabelNotice: String? {
        didSet {
            matchLabel.toolTip = matchLabelNotice
            matchLabel.setAccessibilityHelp(matchLabelNotice)
        }
    }

    /// Whether Prev/Next/Replace/All have anything to act on; kept in sync by the controller.
    var hasMatches = false {
        didSet {
            previousButton.isEnabled = hasMatches
            nextButton.isEnabled = hasMatches
            replaceButton.isEnabled = hasMatches
            replaceAllButton.isEnabled = hasMatches
        }
    }

    /// True while a non-empty query matches nothing (or is an invalid pattern): the count and the
    /// find field's border turn to the error color, like IntelliJ's red "0 results".
    var showsNoResults = false {
        didSet {
            guard showsNoResults != oldValue else { return }
            applyNoResultsAppearance()
        }
    }

    var isMatchCaseEnabled: Bool {
        get { matchCaseButton.state == .on }
        set { matchCaseButton.state = newValue ? .on : .off }
    }

    var isWholeWordEnabled: Bool {
        get { wholeWordButton.state == .on }
        set { wholeWordButton.state = newValue ? .on : .off }
    }

    var isWrapAroundEnabled: Bool {
        get { wrapAroundButton.state == .on }
        set { wrapAroundButton.state = newValue ? .on : .off }
    }

    var usesRegularExpression: Bool {
        get { regexButton.state == .on }
        set { regexButton.state = newValue ? .on : .off }
    }

    // Metrics shared by `layout()` and `intrinsicContentSize`.
    private static let horizontalPadding: CGFloat = 10
    private static let verticalPadding: CGFloat = 7
    private static let rowHeight: CGFloat = 26
    private static let rowSpacing: CGFloat = 6
    private static let controlHeight: CGFloat = 20
    private static let optionWidth: CGFloat = 26
    private static let optionSpacing: CGFloat = 2
    private static let optionsTrailingInset: CGFloat = 4
    private static let iconSize: CGFloat = 22
    private static let matchLabelWidth: CGFloat = 64
    private static let minimumFieldWidth: CGFloat = 160

    let findField = FindPanelTextField()
    let replaceField = FindPanelTextField()
    private let findFieldContainer: FindPanelFieldContainer
    private let replaceFieldContainer: FindPanelFieldContainer
    private let disclosureButton = FindPanelIconButton(symbolName: "chevron.right", accessibilityLabel: "Show Replace")
    private let matchLabel = NSTextField(labelWithString: "")
    private let previousButton = FindPanelIconButton(symbolName: "chevron.up", accessibilityLabel: "Previous Match", toolTip: "Previous Match (⇧↩)")
    private let nextButton = FindPanelIconButton(symbolName: "chevron.down", accessibilityLabel: "Next Match", toolTip: "Next Match (↩)")
    private let closeButton = FindPanelIconButton(symbolName: "xmark", accessibilityLabel: "Close", toolTip: "Close (⎋)")
    private let replaceButton = FindPanelTextButton(title: "Replace", accessibilityLabel: "Replace")
    private let replaceAllButton = FindPanelTextButton(title: "Replace All", accessibilityLabel: "Replace All")
    private let matchCaseButton = FindPanelToggleButton(title: "Aa", accessibilityLabel: "Match Case")
    private let wholeWordButton = FindPanelToggleButton(title: "W", accessibilityLabel: "Whole Word", underlined: true)
    private let regexButton = FindPanelToggleButton(title: ".*", accessibilityLabel: "Use Regular Expression")
    private let wrapAroundButton = FindPanelToggleButton(symbolName: "repeat", accessibilityLabel: "Wrap Around")
    private let hairlineView = NSView()
    private var theme: Theme = DefaultTheme()

    override init(frame frameRect: NSRect) {
        findFieldContainer = FindPanelFieldContainer(field: findField)
        replaceFieldContainer = FindPanelFieldContainer(field: replaceField)
        super.init(frame: frameRect)
        wantsLayer = true
        findField.placeholderString = "Find"
        replaceField.placeholderString = "Replace with…"
        findField.onReturn = { [weak self] shiftHeld in
            if shiftHeld {
                self?.onPrevious?()
            } else {
                self?.onNext?()
            }
        }
        findField.onEscape = { [weak self] in self?.onClose?() }
        replaceField.onEscape = { [weak self] in self?.onClose?() }
        // While a field is being edited the window's field editor is first responder, so the
        // fields' own `keyDown` never sees Return or Escape; the delegate's command hook does.
        findField.delegate = self
        replaceField.delegate = self
        matchLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        matchLabel.alignment = .right
        matchLabel.lineBreakMode = .byTruncatingHead
        matchLabel.setAccessibilityLabel("Match Count")
        findFieldContainer.trailingInset = Self.optionsWidth + Self.optionsTrailingInset
        [previousButton, nextButton, replaceButton, replaceAllButton].forEach { $0.isEnabled = false }
        wrapAroundButton.state = .on
        wrapAroundButton.toolTip = "Wrap Around"
        matchCaseButton.toolTip = "Match Case"
        wholeWordButton.toolTip = "Whole Word"
        regexButton.toolTip = "Regular Expression"
        replaceButton.toolTip = "Replace (↩)"
        replaceAllButton.toolTip = "Replace All"
        [hairlineView, findFieldContainer, replaceFieldContainer, matchLabel, disclosureButton,
         previousButton, nextButton, wrapAroundButton, closeButton, replaceButton, replaceAllButton,
         matchCaseButton, wholeWordButton, regexButton].forEach(addSubview)
        // The options are drawn over the find field, so they must come after its container.
        disclosureButton.target = self
        disclosureButton.action = #selector(disclosureClicked)
        previousButton.target = self
        previousButton.action = #selector(previousClicked)
        nextButton.target = self
        nextButton.action = #selector(nextClicked)
        closeButton.target = self
        closeButton.action = #selector(closeClicked)
        replaceButton.target = self
        replaceButton.action = #selector(replaceClicked)
        replaceAllButton.target = self
        replaceAllButton.action = #selector(replaceAllClicked)
        matchCaseButton.target = self
        matchCaseButton.action = #selector(matchCaseChanged)
        wholeWordButton.target = self
        wholeWordButton.action = #selector(wholeWordChanged)
        wrapAroundButton.target = self
        wrapAroundButton.action = #selector(wrapAroundChanged)
        regexButton.target = self
        regexButton.action = #selector(regexChanged)
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(findFieldChanged),
                                               name: NSControl.textDidChangeNotification,
                                               object: findField)
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(replaceFieldChanged),
                                               name: NSControl.textDidChangeNotification,
                                               object: replaceField)
        replaceFieldContainer.isHidden = true
        replaceButton.isHidden = true
        replaceAllButton.isHidden = true
        updateDisclosureButton()
        apply(theme: theme)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    /// Applies every `findBar*` color from `theme` — background, hairline, field chrome, text,
    /// and the toggles' accent — so the bar matches the host app instead of a fixed system look.
    /// Called once at init and again whenever `TextView.theme` is reassigned.
    func apply(theme: Theme) {
        self.theme = theme
        // Reassigning an equal appearance does not re-enter `viewDidChangeEffectiveAppearance`.
        if appearance?.name != theme.findBarAppearance?.name {
            appearance = theme.findBarAppearance
        }
        layer?.backgroundColor = theme.findBarBackgroundColor.cgColor
        hairlineView.wantsLayer = true
        hairlineView.layer?.backgroundColor = theme.findBarHairlineColor.cgColor
        [findFieldContainer, replaceFieldContainer].forEach {
            $0.apply(
                backgroundColor: theme.findBarFieldBackgroundColor,
                borderColor: theme.findBarFieldBorderColor,
                accentColor: theme.findBarAccentColor,
                textColor: theme.findBarTextColor,
                placeholderColor: theme.findBarMutedTextColor
            )
        }
        [disclosureButton, previousButton, nextButton, closeButton].forEach {
            $0.tintColor = theme.findBarMutedTextColor
            $0.hoverColor = theme.findBarTextColor
        }
        [matchCaseButton, wholeWordButton, regexButton, wrapAroundButton].forEach {
            $0.accentColor = theme.findBarAccentColor
            $0.mutedColor = theme.findBarMutedTextColor
            $0.hoverColor = theme.findBarTextColor
        }
        [replaceButton, replaceAllButton].forEach {
            $0.textColor = theme.findBarTextColor
            $0.borderColor = theme.findBarFieldBorderColor
            $0.fillColor = theme.findBarFieldBackgroundColor
        }
        applyNoResultsAppearance()
    }

    /// `layer?.backgroundColor` above is baked to `CGColor` once, so a dynamic
    /// (appearance-adaptive) color goes stale if the effective appearance changes afterward.
    /// Re-bake every themed layer color whenever that happens.
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        apply(theme: theme)
    }

    private func applyNoResultsAppearance() {
        let error = NSColor.systemRed
        matchLabel.textColor = showsNoResults ? error : theme.findBarMutedTextColor
        findFieldContainer.errorColor = showsNoResults ? error : nil
    }

    private func updateDisclosureButton() {
        let isExpanded = mode == .replace
        disclosureButton.setSymbol(isExpanded ? "chevron.down" : "chevron.right",
                                   accessibilityLabel: isExpanded ? "Hide Replace" : "Show Replace")
        disclosureButton.toolTip = isExpanded ? "Hide Replace" : "Show Replace"
    }

    private static var optionsWidth: CGFloat {
        optionWidth * 3 + optionSpacing * 2
    }

    override var intrinsicContentSize: NSSize {
        let rows: CGFloat = mode == .replace ? 2 : 1
        let height = Self.verticalPadding * 2 + Self.rowHeight * rows + Self.rowSpacing * (rows - 1)
        return NSSize(width: NSView.noIntrinsicMetric, height: height)
    }

    override func layout() {
        super.layout()
        let padding = Self.horizontalPadding
        let rowHeight = Self.rowHeight
        let control = Self.controlHeight
        let icon = Self.iconSize
        hairlineView.frame = CGRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1)

        let topRowY = bounds.height - Self.verticalPadding - rowHeight
        let controlY = topRowY + (rowHeight - control) / 2
        let iconY = topRowY + (rowHeight - icon) / 2

        // Left to right: chevron, then the find field.
        disclosureButton.frame = CGRect(x: padding - 2, y: iconY, width: icon, height: icon)
        let fieldX = disclosureButton.frame.maxX + 4

        // Right to left: close, wrap, next, previous, count — the find field takes what is left.
        closeButton.frame = CGRect(x: bounds.width - padding - icon, y: iconY, width: icon, height: icon)
        wrapAroundButton.frame = CGRect(x: closeButton.frame.minX - 4 - icon, y: iconY, width: icon, height: icon)
        nextButton.frame = CGRect(x: wrapAroundButton.frame.minX - 4 - icon, y: iconY, width: icon, height: icon)
        previousButton.frame = CGRect(x: nextButton.frame.minX - 2 - icon, y: iconY, width: icon, height: icon)
        matchLabel.frame = CGRect(x: previousButton.frame.minX - 6 - Self.matchLabelWidth,
                                  y: topRowY + (rowHeight - 14) / 2,
                                  width: Self.matchLabelWidth,
                                  height: 14)
        let fieldWidth = max(Self.minimumFieldWidth, matchLabel.frame.minX - 8 - fieldX)
        findFieldContainer.frame = CGRect(x: fieldX, y: topRowY, width: fieldWidth, height: rowHeight)

        // The options sit inside the find field's trailing edge.
        var optionX = findFieldContainer.frame.maxX - Self.optionsTrailingInset - Self.optionsWidth
        for button in [matchCaseButton, wholeWordButton, regexButton] {
            button.frame = CGRect(x: optionX, y: controlY, width: Self.optionWidth, height: control)
            optionX += Self.optionWidth + Self.optionSpacing
        }

        guard mode == .replace else { return }
        let secondRowY = topRowY - Self.rowSpacing - rowHeight
        replaceFieldContainer.frame = CGRect(x: fieldX, y: secondRowY, width: fieldWidth, height: rowHeight)
        let buttonY = secondRowY + (rowHeight - control - 2) / 2
        let buttonHeight = control + 2
        replaceButton.frame = CGRect(x: replaceFieldContainer.frame.maxX + 8, y: buttonY, width: 64, height: buttonHeight)
        replaceAllButton.frame = CGRect(x: replaceButton.frame.maxX + 6, y: buttonY, width: 84, height: buttonHeight)
    }

    func focusFindField(selecting selection: String? = nil) {
        if let selection, !selection.isEmpty {
            findField.stringValue = selection
        }
        onFindTextChanged?(findField.stringValue)
        // Defer first-responder so a host/menu handler that runs after opening the panel
        // (or the key event that triggered it) cannot steal focus back to the editor.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.window?.makeFirstResponder(self.findField)
            if let selection, !selection.isEmpty {
                self.findField.currentEditor()?.selectedRange = NSRange(location: 0, length: selection.utf16.count)
            } else if !self.findField.stringValue.isEmpty {
                self.findField.currentEditor()?.selectAll(nil)
            }
        }
    }

    func setMode(_ mode: FindPanelMode) {
        self.mode = mode
    }

    var findText: String { findField.stringValue }
    var replaceText: String { replaceField.stringValue }

    @objc private func findFieldChanged() {
        onFindTextChanged?(findField.stringValue)
    }

    @objc private func replaceFieldChanged() {
        onReplaceTextChanged?(replaceField.stringValue)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.cancelOperation(_:)):
            onClose?()
            return true
        case #selector(NSResponder.insertNewline(_:)) where control === findField:
            let shiftHeld = NSApp.currentEvent?.modifierFlags.contains(.shift) ?? false
            if shiftHeld {
                onPrevious?()
            } else {
                onNext?()
            }
            return true
        case #selector(NSResponder.insertNewline(_:)) where control === replaceField:
            // Return in the replace field replaces the current match and moves on, like IntelliJ.
            if hasMatches {
                onReplace?()
            }
            return true
        default:
            return false
        }
    }

    @objc private func disclosureClicked() {
        mode = mode == .find ? .replace : .find
        onModeChanged?(mode)
        if mode == .replace {
            window?.makeFirstResponder(replaceField)
        }
    }

    @objc private func previousClicked() { onPrevious?() }
    @objc private func nextClicked() { onNext?() }
    @objc private func replaceClicked() { onReplace?() }
    @objc private func replaceAllClicked() { onReplaceAll?() }
    @objc private func closeClicked() { onClose?() }

    @objc private func matchCaseChanged() {
        onMatchCaseChanged?(matchCaseButton.state == .on)
    }

    @objc private func wholeWordChanged() {
        onWholeWordChanged?(wholeWordButton.state == .on)
    }

    @objc private func wrapAroundChanged() {
        onWrapAroundChanged?(wrapAroundButton.state == .on)
    }

    @objc private func regexChanged() {
        onUsesRegularExpressionChanged?(regexButton.state == .on)
    }
}

/// A borderless text field inside a token-colored, rounded container — the replacement for a
/// system bezeled/bordered `NSTextField`. Its border brightens to the theme's accent color while
/// the field is focused, tracked via first-responder notifications, and turns to ``errorColor``
/// while that is set.
private final class FindPanelFieldContainer: NSView {
    /// Room reserved at the trailing edge for controls drawn over the container (the options).
    var trailingInset: CGFloat = 0 {
        didSet { needsLayout = true }
    }
    var errorColor: NSColor? {
        didSet { updateBorder() }
    }

    private let field: NSTextField
    private var isFocused = false
    private var borderColor: NSColor = .separatorColor
    private var accentColor: NSColor = .controlAccentColor

    init(field: NSTextField) {
        self.field = field
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.borderWidth = 1
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 12)
        field.lineBreakMode = .byClipping
        field.cell?.usesSingleLineMode = true
        field.cell?.isScrollable = true
        addSubview(field)
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(didBeginEditing),
                                               name: NSControl.textDidBeginEditingNotification,
                                               object: field)
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(didEndEditing),
                                               name: NSControl.textDidEndEditingNotification,
                                               object: field)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    override func layout() {
        super.layout()
        // While hidden (e.g. the replace field in `.find` mode) this container is never given an
        // explicit frame and stays at its `.zero` initial size — insetting that would hand the
        // field a negative-size frame, which AppKit's geometry validation flags as invalid.
        let width = bounds.width - 8 - trailingInset
        guard width > 8, bounds.height > 6 else {
            field.frame = .zero
            return
        }
        // A borderless field draws its text from the top of its frame, so size the frame to one
        // line and center that, instead of filling the container.
        let lineHeight = min(bounds.height - 6, ceil(field.cell?.cellSize.height ?? 16))
        field.frame = CGRect(x: 8, y: ((bounds.height - lineHeight) / 2).rounded(), width: width, height: lineHeight)
    }

    func apply(backgroundColor: NSColor, borderColor: NSColor, accentColor: NSColor, textColor: NSColor, placeholderColor: NSColor) {
        self.borderColor = borderColor
        self.accentColor = accentColor
        layer?.backgroundColor = backgroundColor.cgColor
        field.textColor = textColor
        if let placeholder = field.placeholderString {
            field.placeholderAttributedString = NSAttributedString(
                string: placeholder,
                attributes: [.foregroundColor: placeholderColor, .font: field.font ?? .systemFont(ofSize: 12)]
            )
        }
        updateBorder()
    }

    @objc private func didBeginEditing() {
        isFocused = true
        updateBorder()
    }

    @objc private func didEndEditing() {
        isFocused = false
        updateBorder()
    }

    private func updateBorder() {
        let color = errorColor ?? (isFocused ? accentColor : borderColor)
        layer?.borderColor = color.cgColor
    }
}

/// Shared chrome of the bar's flat buttons: no bezel, a small rounded layer that fills on hover,
/// and a dimmed look while disabled.
private class FindPanelFlatButton: NSButton {
    /// Color of the hover fill and of a hovered icon.
    var hoverColor: NSColor = .labelColor {
        didSet { refresh() }
    }
    private(set) var isHovering = false
    private var trackingArea: NSTrackingArea?

    override var isEnabled: Bool {
        didSet {
            alphaValue = isEnabled ? 1 : 0.4
            if !isEnabled { isHovering = false }
            refresh()
        }
    }

    init() {
        super.init(frame: .zero)
        isBordered = false
        bezelStyle = .regularSquare
        focusRingType = .none
        imagePosition = .imageOnly
        wantsLayer = true
        layer?.cornerRadius = 5
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Subclasses repaint their layer and content here.
    func refresh() {}

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: bounds,
                                  options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard isEnabled else { return }
        isHovering = true
        refresh()
    }

    override func mouseExited(with event: NSEvent) {
        isHovering = false
        refresh()
    }

    /// Clicking must not pull focus out of the find field while the user is typing.
    override var acceptsFirstResponder: Bool { false }
}

/// A compact, icon-only action button (disclosure/previous/next/close) with no bezel — SF Symbol
/// content tinted by ``tintColor``, brightening to ``hoverColor`` under the pointer.
private final class FindPanelIconButton: FindPanelFlatButton {
    var tintColor: NSColor = .secondaryLabelColor {
        didSet { refresh() }
    }

    init(symbolName: String, accessibilityLabel: String, toolTip: String? = nil) {
        super.init()
        setSymbol(symbolName, accessibilityLabel: accessibilityLabel)
        self.toolTip = toolTip ?? accessibilityLabel
        refresh()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setSymbol(_ symbolName: String, accessibilityLabel: String) {
        let configuration = NSImage.SymbolConfiguration(pointSize: 11, weight: .medium)
        image = NSImage(systemSymbolName: symbolName, accessibilityDescription: accessibilityLabel)?
            .withSymbolConfiguration(configuration)
        imageScaling = .scaleProportionallyDown
        setAccessibilityLabel(accessibilityLabel)
    }

    override func refresh() {
        contentTintColor = isHovering ? hoverColor : tintColor
        layer?.backgroundColor = isHovering ? hoverColor.withAlphaComponent(0.12).cgColor : nil
    }
}

/// An on/off option (Match Case, Whole Word, Regex, Wrap Around): muted while off; on, its glyph
/// takes ``accentColor`` over a faint accent fill, like the option chips in IntelliJ and Zed.
private final class FindPanelToggleButton: FindPanelFlatButton {
    var accentColor: NSColor = .controlAccentColor {
        didSet { refresh() }
    }
    var mutedColor: NSColor = .secondaryLabelColor {
        didSet { refresh() }
    }

    override var state: NSControl.StateValue {
        didSet { refresh() }
    }

    private let label: String?
    private let underlined: Bool

    init(title: String, accessibilityLabel: String, underlined: Bool = false) {
        label = title
        self.underlined = underlined
        super.init()
        imagePosition = .noImage
        commonInit(accessibilityLabel: accessibilityLabel)
    }

    init(symbolName: String, accessibilityLabel: String) {
        label = nil
        underlined = false
        super.init()
        let configuration = NSImage.SymbolConfiguration(pointSize: 11, weight: .medium)
        image = NSImage(systemSymbolName: symbolName, accessibilityDescription: accessibilityLabel)?
            .withSymbolConfiguration(configuration)
        imageScaling = .scaleProportionallyDown
        commonInit(accessibilityLabel: accessibilityLabel)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func commonInit(accessibilityLabel: String) {
        setButtonType(.pushOnPushOff)
        setAccessibilityLabel(accessibilityLabel)
        toolTip = accessibilityLabel
        refresh()
    }

    override func refresh() {
        let isOn = state == .on
        let color = isOn ? accentColor : (isHovering ? hoverColor : mutedColor)
        contentTintColor = color
        if let label {
            let style = NSMutableParagraphStyle()
            style.alignment = .center
            var attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold),
                .foregroundColor: color,
                .paragraphStyle: style
            ]
            if underlined {
                attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
            }
            attributedTitle = NSAttributedString(string: label, attributes: attributes)
        }
        if isOn {
            layer?.backgroundColor = accentColor.withAlphaComponent(0.22).cgColor
        } else {
            layer?.backgroundColor = isHovering ? hoverColor.withAlphaComponent(0.12).cgColor : nil
        }
    }
}

/// A titled action (Replace, Replace All) drawn as a small outlined button in the bar's colors,
/// in place of a system push button.
private final class FindPanelTextButton: FindPanelFlatButton {
    var textColor: NSColor = .labelColor {
        didSet { refresh() }
    }
    var borderColor: NSColor = .separatorColor {
        didSet { refresh() }
    }
    var fillColor: NSColor = .clear {
        didSet { refresh() }
    }

    private let label: String

    init(title: String, accessibilityLabel: String) {
        label = title
        super.init()
        imagePosition = .noImage
        layer?.borderWidth = 1
        setAccessibilityLabel(accessibilityLabel)
        refresh()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func refresh() {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        attributedTitle = NSAttributedString(string: label, attributes: [
            .font: NSFont.systemFont(ofSize: 11.5),
            .foregroundColor: textColor,
            .paragraphStyle: style
        ])
        layer?.borderColor = borderColor.cgColor
        layer?.backgroundColor = (isHovering ? textColor.withAlphaComponent(0.1) : fillColor).cgColor
    }
}

final class FindPanelTextField: NSTextField {
    var onReturn: ((Bool) -> Void)?
    var onEscape: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76 {
            onReturn?(event.modifierFlags.contains(.shift))
            return
        }
        if event.keyCode == 53 {
            onEscape?()
            return
        }
        super.keyDown(with: event)
    }
}
