import AppKit
import Foundation
import Penumbra
import PenumbraLanguages

/// How an HTTP response body is syntax-highlighted based on its `Content-Type` header.
enum HTTPResponseContentKind: Equatable, Sendable {
    case treeSitter(String)
    case protobuf
    case formURLEncoded
    case eventStream
    case plain
}

/// One colored / styled UTF-16 span produced by `HTTPResponseHighlighter`.
struct HTTPResponseHighlightSpan: @unchecked Sendable {
    let range: NSRange
    let foregroundColor: NSColor?
    let isBold: Bool
    let isItalic: Bool
}

/// Header and body ranges split from a formatted `.response(String)` log entry without mutating characters.
struct HTTPResponseSections: Equatable, Sendable {
    let headerRange: NSRange
    let bodyRange: NSRange?
    let contentType: String?
}

/// Highlights an HTTP response's status line, response headers, and Content-Type-matched body while
/// preserving the exact UTF-16 characters so `HTTPJSONInspect` click offsets remain exact.
enum HTTPResponseHighlighter {
    /// Bodies up to this UTF-16 length highlight synchronously on render so normal responses show with no flash.
    static let maxSyncBodyUTF16 = 128_000
    /// Bodies between `maxSyncBodyUTF16` and this cap render plain immediately, then highlight off the main actor.
    static let maxAsyncBodyUTF16 = 512_000

    struct PendingAsyncBody: Sendable {
        let body: String
        let kind: HTTPResponseContentKind
        let localRange: NSRange
    }

    struct RenderResult {
        let attributedString: NSAttributedString
        let pendingAsyncBody: PendingAsyncBody?
    }

    /// Highlights a formatted `.response(String)` entry.
    static func highlightResponse(
        _ text: String,
        font: NSFont,
        theme: PaletteTheme,
        defaultForeground: NSColor = IDEAppearance.NSToken.foreground,
        maxSyncBodyUTF16: Int = maxSyncBodyUTF16,
        maxAsyncBodyUTF16: Int = maxAsyncBodyUTF16
    ) -> RenderResult {
        let result = NSMutableAttributedString(string: text, attributes: [
            .font: font,
            .foregroundColor: defaultForeground
        ])
        guard !text.isEmpty else {
            return RenderResult(attributedString: result, pendingAsyncBody: nil)
        }

        let sections = split(text)
        let headerSpans = headerSpans(in: text, range: sections.headerRange, theme: theme)
        apply(spans: headerSpans, offset: 0, to: result, baseFont: font)

        guard let bodyRange = sections.bodyRange, bodyRange.length > 0 else {
            return RenderResult(attributedString: result, pendingAsyncBody: nil)
        }

        let kind = contentKind(forContentType: sections.contentType)
        guard kind != .plain else {
            return RenderResult(attributedString: result, pendingAsyncBody: nil)
        }

        let body = (text as NSString).substring(with: bodyRange)
        guard !isBinaryPlaceholder(body) else {
            return RenderResult(attributedString: result, pendingAsyncBody: nil)
        }

        if bodyRange.length <= maxSyncBodyUTF16 {
            let spans = bodySpans(for: body, kind: kind, theme: theme)
            apply(spans: spans, offset: bodyRange.location, to: result, baseFont: font)
            return RenderResult(attributedString: result, pendingAsyncBody: nil)
        }

        if bodyRange.length <= maxAsyncBodyUTF16 {
            return RenderResult(
                attributedString: result,
                pendingAsyncBody: PendingAsyncBody(body: body, kind: kind, localRange: bodyRange)
            )
        }

        return RenderResult(attributedString: result, pendingAsyncBody: nil)
    }

