import EditorIntelligence
import EditorIntelligenceLSP
import XCTest
@testable import Umbra

/// Swift inlay hints from a real SourceKit-LSP, started as the app starts it
/// (`UMBRA_SOURCEKIT=1`). The server registers inlay hints after `initialize`, so the host has to
/// pick the feature up late.
@MainActor
final class IDESourceKitInlayHintTests: XCTestCase {
    func testSwiftHasItsOwnSwitchUnderLanguageServerHints() {
        let preferences = IDEPreferences.shared
        let saved = (preferences.lspInlayHintsEnabled, preferences.swiftInlayTypeHints)
        defer { (preferences.lspInlayHintsEnabled, preferences.swiftInlayTypeHints) = saved }

        preferences.lspInlayHintsEnabled = true
        preferences.swiftInlayTypeHints = false
        XCTAssertFalse(preferences.showsServerInlayHints(language: "swift"))
        XCTAssertTrue(preferences.showsServerInlayHints(language: "typescript"), "other languages keep theirs")

        preferences.lspInlayHintsEnabled = false
        preferences.swiftInlayTypeHints = true
        XCTAssertFalse(preferences.showsServerInlayHints(language: "swift"))
    }

    func testAStartedServerOffersTypeHintsForASwiftFile() async throws {
        guard ProcessInfo.processInfo.environment["UMBRA_SOURCEKIT"] == "1" else {
            throw XCTSkip("Set UMBRA_SOURCEKIT=1 to start sourcekit-lsp")
        }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("umbra-inlay-\(UUID().uuidString)", isDirectory: true)
        let sources = root.appendingPathComponent("Sources/App", isDirectory: true)
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try """
        // swift-tools-version: 5.9
        import PackageDescription
        let package = Package(name: "App", targets: [.executableTarget(name: "App")])
        """.write(to: root.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
        let text = "let total = 1 + 2\nprint(total)\n"
        let file = sources.appendingPathComponent("main.swift")
        try text.write(to: file, atomically: true, encoding: .utf8)

        let definition = IDESourceKitServer.definition()
        let connection = LSPConnectionBox()
        let host = IDELanguageServerHost(trustDirectory: root)
        var changes = 0
        host.onInlayHintsChanged = { _ in changes += 1 }
        let start = TextPosition(line: 0, column: 0, utf16Offset: 0)
        let document = Document(
            url: file, displayName: "main.swift", contentSnapshot: TextSnapshot(version: 0, text: text),
            selection: Selection(range: TextRange(start: start, end: start)), cursor: Cursor(position: start),
            viewport: Viewport(x: 0, y: 0, width: 800, height: 600), languageIdentifier: "swift")
        // SourceKit-LSP registers a language's features once a file of it is open, as a tab is.
        let workspace = Workspace()
        await workspace.openDocument(document)
        host.documentWorkspace = workspace
        host.trust(definition, root: root)
        await host.start(definition, connection: connection, root: root)
        defer { host.stop() }

        let deadline = ContinuousClock.now + .seconds(60)
        while connection.supportedFeatures?.contains(.inlayHints) != true, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(connection.supportedFeatures?.contains(.inlayHints), true)
        XCTAssertGreaterThan(changes, 0, "open editors are told to ask again")

        let service = LSPLanguageService(configuration: definition.configuration, connections: connection)
        XCTAssertFalse(service.unavailableFeatures.contains(.inlayHints), "the editor turns hints on")
        let provider = try XCTUnwrap(service.providers.inlayHints)
        let range = TextRange(start: start, end: TextPosition(line: 2, column: 0, utf16Offset: text.utf16.count))
        var hints: [EditorIntelligence.InlayHint] = []
        while hints.isEmpty, ContinuousClock.now < deadline {
            hints = await provider.inlayHints(for: document, in: range)
            try await Task.sleep(for: .milliseconds(200))
        }
        XCTAssertEqual(hints.map(\.label), [": Int"])
        XCTAssertEqual(hints.first?.utf16Offset, ("let total" as NSString).length)
    }
}
