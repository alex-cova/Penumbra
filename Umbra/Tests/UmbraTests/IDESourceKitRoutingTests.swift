import EditorIntelligence
import EditorIntelligenceLSP
import SwiftIntelligence
import XCTest
@testable import Umbra

/// Swift formatting belongs to the native provider whether or not SourceKit-LSP is connected: the
/// semantic tier outranks the native one, and the server's formatter ignores the editor's indentation.
/// Semantic colours are layered, the server's over the native ones, so a server that is not ready or
/// answers nothing leaves the native colours showing.
@MainActor
final class IDESourceKitRoutingTests: XCTestCase {
    private func makeRegistry() -> (registry: LanguageServiceRegistry, sourceKit: LSPLanguageService) {
        let sourceKit = LSPLanguageService(
            configuration: IDESourceKitServer.definition().configuration, connections: LSPConnectionBox()
        )
        let swift = IDESwiftSupport().languageService
        return (LanguageServiceRegistry(services: [swift, sourceKit]), sourceKit)
    }

    func testSourceKitProvidesNoFormattingAndItsColoursCanBeSwitchedOff() {
        let (_, sourceKit) = makeRegistry()
        XCTAssertNil(sourceKit.providers.formatting)
        XCTAssertNotNil(sourceKit.providers.semanticTokens)

        let key = IDESourceKitServer.semanticColoursKey
        let previous = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(previous, forKey: key) }
        UserDefaults.standard.set(false, forKey: key)
        XCTAssertFalse(IDESourceKitServer.features.contains(.semanticTokens))
    }

    /// Same defect, same fix: the TypeScript server must not claim semantic tokens either. It keeps
    /// formatting, because the native TypeScript service has no formatter to lose.
    func testTheTypeScriptServerLeavesSemanticTokensToTheNativeService() {
        let server = LSPLanguageService(
            configuration: IDETypeScriptServer.definition().configuration, connections: LSPConnectionBox()
        )
        XCTAssertNil(server.providers.semanticTokens)
        XCTAssertNotNil(server.providers.formatting)
        let registry = LanguageServiceRegistry(services: [IDETypeScriptSupport().languageService, server])
        XCTAssertEqual(registry.capabilities(for: "typescript").features[.semanticTokens]?.service, "typescript")
    }

    func testTheNativeSwiftServiceOwnsFormattingAndColoursWithoutAServer() async {
        let (registry, _) = makeRegistry()
        let features = registry.capabilities(for: "swift").features
        XCTAssertEqual(features[.formatting]?.service, "swift")
        XCTAssertEqual(features[.semanticTokens]?.service, "swift")
        // No server is connected, so only the native analysis can have coloured this.
        let colours = await registry.semanticTokens(for: "swift")?.semanticHighlights(forSource: "struct Box {}")
        XCTAssertEqual(colours?.map(\.highlightName), ["type.class"])
    }
}
