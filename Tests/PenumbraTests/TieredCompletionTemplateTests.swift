import EditorIntelligence
import Foundation
import XCTest

final class TieredCompletionTemplateTests: XCTestCase {
    func testALowerTiersTemplatesSurviveTheTopTiersList() async throws {
        let registry = LanguageServiceRegistry(services: [
            Service(name: "native", tier: .syntactic, items: [("if", .snippet), ("native", .method)]),
            Service(name: "server", tier: .semantic, items: [("isEmpty", .property)])
        ])
        let position = TextPosition(line: 0, column: 0, utf16Offset: 0)
        let range = TextRange(start: position, end: position)
        let document = Document(
            url: URL(fileURLWithPath: "/tmp/a.swift"), displayName: "a.swift",
            contentSnapshot: TextSnapshot(version: 1, text: ""), selection: Selection(range: range),
            cursor: Cursor(position: position), viewport: Viewport(x: 0, y: 0, width: 1, height: 1),
            languageIdentifier: "swift")
        let context = CompletionContext(
            document: document, cursor: Cursor(position: position), trigger: .manual, prefix: "", range: range)
        var labels: [String] = []
        for provider in registry.completionProviders where provider.isPrimary(for: context) {
            labels += await provider.provide(context: context).map(\.label)
        }
        XCTAssertEqual(labels.sorted(), ["if", "isEmpty"], "the server replaces the native list, not its templates")
    }

    private struct Service: LanguageService {
        let name: String
        let languageIdentifiers: Set<String> = ["swift"]
        let tier: LanguageServiceTier
        let providers: LanguageProviders

        init(name: String, tier: LanguageServiceTier, items: [(String, CompletionItemKind)]) {
            self.name = name
            self.tier = tier
            providers = LanguageProviders(completion: [Fixed(name: name, items: items)])
        }
    }

    private struct Fixed: CompletionProvider {
        let name: String
        let items: [(String, CompletionItemKind)]

        func isPrimary(for context: CompletionContext) -> Bool { true }

        func provide(context: CompletionContext) async -> [CompletionItem] {
            items.map { CompletionItem(label: $0.0, insertText: $0.0, kind: $0.1, range: context.range, source: name) }
        }
    }
}
