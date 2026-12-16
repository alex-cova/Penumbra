import Foundation
@preconcurrency import AppKit

enum TreeSitterSyntaxHighlighterError: LocalizedError {
    case cancelled
    case operationDeallocated
    case syntaxTreeNotReady
    /// The buffer changed after the request was made, so the line's byte range no longer matches it.
    case textChanged

    var errorDescription: String? {
        switch self {
        case .cancelled:
            return "Operation was cancelled"
        case .operationDeallocated:
            return "The operation was deallocated"
        case .syntaxTreeNotReady:
            return "The syntax tree was being reparsed"
        case .textChanged:
            return "The text changed while the line was being highlighted"
        }
    }
}

final class TreeSitterSyntaxHighlighter: LineSyntaxHighlighter, @unchecked Sendable {
    var theme: Theme = DefaultTheme.placeholder
    var usesCaptureTables = false
    var kern: CGFloat = 0
    var canHighlight: Bool {
        languageMode.canHighlight
    }
    var canEventuallyHighlight: Bool {
        languageMode.highlightsQueryAvailable
    }
    var isHighlighting: Bool {
        guard let operation = currentOperation else {
            return false
        }
        return !operation.isFinished && !operation.isCancelled
    }

    /// Host-supplied highlights painted over the tree-sitter colours, when set.
    var semanticHighlights: SemanticHighlightStore?

    private let stringView: StringView
    private let languageMode: TreeSitterInternalLanguageMode
    private let operationQueue: OperationQueue
    private var currentOperation: Operation?
    /// Set by the latest highlight pass. Callers skip a re-typeset when the colours did not change.
    private(set) var lastHighlightChangedAttributes = true
    private(set) var lastSyncHighlightWasComplete = true

    init(stringView: StringView, languageMode: TreeSitterInternalLanguageMode, operationQueue: OperationQueue) {
        self.stringView = stringView
        self.languageMode = languageMode
        self.operationQueue = operationQueue
    }

    func syntaxHighlight(_ input: LineSyntaxHighlighterInput) {
        guard let captures = languageMode.capturesIfReady(in: input.byteRange) else {
            lastSyncHighlightWasComplete = false
            lastHighlightChangedAttributes = false
            return
        }
        lastSyncHighlightWasComplete = true
        apply(captures, to: input)
    }

    private func apply(_ captures: [TreeSitterCapture], to input: LineSyntaxHighlighterInput) {
        let tokens = self.tokens(for: captures, localTo: input.byteRange)
        lastHighlightChangedAttributes = applyHighlights(tokens, to: input)
    }

    /// Repaints the line from scratch: the syntax-owned attributes go back to the theme defaults
    /// before the tokens are applied. A colour-only refresh (`LineController.invalidateSyntaxColorsOnly`)
    /// keeps the previous pass's attributes, so without this reset a capture that went away — a
    /// `## heading` whose `#`s were deleted, a comment that was closed — would leave its colour and
    /// font on the line. Returns whether the line's attributes changed.
    private func applyHighlights(_ tokens: [TreeSitterSyntaxHighlightToken], to input: LineSyntaxHighlighterInput) -> Bool {
        let attributedString = input.attributedString
        if input.hasOnlyDefaultAttributes {
            let colorsChanged = setAttributes(for: tokens, on: attributedString)
            let semanticChanged = applySemanticHighlights(to: input)
            return colorsChanged || semanticChanged
        }
        let before = NSAttributedString(attributedString: attributedString)
        resetSyntaxAttributes(on: attributedString)
        setAttributes(for: tokens, on: attributedString)
        applySemanticHighlights(to: input)
        return !attributedString.isEqual(to: before)
    }

    private func resetSyntaxAttributes(on attributedString: NSMutableAttributedString) {
        let range = NSRange(location: 0, length: attributedString.length)
        guard range.length > 0 else {
            return
        }
        attributedString.beginEditing()
        attributedString.addAttributes([.foregroundColor: theme.textColor, .font: theme.font], range: range)
        attributedString.removeAttribute(TokenDecoration.key, range: range)
        attributedString.removeAttribute(.shadow, range: range)
        attributedString.removeAttribute(.isBold, range: range)
        attributedString.removeAttribute(.isItalic, range: range)
        attributedString.endEditing()
    }

    func syntaxHighlightFromCache(_ input: LineSyntaxHighlighterInput) -> Bool {
        guard let captures = languageMode.cachedCapturesIfReady(in: input.byteRange) else {
            return false
        }
        apply(captures, to: input)
        return true
    }

