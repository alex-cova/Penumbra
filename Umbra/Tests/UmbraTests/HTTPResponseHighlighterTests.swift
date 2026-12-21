import AppKit
import Foundation
import Penumbra
import XCTest
@testable import Umbra

final class HTTPResponseHighlighterTests: XCTestCase {
    private var darkTheme: PaletteTheme!
    private var lightTheme: PaletteTheme!
    private var font: NSFont!

    override func setUp() {
        super.setUp()
        font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        let darkPalette = ThemeCatalog.palette(id: ThemeCatalog.defaultDarkID, fallbackDark: true)
        let lightPalette = ThemeCatalog.palette(id: ThemeCatalog.defaultLightID, fallbackDark: false)
        darkTheme = PaletteTheme(size: 13, palette: darkPalette, font: font)
        lightTheme = PaletteTheme(size: 13, palette: lightPalette, font: font)
    }

    // MARK: - Content-Type mapping

    func testContentTypeMappingCoversCommonAndStructuredMediaTypes() {
        XCTAssertEqual(HTTPResponseHighlighter.contentKind(forContentType: "application/json"), .treeSitter("json"))
        XCTAssertEqual(HTTPResponseHighlighter.contentKind(forContentType: "Application/JSON; charset=utf-8"), .treeSitter("json"))
        XCTAssertEqual(HTTPResponseHighlighter.contentKind(forContentType: "application/problem+json; charset=utf-8"), .treeSitter("json"))
        XCTAssertEqual(HTTPResponseHighlighter.contentKind(forContentType: "application/vnd.api+json"), .treeSitter("json"))
        XCTAssertEqual(HTTPResponseHighlighter.contentKind(forContentType: "application/x-ndjson"), .treeSitter("json"))

        XCTAssertEqual(HTTPResponseHighlighter.contentKind(forContentType: "text/html; charset=UTF-8"), .treeSitter("html"))
        XCTAssertEqual(HTTPResponseHighlighter.contentKind(forContentType: "application/xhtml+xml"), .treeSitter("html"))
        XCTAssertEqual(HTTPResponseHighlighter.contentKind(forContentType: "application/xml"), .treeSitter("xml"))
        XCTAssertEqual(HTTPResponseHighlighter.contentKind(forContentType: "text/xml"), .treeSitter("xml"))
        XCTAssertEqual(HTTPResponseHighlighter.contentKind(forContentType: "image/svg+xml"), .treeSitter("xml"))
        XCTAssertEqual(HTTPResponseHighlighter.contentKind(forContentType: "application/vnd.custom+xml"), .treeSitter("xml"))

        XCTAssertEqual(HTTPResponseHighlighter.contentKind(forContentType: "application/javascript"), .treeSitter("javascript"))
        XCTAssertEqual(HTTPResponseHighlighter.contentKind(forContentType: "text/javascript; charset=utf-8"), .treeSitter("javascript"))
        XCTAssertEqual(HTTPResponseHighlighter.contentKind(forContentType: "application/typescript"), .treeSitter("typescript"))
        XCTAssertEqual(HTTPResponseHighlighter.contentKind(forContentType: "text/css"), .treeSitter("css"))
        XCTAssertEqual(HTTPResponseHighlighter.contentKind(forContentType: "application/yaml"), .treeSitter("yaml"))
        XCTAssertEqual(HTTPResponseHighlighter.contentKind(forContentType: "application/vnd.oai.openapi+yaml"), .treeSitter("yaml"))
        XCTAssertEqual(HTTPResponseHighlighter.contentKind(forContentType: "application/toml"), .treeSitter("toml"))
        XCTAssertEqual(HTTPResponseHighlighter.contentKind(forContentType: "application/graphql"), .treeSitter("graphql"))
        XCTAssertEqual(HTTPResponseHighlighter.contentKind(forContentType: "text/markdown"), .treeSitter("markdown"))
        XCTAssertEqual(HTTPResponseHighlighter.contentKind(forContentType: "application/sql"), .treeSitter("sql"))
        XCTAssertEqual(HTTPResponseHighlighter.contentKind(forContentType: "application/x-sh"), .treeSitter("shell"))
        XCTAssertEqual(HTTPResponseHighlighter.contentKind(forContentType: "text/x-diff"), .treeSitter("diff"))

        XCTAssertEqual(HTTPResponseHighlighter.contentKind(forContentType: "application/x-protobuf"), .protobuf)
        XCTAssertEqual(HTTPResponseHighlighter.contentKind(forContentType: "application/grpc+proto"), .protobuf)
        XCTAssertEqual(HTTPResponseHighlighter.contentKind(forContentType: "application/x-www-form-urlencoded"), .formURLEncoded)
        XCTAssertEqual(HTTPResponseHighlighter.contentKind(forContentType: "text/event-stream; charset=utf-8"), .eventStream)

        XCTAssertEqual(HTTPResponseHighlighter.contentKind(forContentType: "text/plain"), .plain)
        XCTAssertEqual(HTTPResponseHighlighter.contentKind(forContentType: "application/octet-stream"), .plain)
        XCTAssertEqual(HTTPResponseHighlighter.contentKind(forContentType: nil), .plain)
        XCTAssertEqual(HTTPResponseHighlighter.contentKind(forContentType: ""), .plain)
    }