    /// Splits a formatted HTTP response into header and body UTF-16 ranges and reads `Content-Type`.
    static func split(_ text: String) -> HTTPResponseSections {
        let ns = text as NSString
        let totalLength = ns.length
        guard totalLength > 0 else {
            return HTTPResponseSections(headerRange: NSRange(location: 0, length: 0), bodyRange: nil, contentType: nil)
        }

        let lfRange = ns.range(of: "\n\n")
        let crlfRange = ns.range(of: "\r\n\r\n")
        let separator: NSRange?
        switch (lfRange.location != NSNotFound, crlfRange.location != NSNotFound) {
        case (true, true):
            separator = lfRange.location <= crlfRange.location ? lfRange : crlfRange
        case (true, false):
            separator = lfRange
        case (false, true):
            separator = crlfRange
        case (false, false):
            separator = nil
        }

        let headerRange: NSRange
        let bodyRange: NSRange?
        if let separator {
            headerRange = NSRange(location: 0, length: separator.location)
            let bodyStart = NSMaxRange(separator)
            bodyRange = bodyStart < totalLength
                ? NSRange(location: bodyStart, length: totalLength - bodyStart)
                : nil
        } else {
            headerRange = NSRange(location: 0, length: totalLength)
            bodyRange = nil
        }

        let contentType = extractContentType(in: ns, headerRange: headerRange)
        return HTTPResponseSections(headerRange: headerRange, bodyRange: bodyRange, contentType: contentType)
    }

    /// Maps an HTTP `Content-Type` header value to its highlighting mode.
    static func contentKind(forContentType contentType: String?) -> HTTPResponseContentKind {
        guard let contentType else { return .plain }
        if HTTPProtobuf.isProtobuf(contentType: contentType) {
            return .protobuf
        }
        let essence = contentType
            .split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)[0]
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !essence.isEmpty else { return .plain }