    func syntaxHighlight(_ input: LineSyntaxHighlighterInput, completion: @escaping AsyncCallback) {
        // `input.byteRange` is where the line was now. An edit elsewhere (an undo above the line)
        // moves it without changing the line's text, so nothing cancels this request; its tokens
        // would then be placed against the old range and land shifted. Checked again on main.
        let generation = stringView.contentGeneration
        let operation = BlockOperation()
        operation.addExecutionBlock { [weak operation, weak self] in
            guard let operation = operation, let self = self else {
                DispatchQueue.main.async {
                    completion(.failure(TreeSitterSyntaxHighlighterError.operationDeallocated))
                }
                return
            }
            guard !operation.isCancelled else {
                DispatchQueue.main.async {
                    completion(.failure(TreeSitterSyntaxHighlighterError.cancelled))
                }
                return
            }
            guard let captures = self.languageMode.capturesIfReady(in: input.byteRange) else {
                // Succeeding here would leave the line in `theme.textColor`, marked highlighted.
                DispatchQueue.main.async {
                    completion(.failure(TreeSitterSyntaxHighlighterError.syntaxTreeNotReady))
                }
                return
            }
            let tokens = self.tokens(for: captures, localTo: input.byteRange)
            if !operation.isCancelled {
                DispatchQueue.main.async {
                    if self.stringView.contentGeneration != generation {
                        completion(.failure(TreeSitterSyntaxHighlighterError.textChanged))
                    } else if !operation.isCancelled {
                        self.lastHighlightChangedAttributes = self.applyHighlights(tokens, to: input)
                        completion(.success(()))
                    } else {
                        completion(.failure(TreeSitterSyntaxHighlighterError.cancelled))
                    }
                }
            } else {
                DispatchQueue.main.async {
                    completion(.failure(TreeSitterSyntaxHighlighterError.cancelled))
                }
            }
        }
        currentOperation = operation
        operationQueue.addOperation(operation)
    }

    func cancel() {
        currentOperation?.cancel()
        currentOperation = nil
    }
}

extension TreeSitterSyntaxHighlighter {
    /// The font a token derives its bold/italic variant from. A token with no font of its own inherits
    /// whatever is already applied at its location, so a capture nested in a larger one (`**bold**`
    /// inside a `# heading`) keeps the enclosing size instead of snapping back to the body font.
    /// Captures arrive outermost-first, and the syntax attributes are reset before every pass, so
    /// `currentFont` is always the enclosing capture's font, never a stale one.
    static func baseFont(tokenFont: NSFont?, currentFont: NSFont?, defaultFont: NSFont) -> NSFont {
        tokenFont ?? currentFont ?? defaultFont
    }
}

private extension TreeSitterSyntaxHighlighter {
    /// Overlay semantic colors and decorations without changing font metrics.
    /// Missing channels leave the syntax style in place.
    @discardableResult
    func applySemanticHighlights(to input: LineSyntaxHighlighterInput) -> Bool {
        guard let store = semanticHighlights, !store.isEmpty else { return false }
        let lineStart = input.byteRange.lowerBound.utf16Length
        let lineRange = NSRange(location: lineStart, length: input.attributedString.length)
        let matches = store.highlights(intersecting: lineRange)
        guard !matches.isEmpty else { return false }
        var changed = false
        input.attributedString.beginEditing()
        let palette = theme as? PaletteTheme
        let language = languageMode.themeLanguage
        for highlight in matches {
            guard let overlap = highlight.range.intersection(lineRange), overlap.length > 0 else { continue }
            let local = NSRange(location: overlap.location - lineStart, length: overlap.length)
            let name = highlight.highlightName
            let color = palette.map { $0.textColor(for: name, language: language) } ?? theme.textColor(for: name)
            if let color, !Self.attribute(attributedString: input.attributedString, key: .foregroundColor, equals: color, in: local) {
                input.attributedString.addAttribute(.foregroundColor, value: color, range: local)
                changed = true
            }
            if let decoration = palette?.decoration(for: name, language: language, foreground: color) {
                input.attributedString.enumerateAttribute(TokenDecoration.key, in: local) { value, range, _ in
                    let syntax = value as? TokenDecoration
                    let merged = TokenDecoration(
                        background: decoration.background ?? syntax?.background,
                        effect: decoration.effect ?? syntax?.effect,
                        color: decoration.effect == nil ? syntax?.color ?? decoration.color : decoration.color
                    )
                    if syntax != merged {
                        input.attributedString.addAttribute(TokenDecoration.key, value: merged, range: range)
                        changed = true
                    }
                }
            }
        }
        input.attributedString.endEditing()
        return changed
    }