    // MARK: - Header & status line highlighting

    func testHighlightsStatusLineAndResponseHeaders() {
        let response = """
        HTTP/1.1 200 OK
        Cache-Control: no-cache
        Content-Type: application/json; charset=utf-8

        {"ok": true}
        """
        let result = HTTPResponseHighlighter.highlightResponse(
            response,
            font: font,
            theme: darkTheme,
            defaultForeground: darkTheme.textColor
        )
        let attr = result.attributedString
        XCTAssertEqual(attr.string, response)

        let versionColor = foregroundColor(of: "HTTP/1.1", in: attr)
        XCTAssertEqual(versionColor, darkTheme.textColor(for: "keyword", language: "http"))

        let statusColor = foregroundColor(of: "200", in: attr)
        XCTAssertEqual(statusColor, .systemGreen)
        let statusFont = fontAttribute(of: "200", in: attr)
        XCTAssertTrue(statusFont?.fontDescriptor.symbolicTraits.contains(.bold) == true)

        let reasonColor = foregroundColor(of: "OK", in: attr)
        XCTAssertEqual(reasonColor, .systemGreen)

        let headerNameColor = foregroundColor(of: "Cache-Control", in: attr)
        XCTAssertEqual(headerNameColor, darkTheme.textColor(for: "property", language: "http"))

        let headerValueColor = foregroundColor(of: "no-cache", in: attr)
        XCTAssertEqual(headerValueColor, darkTheme.textColor(for: "string", language: "http"))
        XCTAssertNotEqual(headerNameColor, headerValueColor)
    }

    func testStatusCodeClassesUseSemanticColors() {
        XCTAssertEqual(HTTPResponseHighlighter.statusColor(for: 201, theme: darkTheme), .systemGreen)
        XCTAssertEqual(HTTPResponseHighlighter.statusColor(for: 302, theme: darkTheme), .systemBlue)
        XCTAssertEqual(HTTPResponseHighlighter.statusColor(for: 404, theme: darkTheme), .systemOrange)
        XCTAssertEqual(HTTPResponseHighlighter.statusColor(for: 503, theme: darkTheme), .systemRed)
        XCTAssertEqual(
            HTTPResponseHighlighter.statusColor(for: 101, theme: darkTheme),
            darkTheme.textColor(for: "number", language: "http")
        )
    }

