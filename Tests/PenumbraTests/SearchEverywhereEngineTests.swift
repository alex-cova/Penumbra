import XCTest
@testable import Penumbra

/// Section merging, ordering and cancellation for the "Search Everywhere" engine.
@MainActor
final class SearchEverywhereEngineTests: XCTestCase {
    private final class StubProvider: SearchEverywhereProvider {
        let sectionTitle: String
        let sectionOrder: Int
        let titles: [String]

        init(sectionTitle: String, sectionOrder: Int, titles: [String]) {
            self.sectionTitle = sectionTitle
            self.sectionOrder = sectionOrder
            self.titles = titles
        }

        func items(matching query: String, limit: Int) async -> [PaletteItem] {
            let matches = query.isEmpty ? titles : titles.filter { $0.localizedCaseInsensitiveContains(query) }
            return matches.prefix(limit).enumerated().map { index, title in
                PaletteItem(id: "\(sectionTitle):\(title)", title: title, sectionTitle: sectionTitle,
                            score: limit - index, action: {})
            }
        }
    }

    /// "order" is spread over the letters of "Open Recent Folder": that action comes after the class that is
    /// called Order, though actions are listed before classes.
    func testASectionThatHoldsTheQueryComesBeforeOneWithScatteredLetters() async {
        func provider(_ title: String, _ order: Int, _ item: String) -> StubSectionProvider {
            StubSectionProvider(sectionTitle: title, sectionOrder: order, title: item)
        }
        let engine = SearchEverywhereEngine(providers: [
            provider("Actions", 10, "Open Recent Folder"), provider("Classes", 15, "OrderService"), provider("Files", 20, "Order.java")
        ])
        let sections = await engine.sectionsNow(for: "order")
        XCTAssertEqual(sections.map(\.title), ["Classes", "Files", "Actions"])
        let unmatched = await engine.sectionsNow(for: "odr")
        XCTAssertEqual(unmatched.map(\.title), ["Actions", "Classes", "Files"], "with no direct match the order is the usual one")
    }

    func testSectionsAreOrderedBySectionOrder() async {
        let engine = SearchEverywhereEngine(providers: [
            StubProvider(sectionTitle: "Symbols", sectionOrder: 30, titles: ["alpha"]),
            StubProvider(sectionTitle: "Files", sectionOrder: 20, titles: ["alpha.swift"]),
            StubProvider(sectionTitle: "Recent Files", sectionOrder: 5, titles: ["alpha.md"])
        ])
        let sections = await engine.sectionsNow(for: "alpha")
        XCTAssertEqual(sections.map(\.title), ["Recent Files", "Files", "Symbols"])
    }

    func testEmptySectionsAreDropped() async {
        let engine = SearchEverywhereEngine(providers: [
            StubProvider(sectionTitle: "Files", sectionOrder: 20, titles: ["main.swift"]),
            StubProvider(sectionTitle: "Symbols", sectionOrder: 30, titles: ["helper"])
        ])
        let sections = await engine.sectionsNow(for: "main")
        XCTAssertEqual(sections.map(\.title), ["Files"])
    }

    func testDebouncedSearchDeliversLatestQueryOnly() {
        let provider = StubProvider(sectionTitle: "Files", sectionOrder: 10, titles: ["one", "two", "three"])
        let engine = SearchEverywhereEngine(providers: [provider])
        engine.debounceMilliseconds = 20
        let expectation = expectation(description: "final result")
        var delivered: [[PaletteSection]] = []

        engine.search("o") { delivered.append($0) }
        engine.search("tw") { sections in
            delivered.append(sections)
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 2)

        XCTAssertEqual(delivered.count, 1, "The superseded query must not call back")
        XCTAssertEqual(delivered.first?.first?.items.map(\.title), ["two"])
    }

    func testEqualScoresKeepTheProvidersOrder() async {
        final class FlatScoreProvider: SearchEverywhereProvider {
            let sectionTitle = "Files"
            let titles = (0..<300).map { "file\($0)" }
            func items(matching query: String, limit: Int) async -> [PaletteItem] {
                titles.map { PaletteItem(id: $0, title: $0, sectionTitle: sectionTitle, score: 0, action: {}) }
            }
        }
        let provider = FlatScoreProvider()
        let engine = SearchEverywhereEngine(providers: [provider])
        let sections = await engine.sectionsNow(for: "file")
        XCTAssertEqual(sections.first?.items.map(\.title), provider.titles,
                       "An unstable sort would reshuffle rows whose providers don't score them")
    }

    func testPerCallLimitOverridesTheProviderLimit() {
        let provider = StubProvider(sectionTitle: "Files", sectionOrder: 10, titles: (0..<40).map { "row\($0)" })
        let engine = SearchEverywhereEngine(providers: [provider])
        let expectation = expectation(description: "result")
        var delivered: [PaletteSection] = []

        engine.search("row", debounceMilliseconds: 0, limit: 30) { sections in
            delivered = sections
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 2)

        XCTAssertEqual(delivered.first?.items.count, 30)
    }
}

/// Returns its one row whatever is typed, as a fuzzy matcher would.
private final class StubSectionProvider: SearchEverywhereProvider {
    let sectionTitle: String
    let sectionOrder: Int
    let title: String

    init(sectionTitle: String, sectionOrder: Int, title: String) {
        self.sectionTitle = sectionTitle
        self.sectionOrder = sectionOrder
        self.title = title
    }

    func items(matching query: String, limit: Int) async -> [PaletteItem] {
        [PaletteItem(id: title, title: title, subtitle: nil, sectionTitle: sectionTitle, score: 1, action: {})]
    }
}