    @discardableResult
    private func setAttributes(for tokens: [TreeSitterSyntaxHighlightToken], on attributedString: NSMutableAttributedString) -> Bool {
        attributedString.beginEditing()
        var changed = false
        let defaultFont = theme.font
        for token in coalesce(tokens) {
            // A result computed off the main thread can arrive after the line changed; a range
            // outside the string would raise NSRangeException.
            guard token.range.location >= 0, token.range.upperBound <= attributedString.length else {
                continue
            }
            if let decoration = token.decoration {
                attributedString.addAttribute(TokenDecoration.key, value: decoration, range: token.range)
                changed = true
            }
            if token.fontTraits.isEmpty && token.font == nil {
                if let foregroundColor = token.textColor,
                   !Self.attribute(attributedString: attributedString, key: .foregroundColor, equals: foregroundColor, in: token.range) {
                    attributedString.addAttribute(.foregroundColor, value: foregroundColor, range: token.range)
                    changed = true
                }
                if let shadow = token.shadow,
                   !Self.attribute(attributedString: attributedString, key: .shadow, equals: shadow, in: token.range) {
                    attributedString.addAttribute(.shadow, value: shadow, range: token.range)
                    changed = true
                }
                continue
            }
            var attributes: [NSAttributedString.Key: Any] = [:]
            if let foregroundColor = token.textColor {
                attributes[.foregroundColor] = foregroundColor
            }
            if let shadow = token.shadow {
                attributes[.shadow] = shadow
            }
            if token.fontTraits.contains(.bold) {
                attributedString.addAttribute(.isBold, value: true, range: token.range)
            }
            if token.fontTraits.contains(.italic) {
                attributedString.addAttribute(.isItalic, value: true, range: token.range)
            }
            var symbolicTraits: NSFontDescriptor.SymbolicTraits = []
            if let isBold = attributedString.attribute(.isBold, at: token.range.location, effectiveRange: nil) as? Bool, isBold {
                symbolicTraits.insert(.bold)
            }
            if let isItalic = attributedString.attribute(.isItalic, at: token.range.location, effectiveRange: nil) as? Bool, isItalic {
                symbolicTraits.insert(.italic)
            }
            let currentFont = attributedString.attribute(.font, at: token.range.location, effectiveRange: nil) as? NSFont
            let baseFont = Self.baseFont(tokenFont: token.font, currentFont: currentFont, defaultFont: defaultFont)
            let newFont: NSFont
            if !symbolicTraits.isEmpty {
                newFont = DerivedFontCache.font(baseFont, traits: symbolicTraits)
            } else {
                newFont = baseFont
            }
            if newFont != currentFont {
                attributes[.font] = newFont
            }
            var filtered: [NSAttributedString.Key: Any] = [:]
            for (key, value) in attributes where !Self.attribute(
                attributedString: attributedString, key: key, equals: value, in: token.range
            ) {
                filtered[key] = value
            }
            if !filtered.isEmpty {
                attributedString.addAttributes(filtered, range: token.range)
                changed = true
            }
        }
        attributedString.endEditing()
        return changed
    }

    /// True when every character in `range` already has `value` for `key`.
    private static func attribute(
        attributedString: NSAttributedString,
        key: NSAttributedString.Key,
        equals value: Any,
        in range: NSRange
    ) -> Bool {
        guard range.location >= 0, range.length > 0, NSMaxRange(range) <= attributedString.length else {
            return false
        }
        let expected = value as AnyObject
        var location = range.location
        while location < NSMaxRange(range) {
            var effective = NSRange()
            guard let existing = attributedString.attribute(key, at: location, effectiveRange: &effective) else {
                return false
            }
            if !(existing as AnyObject).isEqual(expected) {
                return false
            }
            if effective.upperBound <= location {
                return false
            }
            location = effective.upperBound
        }
        return true
    }