    func testHighlightsHeaderOnlyResponsesWithoutBody() {
        let sseHeaders = "HTTP/1.1 200 no error\nContent-Type: text/event-stream\nX-Stream: live"
        let sections = HTTPResponseHighlighter.split(sseHeaders)
        XCTAssertNil(sections.bodyRange)
        XCTAssertEqual(sections.contentType, "text/event-stream")

        let attr = HTTPResponseHighlighter.highlightResponse(
            sseHeaders,
            font: font,
            theme: lightTheme,
            defaultForeground: lightTheme.textColor
        ).attributedString
        XCTAssertEqual(attr.string, sseHeaders)
        XCTAssertEqual(foregroundColor(of: "X-Stream", in: attr), lightTheme.textColor(for: "property", language: "http"))
        XCTAssertEqual(foregroundColor(of: "live", in: attr), lightTheme.textColor(for: "string", language: "http"))
    }

    // MARK: - Body highlighting by Content-Type

    func testHighlightsJSONResponseBodyTokens() {
        let response = """
        HTTP/1.1 200 OK
        Content-Type: application/json; charset=utf-8

        {
          "name": "ada",
          "count": 42,
          "active": true
        }
        """
        let attr = HTTPResponseHighlighter.highlightResponse(
            response,
            font: font,
            theme: darkTheme,
            defaultForeground: darkTheme.textColor
        ).attributedString
        XCTAssertEqual(attr.string, response)

        let keyColor = foregroundColor(of: "name", in: attr)
        let stringColor = foregroundColor(of: "ada", in: attr)
        let numberColor = foregroundColor(of: "42", in: attr)
        let boolColor = foregroundColor(of: "true", in: attr)

        XCTAssertNotEqual(keyColor, stringColor)
        XCTAssertNotEqual(stringColor, numberColor)
        XCTAssertNotEqual(numberColor, boolColor)
    }

    func testHighlightsHTMLResponseWithInjectedCSSAndJavaScript() {
        let response = """
        HTTP/1.1 200 OK
        Content-Type: text/html; charset=utf-8

        <!DOCTYPE html>
        <html>
          <head><style>body { color: red; }</style></head>
          <body><script>const count = 42;</script></body>
        </html>
        """
        let attr = HTTPResponseHighlighter.highlightResponse(
            response,
            font: font,
            theme: darkTheme,
            defaultForeground: darkTheme.textColor
        ).attributedString
        XCTAssertEqual(attr.string, response)

        let tagColor = foregroundColor(of: "html", in: attr)
        let jsKeywordColor = foregroundColor(of: "const", in: attr)
        let jsNumberColor = foregroundColor(of: "42", in: attr)
        XCTAssertNotEqual(tagColor, darkTheme.textColor)
        XCTAssertNotEqual(jsKeywordColor, darkTheme.textColor)
        XCTAssertNotEqual(jsNumberColor, jsKeywordColor)
    }

    func testHighlightsXMLAndCSSBodies() {
        let xmlResponse = "HTTP/1.1 200 OK\nContent-Type: application/xml\n\n<note id=\"val\">Hello</note>"
        let xmlAttr = HTTPResponseHighlighter.highlightResponse(
            xmlResponse, font: font, theme: darkTheme, defaultForeground: darkTheme.textColor
        ).attributedString
        XCTAssertNotEqual(foregroundColor(of: "note", in: xmlAttr), darkTheme.textColor)
        XCTAssertNotEqual(foregroundColor(of: "id", in: xmlAttr), darkTheme.textColor)
        XCTAssertNotEqual(foregroundColor(of: "val", in: xmlAttr), darkTheme.textColor)

        let cssResponse = "HTTP/1.1 200 OK\nContent-Type: text/css\n\n.card { display: flex; }"
        let cssAttr = HTTPResponseHighlighter.highlightResponse(
            cssResponse, font: font, theme: darkTheme, defaultForeground: darkTheme.textColor
        ).attributedString
        XCTAssertNotEqual(foregroundColor(of: "display", in: cssAttr), darkTheme.textColor)
    }