        switch essence {
        case "application/json", "text/json",
             "application/ndjson", "application/x-ndjson",
             "application/jsonl", "application/jsonlines",
             "application/json-seq":
            return .treeSitter("json")
        case "text/html", "application/xhtml+xml":
            return .treeSitter("html")
        case "application/xml", "text/xml", "image/svg+xml",
             "application/rss+xml", "application/atom+xml", "application/soap+xml":
            return .treeSitter("xml")
        case "application/javascript", "text/javascript", "application/x-javascript",
             "application/ecmascript", "text/ecmascript":
            return .treeSitter("javascript")
        case "application/typescript", "text/typescript", "application/x-typescript":
            return .treeSitter("typescript")
        case "text/css":
            return .treeSitter("css")
        case "application/yaml", "text/yaml", "application/x-yaml", "text/x-yaml":
            return .treeSitter("yaml")
        case "application/toml", "text/toml":
            return .treeSitter("toml")
        case "application/graphql":
            return .treeSitter("graphql")
        case "text/markdown", "text/x-markdown":
            return .treeSitter("markdown")
        case "application/sql", "text/sql", "text/x-sql":
            return .treeSitter("sql")
        case "application/x-sh", "text/x-sh", "application/x-shellscript", "text/x-shellscript":
            return .treeSitter("shell")
        case "text/x-diff", "text/x-patch":
            return .treeSitter("diff")
        case "application/x-www-form-urlencoded":
            return .formURLEncoded
        case "text/event-stream":
            return .eventStream
        case "text/x-python", "application/x-python-code":
            return .treeSitter("python")
        case "text/x-java-source", "text/x-java":
            return .treeSitter("java")
        case "text/x-swift":
            return .treeSitter("swift")
        case "text/x-go":
            return .treeSitter("go")
        case "text/x-rust":
            return .treeSitter("rust")
        case "text/x-c", "text/x-csrc", "text/x-chdr":
            return .treeSitter("c")
        case "text/x-c++", "text/x-c++src", "text/x-c++hdr":
            return .treeSitter("cpp")
        case "text/x-ruby", "application/x-ruby":
            return .treeSitter("ruby")
        case "text/x-php", "text/x-php-source", "application/x-php":
            return .treeSitter("php")
        case "text/x-kotlin":
            return .treeSitter("kotlin")
        case "text/x-scala":
            return .treeSitter("scala")
        case "text/x-lua":
            return .treeSitter("lua")
        case "text/x-csharp":
            return .treeSitter("csharp")
        default:
            if essence.hasSuffix("+json") { return .treeSitter("json") }
            if essence.hasSuffix("+xml") { return .treeSitter("xml") }
            if essence.hasSuffix("+yaml") { return .treeSitter("yaml") }
            return .plain
        }
    }

    /// Computes highlight spans for a body substring. Safe to call off the main actor.
    static func bodySpans(
        for body: String,
        kind: HTTPResponseContentKind,
        theme: PaletteTheme
    ) -> [HTTPResponseHighlightSpan] {
        guard !body.isEmpty, !isBinaryPlaceholder(body) else { return [] }
        switch kind {
        case .treeSitter(let identifier):
            return treeSitterSpans(for: body, languageIdentifier: identifier, theme: theme)
        case .protobuf:
            return protobufSpans(for: body, theme: theme)
        case .formURLEncoded:
            return formURLEncodedSpans(for: body, theme: theme)
        case .eventStream:
            return eventStreamSpans(for: body, theme: theme)
        case .plain:
            return []
        }
    }

    /// Applies highlight spans onto `attributed` at `offset`, preserving `baseFont`'s family and size.
    static func apply(
        spans: [HTTPResponseHighlightSpan],
        offset: Int,
        to attributed: NSMutableAttributedString,
        baseFont: NSFont
    ) {
        guard !spans.isEmpty else { return }
        let totalLength = attributed.length
        let boldFont = deriveFont(baseFont, bold: true, italic: false)
        let italicFont = deriveFont(baseFont, bold: false, italic: true)
        let boldItalicFont = deriveFont(baseFont, bold: true, italic: true)

        attributed.beginEditing()
        for span in spans {
            let range = NSRange(location: offset + span.range.location, length: span.range.length)
            guard range.location >= 0, range.length > 0, NSMaxRange(range) <= totalLength else {
                continue
            }
            if let color = span.foregroundColor {
                attributed.addAttribute(.foregroundColor, value: color, range: range)
            }
            if span.isBold && span.isItalic {
                attributed.addAttribute(.font, value: boldItalicFont, range: range)
            } else if span.isBold {
                attributed.addAttribute(.font, value: boldFont, range: range)
            } else if span.isItalic {
                attributed.addAttribute(.font, value: italicFont, range: range)
            }
        }
        attributed.endEditing()
    }

    /// True for `HTTPClient.formatResponse`'s `<N bytes of binary data>` fallback line.
    static func isBinaryPlaceholder(_ body: String) -> Bool {
        body.hasPrefix("<") && body.hasSuffix(" bytes of binary data>")
    }

    // MARK: - Header highlighting

    static func headerSpans(
        in text: String,
        range headerRange: NSRange,
        theme: PaletteTheme
    ) -> [HTTPResponseHighlightSpan] {
        guard headerRange.length > 0 else { return [] }
        let ns = text as NSString
        var spans: [HTTPResponseHighlightSpan] = []

        let versionColor = theme.textColor(for: "keyword", language: "http") ?? theme.textColor
        let nameColor = theme.textColor(for: "property", language: "http") ?? theme.textColor
        let delimiterColor = theme.textColor(for: "punctuation.delimiter", language: "http") ?? theme.textColor
        let valueColor = theme.textColor(for: "string", language: "http") ?? theme.textColor

        var lineIndex = 0
        forEachLine(in: ns, range: headerRange) { lineRange in
            defer { lineIndex += 1 }
            guard lineRange.length > 0 else { return }

            if lineIndex == 0,
               let statusSpans = statusLineSpans(in: ns, lineRange: lineRange, versionColor: versionColor, theme: theme) {
                spans.append(contentsOf: statusSpans)
                return
            }

            // Header line: `Name: Value`
            let colon = findUnit(0x3A, in: ns, range: lineRange)
            guard colon != NSNotFound, colon > lineRange.location else { return }

            let nameRange = NSRange(location: lineRange.location, length: colon - lineRange.location)
            spans.append(HTTPResponseHighlightSpan(range: nameRange, foregroundColor: nameColor, isBold: false, isItalic: false))

            let colonRange = NSRange(location: colon, length: 1)
            spans.append(HTTPResponseHighlightSpan(range: colonRange, foregroundColor: delimiterColor, isBold: false, isItalic: false))

            var valueStart = colon + 1
            let lineEnd = NSMaxRange(lineRange)
            while valueStart < lineEnd && isHorizontalSpace(ns.character(at: valueStart)) {
                valueStart += 1
            }
            if valueStart < lineEnd {
                let valueRange = NSRange(location: valueStart, length: lineEnd - valueStart)
                spans.append(HTTPResponseHighlightSpan(range: valueRange, foregroundColor: valueColor, isBold: false, isItalic: false))
            }
        }

        return spans
    }

    private static func statusLineSpans(
        in ns: NSString,
        lineRange: NSRange,
        versionColor: NSColor,
        theme: PaletteTheme
    ) -> [HTTPResponseHighlightSpan]? {
        let lineEnd = NSMaxRange(lineRange)
        let firstSpace = findHorizontalSpace(in: ns, range: lineRange)
        guard firstSpace != NSNotFound, firstSpace > lineRange.location else { return nil }

        let versionRange = NSRange(location: lineRange.location, length: firstSpace - lineRange.location)
        let versionText = ns.substring(with: versionRange)
        guard versionText.hasPrefix("HTTP/") else { return nil }

        var codeStart = firstSpace
        while codeStart < lineEnd && isHorizontalSpace(ns.character(at: codeStart)) {
            codeStart += 1
        }
        var codeEnd = codeStart
        while codeEnd < lineEnd && isDigit(ns.character(at: codeEnd)) {
            codeEnd += 1
        }
        guard codeEnd - codeStart == 3,
              let statusCode = Int(ns.substring(with: NSRange(location: codeStart, length: 3))) else {
            return [HTTPResponseHighlightSpan(range: versionRange, foregroundColor: versionColor, isBold: false, isItalic: false)]
        }

        let codeColor = statusColor(for: statusCode, theme: theme)
        var spans = [
            HTTPResponseHighlightSpan(range: versionRange, foregroundColor: versionColor, isBold: false, isItalic: false),
            HTTPResponseHighlightSpan(range: NSRange(location: codeStart, length: 3), foregroundColor: codeColor, isBold: true, isItalic: false)
        ]

        var reasonStart = codeEnd
        while reasonStart < lineEnd && isHorizontalSpace(ns.character(at: reasonStart)) {
            reasonStart += 1
        }
        if reasonStart < lineEnd {
            let reasonRange = NSRange(location: reasonStart, length: lineEnd - reasonStart)
            spans.append(HTTPResponseHighlightSpan(range: reasonRange, foregroundColor: codeColor, isBold: false, isItalic: false))
        }
        return spans
    }

    static func statusColor(for code: Int, theme: PaletteTheme) -> NSColor {
        switch code {
        case 200..<300: return .systemGreen
        case 300..<400: return .systemBlue
        case 400..<500: return .systemOrange
        case 500..<600: return .systemRed
        default: return theme.textColor(for: "number", language: "http") ?? theme.textColor
        }
    }

    private static func extractContentType(in ns: NSString, headerRange: NSRange) -> String? {
        var found: String?
        var lineIndex = 0
        forEachLine(in: ns, range: headerRange) { lineRange in
            defer { lineIndex += 1 }
            guard found == nil, lineRange.length > 0 else { return }
            if lineIndex == 0, ns.substring(with: lineRange).hasPrefix("HTTP/") {
                return
            }
            let colon = findUnit(0x3A, in: ns, range: lineRange)
            guard colon != NSNotFound, colon > lineRange.location else { return }
            let key = ns.substring(with: NSRange(location: lineRange.location, length: colon - lineRange.location))
                .trimmingCharacters(in: .whitespaces)
            guard key.caseInsensitiveCompare("content-type") == .orderedSame else { return }
            let valueStart = colon + 1
            let valueEnd = NSMaxRange(lineRange)
            if valueStart <= valueEnd {
                found = ns.substring(with: NSRange(location: valueStart, length: valueEnd - valueStart))
                    .trimmingCharacters(in: .whitespaces)
            }
        }
        return found
    }

    // MARK: - Tree-sitter body highlighting

    private static func treeSitterSpans(
        for body: String,
        languageIdentifier: String,
        theme: PaletteTheme
    ) -> [HTTPResponseHighlightSpan] {
        guard let language = BundledLanguages.language(forIdentifier: languageIdentifier) else {
            return []
        }
        let highlighter = StringSyntaxHighlighter(
            theme: theme,
            language: language,
            languageProvider: BundledLanguageProvider()
        )
        let attributed = highlighter.syntaxHighlight(body)
        guard attributed.length > 0 else { return [] }

        var spans: [HTTPResponseHighlightSpan] = []
        let whole = NSRange(location: 0, length: attributed.length)
        attributed.enumerateAttributes(in: whole, options: []) { attrs, range, _ in
            let color = attrs[.foregroundColor] as? NSColor
            let traits = (attrs[.font] as? NSFont)?.fontDescriptor.symbolicTraits ?? []
            let isBold = traits.contains(.bold)
            let isItalic = traits.contains(.italic)
            if color != nil || isBold || isItalic {
                spans.append(HTTPResponseHighlightSpan(
                    range: range,
                    foregroundColor: color,
                    isBold: isBold,
                    isItalic: isItalic
                ))
            }
        }
        return spans
    }

    // MARK: - Protobuf decoded body highlighting

    private static func protobufSpans(for body: String, theme: PaletteTheme) -> [HTTPResponseHighlightSpan] {
        let ns = body as NSString
        let whole = NSRange(location: 0, length: ns.length)
        let commentColor = theme.textColor(for: "comment") ?? theme.textColor
        let propertyColor = theme.textColor(for: "property") ?? theme.textColor
        let stringColor = theme.textColor(for: "string") ?? theme.textColor
        let numberColor = theme.textColor(for: "number") ?? theme.textColor
        let constantColor = theme.textColor(for: "constant") ?? theme.textColor
        let punctuationColor = theme.textColor(for: "punctuation") ?? theme.textColor

        var spans: [HTTPResponseHighlightSpan] = []
        forEachLine(in: ns, range: whole) { lineRange in
            let lineEnd = NSMaxRange(lineRange)
            var cursor = lineRange.location
            while cursor < lineEnd && isHorizontalSpace(ns.character(at: cursor)) {
                cursor += 1
            }
            guard cursor < lineEnd else { return }

            // Whole-line comment (`// message 1 ...`)
            if cursor + 1 < lineEnd, ns.character(at: cursor) == 0x2F, ns.character(at: cursor + 1) == 0x2F {
                spans.append(HTTPResponseHighlightSpan(
                    range: NSRange(location: cursor, length: lineEnd - cursor),
                    foregroundColor: commentColor, isBold: false, isItalic: false
                ))
                return
            }

            // Leading field number before `:` or `{`
            let fieldStart = cursor
            while cursor < lineEnd && isDigit(ns.character(at: cursor)) {
                cursor += 1
            }
            if cursor > fieldStart {
                var afterDigits = cursor
                while afterDigits < lineEnd && isHorizontalSpace(ns.character(at: afterDigits)) {
                    afterDigits += 1
                }
                if afterDigits < lineEnd && (ns.character(at: afterDigits) == 0x3A || ns.character(at: afterDigits) == 0x7B) {
                    spans.append(HTTPResponseHighlightSpan(
                        range: NSRange(location: fieldStart, length: cursor - fieldStart),
                        foregroundColor: propertyColor, isBold: false, isItalic: false
                    ))
                } else {
                    cursor = fieldStart
                }
            }

            // Scan remaining tokens on the line.
            while cursor < lineEnd {
                let unit = ns.character(at: cursor)
                if unit == 0x2F, cursor + 1 < lineEnd, ns.character(at: cursor + 1) == 0x2F {
                    spans.append(HTTPResponseHighlightSpan(
                        range: NSRange(location: cursor, length: lineEnd - cursor),
                        foregroundColor: commentColor, isBold: false, isItalic: false
                    ))
                    return
                }
                if unit == 0x22 { // "..."
                    let start = cursor
                    cursor += 1
                    while cursor < lineEnd {
                        let ch = ns.character(at: cursor)
                        cursor += 1
                        if ch == 0x5C, cursor < lineEnd {
                            cursor += 1
                        } else if ch == 0x22 {
                            break
                        }
                    }
                    spans.append(HTTPResponseHighlightSpan(
                        range: NSRange(location: start, length: cursor - start),
                        foregroundColor: stringColor, isBold: false, isItalic: false
                    ))
                    continue
                }
                if unit == 0x3C { // <hex bytes>
                    let start = cursor
                    cursor += 1
                    while cursor < lineEnd {
                        let ch = ns.character(at: cursor)
                        cursor += 1
                        if ch == 0x3E { break }
                    }
                    spans.append(HTTPResponseHighlightSpan(
                        range: NSRange(location: start, length: cursor - start),
                        foregroundColor: constantColor, isBold: false, isItalic: false
                    ))
                    continue
                }
                if isDigit(unit) || (unit == 0x2D && cursor + 1 < lineEnd && isDigit(ns.character(at: cursor + 1))) {
                    let start = cursor
                    cursor += 1
                    while cursor < lineEnd {
                        let ch = ns.character(at: cursor)
                        if isDigit(ch) || ch == 0x2E || ch == 0x65 || ch == 0x45 || ch == 0x2B || ch == 0x2D {
                            cursor += 1
                        } else {
                            break
                        }
                    }
                    spans.append(HTTPResponseHighlightSpan(
                        range: NSRange(location: start, length: cursor - start),
                        foregroundColor: numberColor, isBold: false, isItalic: false
                    ))
                    continue
                }
                if unit == 0x3A || unit == 0x7B || unit == 0x7D || unit == 0x5B || unit == 0x5D || unit == 0x2C {
                    spans.append(HTTPResponseHighlightSpan(
                        range: NSRange(location: cursor, length: 1),
                        foregroundColor: punctuationColor, isBold: false, isItalic: false
                    ))
                }
                cursor += 1
            }
        }
        return spans
    }

    // MARK: - application/x-www-form-urlencoded highlighting

    private static func formURLEncodedSpans(for body: String, theme: PaletteTheme) -> [HTTPResponseHighlightSpan] {
        let ns = body as NSString
        let length = ns.length
        let propertyColor = theme.textColor(for: "property") ?? theme.textColor
        let punctuationColor = theme.textColor(for: "punctuation") ?? theme.textColor
        let stringColor = theme.textColor(for: "string") ?? theme.textColor

        var spans: [HTTPResponseHighlightSpan] = []
        var cursor = 0
        while cursor < length {
            var segEnd = cursor
            while segEnd < length && ns.character(at: segEnd) != 0x26 {
                segEnd += 1
            }
            let segRange = NSRange(location: cursor, length: segEnd - cursor)
            let eq = findUnit(0x3D, in: ns, range: segRange)
            if eq != NSNotFound {
                if eq > cursor {
                    spans.append(HTTPResponseHighlightSpan(
                        range: NSRange(location: cursor, length: eq - cursor),
                        foregroundColor: propertyColor, isBold: false, isItalic: false
                    ))
                }
                spans.append(HTTPResponseHighlightSpan(
                    range: NSRange(location: eq, length: 1),
                    foregroundColor: punctuationColor, isBold: false, isItalic: false
                ))
                if eq + 1 < segEnd {
                    spans.append(HTTPResponseHighlightSpan(
                        range: NSRange(location: eq + 1, length: segEnd - (eq + 1)),
                        foregroundColor: stringColor, isBold: false, isItalic: false
                    ))
                }
            } else if segRange.length > 0 {
                spans.append(HTTPResponseHighlightSpan(
                    range: segRange,
                    foregroundColor: propertyColor, isBold: false, isItalic: false
                ))
            }
            if segEnd < length {
                spans.append(HTTPResponseHighlightSpan(
                    range: NSRange(location: segEnd, length: 1),
                    foregroundColor: punctuationColor, isBold: false, isItalic: false
                ))
                cursor = segEnd + 1
            } else {
                break
            }
        }
        return spans
    }

    // MARK: - text/event-stream highlighting

    private static func eventStreamSpans(for body: String, theme: PaletteTheme) -> [HTTPResponseHighlightSpan] {
        let ns = body as NSString
        let whole = NSRange(location: 0, length: ns.length)
        let commentColor = theme.textColor(for: "comment") ?? theme.textColor
        let propertyColor = theme.textColor(for: "property") ?? theme.textColor
        let punctuationColor = theme.textColor(for: "punctuation") ?? theme.textColor
        let stringColor = theme.textColor(for: "string") ?? theme.textColor
        let numberColor = theme.textColor(for: "number") ?? theme.textColor

        var spans: [HTTPResponseHighlightSpan] = []
        forEachLine(in: ns, range: whole) { lineRange in
            guard lineRange.length > 0 else { return }
            let lineEnd = NSMaxRange(lineRange)
            if ns.character(at: lineRange.location) == 0x3A {
                spans.append(HTTPResponseHighlightSpan(
                    range: lineRange, foregroundColor: commentColor, isBold: false, isItalic: false
                ))
                return
            }
            let colon = findUnit(0x3A, in: ns, range: lineRange)
            guard colon != NSNotFound, colon > lineRange.location else { return }
            let fieldRange = NSRange(location: lineRange.location, length: colon - lineRange.location)
            let fieldName = ns.substring(with: fieldRange)
            spans.append(HTTPResponseHighlightSpan(
                range: fieldRange, foregroundColor: propertyColor, isBold: false, isItalic: false
            ))
            spans.append(HTTPResponseHighlightSpan(
                range: NSRange(location: colon, length: 1),
                foregroundColor: punctuationColor, isBold: false, isItalic: false
            ))
            var valueStart = colon + 1
            if valueStart < lineEnd && ns.character(at: valueStart) == 0x20 {
                valueStart += 1
            }
            guard valueStart < lineEnd else { return }
            let valueRange = NSRange(location: valueStart, length: lineEnd - valueStart)
            if fieldName == "retry" {
                spans.append(HTTPResponseHighlightSpan(
                    range: valueRange, foregroundColor: numberColor, isBold: false, isItalic: false
                ))
            } else if fieldName == "data", valueRange.length <= 16_384 {
                let first = ns.character(at: valueStart)
                if first == 0x7B || first == 0x5B {
                    let payload = ns.substring(with: valueRange)
                    let jsonSpans = treeSitterSpans(for: payload, languageIdentifier: "json", theme: theme)
                    if !jsonSpans.isEmpty {
                        for span in jsonSpans {
                            spans.append(HTTPResponseHighlightSpan(
                                range: NSRange(location: valueStart + span.range.location, length: span.range.length),
                                foregroundColor: span.foregroundColor,
                                isBold: span.isBold,
                                isItalic: span.isItalic
                            ))
                        }
                        return
                    }
                }
                spans.append(HTTPResponseHighlightSpan(
                    range: valueRange, foregroundColor: stringColor, isBold: false, isItalic: false
                ))
            } else {
                spans.append(HTTPResponseHighlightSpan(
                    range: valueRange, foregroundColor: stringColor, isBold: false, isItalic: false
                ))
            }
        }
        return spans
    }

    // MARK: - Low-level UTF-16 helpers

    private static func forEachLine(in ns: NSString, range: NSRange, body: (NSRange) -> Void) {
        let end = NSMaxRange(range)
        var lineStart = range.location
        while lineStart <= end {
            var lineEnd = lineStart
            while lineEnd < end && ns.character(at: lineEnd) != 0x0A {
                lineEnd += 1
            }
            let contentEnd = (lineEnd > lineStart && ns.character(at: lineEnd - 1) == 0x0D) ? lineEnd - 1 : lineEnd
            body(NSRange(location: lineStart, length: contentEnd - lineStart))
            if lineEnd >= end { break }
            lineStart = lineEnd + 1
        }
    }

    private static func findUnit(_ unit: unichar, in ns: NSString, range: NSRange) -> Int {
        let end = NSMaxRange(range)
        var i = range.location
        while i < end {
            if ns.character(at: i) == unit { return i }
            i += 1
        }
        return NSNotFound
    }

    private static func findHorizontalSpace(in ns: NSString, range: NSRange) -> Int {
        let end = NSMaxRange(range)
        var i = range.location
        while i < end {
            if isHorizontalSpace(ns.character(at: i)) { return i }
            i += 1
        }
        return NSNotFound
    }

    private static func isHorizontalSpace(_ unit: unichar) -> Bool {
        unit == 0x20 || unit == 0x09
    }

    private static func isDigit(_ unit: unichar) -> Bool {
        unit >= 0x30 && unit <= 0x39
    }

    private static func deriveFont(_ base: NSFont, bold: Bool, italic: Bool) -> NSFont {
        var traits = base.fontDescriptor.symbolicTraits
        if bold { traits.insert(.bold) }
        if italic { traits.insert(.italic) }
        let descriptor = base.fontDescriptor.withSymbolicTraits(traits)
        return NSFont(descriptor: descriptor, size: base.pointSize) ?? base
    }
}