    private func coalesce(_ tokens: [TreeSitterSyntaxHighlightToken]) -> [TreeSitterSyntaxHighlightToken] {
        guard var current = tokens.first else {
            return []
        }
        var result: [TreeSitterSyntaxHighlightToken] = []
        result.reserveCapacity(tokens.count)
        for token in tokens.dropFirst() {
            if current.hasSameStyle(as: token), token.range.location <= current.upperBound {
                current = current.merging(token)
            } else {
                result.append(current)
                current = token
            }
        }
        result.append(current)
        return result
    }

    private func tokens(for captures: [TreeSitterCapture], localTo localRange: ByteRange) -> [TreeSitterSyntaxHighlightToken] {
        var tokens: [TreeSitterSyntaxHighlightToken] = []
        tokens.reserveCapacity(captures.count)
        let currentTheme = theme
        let palette = usesCaptureTables ? currentTheme as? PaletteTheme : nil
        var table: PaletteTheme.CaptureTable?
        for capture in captures where capture.byteRange.overlaps(localRange) {
            // We highlight each line separately but a capture may extend beyond a line,
            // e.g. an unterminated string, so we need to cap the start and end location
            // to ensure it's within the line.
            let cappedStartByte = max(capture.byteRange.lowerBound, localRange.lowerBound)
            let cappedEndByte = min(capture.byteRange.upperBound, localRange.upperBound)
            let length = cappedEndByte - cappedStartByte
            let cappedRange = ByteRange(location: cappedStartByte - localRange.lowerBound, length: length)
            if !cappedRange.isEmpty {
                let token: TreeSitterSyntaxHighlightToken
                if let palette, let catalog = capture.catalog {
                    let active: PaletteTheme.CaptureTable
                    if let table, table.catalog === catalog {
                        active = table
                    } else {
                        active = palette.captureTable(for: catalog)
                        table = active
                    }
                    let style = active.styles[Int(capture.index)]
                    token = TreeSitterSyntaxHighlightToken(
                        range: NSRange(cappedRange), textColor: style.foreground, shadow: nil,
                        font: style.font, fontTraits: style.traits, decoration: style.decoration
                    )
                } else {
                    token = Self.namedToken(for: capture, range: NSRange(cappedRange), theme: currentTheme)
                }
                if !token.isEmpty {
                    tokens.append(token)
                }
            }
        }
        return tokens
    }

    private static func namedToken(for capture: TreeSitterCapture, range: NSRange, theme: Theme) -> TreeSitterSyntaxHighlightToken {
        let palette = theme as? PaletteTheme
        let language = capture.catalog?.language
        let textColor = palette.map { $0.textColor(for: capture.name, language: language) }
            ?? theme.textColor(for: capture.name)
        let traits = palette?.fontTraits(for: capture.name, language: language) ?? theme.fontTraits(for: capture.name)
        return TreeSitterSyntaxHighlightToken(
            range: range, textColor: textColor, shadow: theme.shadow(for: capture.name),
            font: theme.font(for: capture.name), fontTraits: traits,
            decoration: palette?.decoration(for: capture.name, language: language, foreground: textColor)
        )
    }
}

private extension NSFont {
    func withSymbolicTraits(_ symbolicTraits: NSFontDescriptor.SymbolicTraits) -> NSFont? {
        let newFontDescriptor = fontDescriptor.withSymbolicTraits(symbolicTraits)
        return NSFont(descriptor: newFontDescriptor, size: pointSize)
    }
}

enum DerivedFontCache {
    // Keyed by the font itself, not its address: an `ObjectIdentifier` doesn't retain, so a
    // deallocated font's address could be reused by a different one and return the wrong derivation.
    // Bounded: each key retains its base font, so an unbounded map would pin every distinct theme
    // font ever seen. Realistic use is a handful of (base, traits) pairs; past the cap the map is
    // flushed and derivations (cheap descriptor operations) are rebuilt on demand.
    static let maxEntries = 64

    private struct Key: Hashable {
        let base: NSFont
        let traits: Int
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var fonts: [Key: NSFont] = [:]

    static func font(_ base: NSFont, traits: NSFontDescriptor.SymbolicTraits) -> NSFont {
        let key = Key(base: base, traits: Int(traits.rawValue))
        lock.lock()
        if let cached = fonts[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()
        let derived = base.withSymbolicTraits(traits) ?? base
        lock.lock()
        if fonts[key] == nil, fonts.count >= maxEntries {
            fonts.removeAll(keepingCapacity: true)
        }
        fonts[key] = derived
        lock.unlock()
        return derived
    }

    static var countForTesting: Int {
        lock.lock()
        defer { lock.unlock() }
        return fonts.count
    }
}