    func testHighlightsDecodedProtobufFormAndSSEBodies() {
        let protoResponse = """
        HTTP/1.1 200 OK
        Content-Type: application/x-protobuf

        // message 1 (12 bytes)
        1: "hello"
        2: 42  // sint: 21
        3: <0a 0b>
        """
        let protoAttr = HTTPResponseHighlighter.highlightResponse(
            protoResponse, font: font, theme: darkTheme, defaultForeground: darkTheme.textColor
        ).attributedString
        XCTAssertEqual(foregroundColor(of: "// message 1 (12 bytes)", in: protoAttr), darkTheme.textColor(for: "comment"))
        XCTAssertEqual(foregroundColor(of: "\"hello\"", in: protoAttr), darkTheme.textColor(for: "string"))
        XCTAssertEqual(foregroundColor(of: "42", in: protoAttr), darkTheme.textColor(for: "number"))
        XCTAssertEqual(foregroundColor(of: "<0a 0b>", in: protoAttr), darkTheme.textColor(for: "constant"))

        let formResponse = "HTTP/1.1 200 OK\nContent-Type: application/x-www-form-urlencoded\n\nuser=ada&role=admin"
        let formAttr = HTTPResponseHighlighter.highlightResponse(
            formResponse, font: font, theme: darkTheme, defaultForeground: darkTheme.textColor
        ).attributedString
        XCTAssertEqual(foregroundColor(of: "user", in: formAttr), darkTheme.textColor(for: "property"))
        XCTAssertEqual(foregroundColor(of: "ada", in: formAttr), darkTheme.textColor(for: "string"))
        XCTAssertEqual(foregroundColor(of: "role", in: formAttr), darkTheme.textColor(for: "property"))

        let sseResponse = "HTTP/1.1 200 OK\nContent-Type: text/event-stream\n\n: keepalive\nevent: update\ndata: {\"key\": 7}\nretry: 3000"
        let sseAttr = HTTPResponseHighlighter.highlightResponse(
            sseResponse, font: font, theme: darkTheme, defaultForeground: darkTheme.textColor
        ).attributedString
        XCTAssertEqual(foregroundColor(of: ": keepalive", in: sseAttr), darkTheme.textColor(for: "comment"))
        XCTAssertEqual(foregroundColor(of: "event: update", in: sseAttr), darkTheme.textColor(for: "property"))
        XCTAssertEqual(foregroundColor(of: "update", in: sseAttr), darkTheme.textColor(for: "string"))
        XCTAssertEqual(foregroundColor(of: "3000", in: sseAttr), darkTheme.textColor(for: "number"))
        XCTAssertNotEqual(foregroundColor(of: "key", in: sseAttr), foregroundColor(of: "7", in: sseAttr))
    }

    func testPlainTextMissingContentTypeAndBinaryPlaceholderKeepBodyUncolored() {
        let plain = "HTTP/1.1 200 OK\nContent-Type: text/plain\n\n{\"not\": \"highlighted\"}"
        let plainAttr = HTTPResponseHighlighter.highlightResponse(
            plain, font: font, theme: darkTheme, defaultForeground: darkTheme.textColor
        ).attributedString
        XCTAssertEqual(foregroundColor(of: "Content-Type", in: plainAttr), darkTheme.textColor(for: "property", language: "http"))
        XCTAssertEqual(foregroundColor(of: "\"not\"", in: plainAttr), darkTheme.textColor)

        let noCT = "HTTP/1.1 200 OK\nX-Test: 1\n\n{\"not\": \"highlighted\"}"
        let noCTAttr = HTTPResponseHighlighter.highlightResponse(
            noCT, font: font, theme: darkTheme, defaultForeground: darkTheme.textColor
        ).attributedString
        XCTAssertEqual(foregroundColor(of: "X-Test", in: noCTAttr), darkTheme.textColor(for: "property", language: "http"))
        XCTAssertEqual(foregroundColor(of: "\"not\"", in: noCTAttr), darkTheme.textColor)

        let binary = "HTTP/1.1 200 OK\nContent-Type: application/json\n\n<128 bytes of binary data>"
        let binaryAttr = HTTPResponseHighlighter.highlightResponse(
            binary, font: font, theme: darkTheme, defaultForeground: darkTheme.textColor
        ).attributedString
        XCTAssertEqual(foregroundColor(of: "<128 bytes of binary data>", in: binaryAttr), darkTheme.textColor)
    }

    // MARK: - UTF-16 preservation & JSON inspect compatibility

    func testPreservesExactUTF16OffsetsForJSONInspectWithUnicodeAndCRLF() {
        let body = "{\"emoji\": \"🚀\", \"user\": {\"id\": 7}}"
        let response = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n\(body)"
        let lines: [HTTPResponseLog.Line] = [
            .request("GET https://example.com/me"),
            .response(response)
        ]

        let renderedResponse = HTTPResponseHighlighter.highlightResponse(
            response, font: font, theme: darkTheme, defaultForeground: darkTheme.textColor
        ).attributedString
        XCTAssertEqual(renderedResponse.string, response)

        let fullLog = lines.map(\.text).joined(separator: "\n")
        let idOffset = (fullLog as NSString).range(of: "7").location
        XCTAssertEqual(
            HTTPJSONInspect.hit(inLog: lines, utf16Offset: idOffset),
            HTTPJSONHit(path: "$.user.id", value: "7")
        )
    }

    // MARK: - Performance caps

    func testBodySizeCapsDeferAsyncAndSkipOversizedBodiesWhileKeepingHeadersHighlighted() {
        let body = #"{"key": "value", "count": 123}"#
        let response = "HTTP/1.1 200 OK\nContent-Type: application/json\n\n\(body)"

        // Between sync and async caps -> headers highlighted, body deferred to async.
        let deferred = HTTPResponseHighlighter.highlightResponse(
            response,
            font: font,
            theme: darkTheme,
            defaultForeground: darkTheme.textColor,
            maxSyncBodyUTF16: 10,
            maxAsyncBodyUTF16: 100
        )
        XCTAssertEqual(
            foregroundColor(of: "Content-Type", in: deferred.attributedString),
            darkTheme.textColor(for: "property", language: "http")
        )
        XCTAssertEqual(foregroundColor(of: "123", in: deferred.attributedString), darkTheme.textColor)
        let pending = try? XCTUnwrap(deferred.pendingAsyncBody)
        XCTAssertNotNil(pending)
        if let pending {
            let mutable = NSMutableAttributedString(attributedString: deferred.attributedString)
            let spans = HTTPResponseHighlighter.bodySpans(for: pending.body, kind: pending.kind, theme: darkTheme)
            HTTPResponseHighlighter.apply(spans: spans, offset: pending.localRange.location, to: mutable, baseFont: font)
            XCTAssertNotEqual(foregroundColor(of: "123", in: mutable), darkTheme.textColor)
        }

        // Above async cap -> headers highlighted, body stays plain, no async work scheduled.
        let oversized = HTTPResponseHighlighter.highlightResponse(
            response,
            font: font,
            theme: darkTheme,
            defaultForeground: darkTheme.textColor,
            maxSyncBodyUTF16: 5,
            maxAsyncBodyUTF16: 10
        )
        XCTAssertNil(oversized.pendingAsyncBody)
        XCTAssertEqual(
            foregroundColor(of: "Content-Type", in: oversized.attributedString),
            darkTheme.textColor(for: "property", language: "http")
        )
        XCTAssertEqual(foregroundColor(of: "123", in: oversized.attributedString), darkTheme.textColor)
    }

    // MARK: - Helpers

    private func foregroundColor(of substring: String, in attributed: NSAttributedString) -> NSColor? {
        let range = (attributed.string as NSString).range(of: substring)
        XCTAssertNotEqual(range.location, NSNotFound, "Expected \(substring) in rendered text")
        guard range.location != NSNotFound else { return nil }
        return attributed.attribute(.foregroundColor, at: range.location, effectiveRange: nil) as? NSColor
    }

    private func fontAttribute(of substring: String, in attributed: NSAttributedString) -> NSFont? {
        let range = (attributed.string as NSString).range(of: substring)
        XCTAssertNotEqual(range.location, NSNotFound, "Expected \(substring) in rendered text")
        guard range.location != NSNotFound else { return nil }
        return attributed.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont
    }
}
