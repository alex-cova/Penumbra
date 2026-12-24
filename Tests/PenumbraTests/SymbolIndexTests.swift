import XCTest
import EditorIntelligence

final class SymbolIndexTests: XCTestCase {
    func testIndexAndPrefixSearch() async {
        let index = SymbolIndex()
        let documentID = DocumentID()
        let symbol = makeSymbol(name: "foo", kind: .function, documentID: documentID)
        await index.index([symbol], for: documentID)
        let results = await index.search(prefix: "fo")
        XCTAssertEqual(results.map(\.name), ["foo"])
    }

    func testIncrementalUpdateReplacesDocumentSymbols() async {
        let index = SymbolIndex()
        let documentID = DocumentID()
        let first = makeSymbol(name: "foo", kind: .function, documentID: documentID)
        let second = makeSymbol(name: "bar", kind: .function, documentID: documentID)
        await index.index([first], for: documentID)
        await index.index([second], for: documentID)
        let fooResults = await index.search(prefix: "fo")
        XCTAssertTrue(fooResults.isEmpty)
        let barResults = await index.search(prefix: "ba")
        XCTAssertEqual(barResults.map(\.name), ["bar"])
    }

    func testReindexKeepsSharedSymbolsAndSwapsTheRest() async {
        let index = SymbolIndex()
        let documentID = DocumentID()
        let keep = makeSymbol(name: "keep", kind: .function, documentID: documentID)
        let drop = makeSymbol(name: "drop", kind: .function, documentID: documentID)
        let add = makeSymbol(name: "add", kind: .function, documentID: documentID)
        await index.index([keep, drop], for: documentID)
        await index.index([keep, add], for: documentID)
        let names = await index.search(prefix: "").map(\.name).sorted()
        XCTAssertEqual(names, ["add", "keep"])
        let stored = await index.symbols(in: documentID).map(\.name).sorted()
        XCTAssertEqual(stored, ["add", "keep"])
    }

    func testRemoveDocument() async {
        let index = SymbolIndex()
        let documentID = DocumentID()
        let symbol = makeSymbol(name: "foo", kind: .function, documentID: documentID)
        await index.index([symbol], for: documentID)
        await index.remove(documentID: documentID)
        let results = await index.search(prefix: "foo")
        XCTAssertTrue(results.isEmpty)
    }

    func testExactSearch() async {
        let index = SymbolIndex()
        let documentID = DocumentID()
        let foo = makeSymbol(name: "foo", kind: .function, documentID: documentID)
        let foobar = makeSymbol(name: "foobar", kind: .function, documentID: documentID)
        await index.index([foo, foobar], for: documentID)
        let results = await index.search(exact: "foo")
        XCTAssertEqual(results.map(\.name), ["foo"])
    }

    func testSymbolsFromDocument() async {
        let index = SymbolIndex()
        let documentID = DocumentID()
        let symbol = makeSymbol(name: "foo", kind: .function, documentID: documentID)
        await index.index([symbol], for: documentID)
        let results = await index.symbols(in: documentID)
        XCTAssertEqual(results.count, 1)
    }

    // MARK: Lookup order and limits

    private func index(_ names: [String]) async -> SymbolIndex {
        let index = SymbolIndex()
        let documentID = DocumentID()
        await index.index(names.map { makeSymbol(name: $0, kind: .word, documentID: documentID) }, for: documentID)
        return index
    }

    /// Which names fill a `limit` must not depend on the order they were indexed in.
    func testPrefixSearchOrderIsIndependentOfInsertionOrder() async {
        let names = ["apex", "apple", "application", "apt", "arc", "axe"]
        let forward = await index(names)
        let backward = await index(names.reversed())
        let first = await forward.search(prefix: "ap").map(\.name)
        let second = await backward.search(prefix: "ap").map(\.name)
        XCTAssertEqual(first, ["apt", "apex", "apple", "application"])
        XCTAssertEqual(first, second)
        let limited = await backward.search(prefix: "ap", limit: 2).map(\.name)
        XCTAssertEqual(limited, ["apt", "apex"])
    }

    func testExactSearchExcludesLongerNamesAndPrefixes() async {
        let index = await index(["get", "getName", "ge"])
        let found = await index.search(exact: "get").map(\.name)
        XCTAssertEqual(found, ["get"])
        let prefix = await index.search(exact: "g")
        XCTAssertTrue(prefix.isEmpty)
        let missing = await index.search(exact: "missing")
        XCTAssertTrue(missing.isEmpty)
    }

    func testLimitedPrefixSearchReturnsShortestNamesFirst() async {
        let index = await index(["abcdef", "ab", "abcd"])
        let two = await index.search(prefix: "a", limit: 2).map(\.name)
        XCTAssertEqual(two, ["ab", "abcd"])
        let none = await index.search(prefix: "a", limit: 0)
        XCTAssertTrue(none.isEmpty)
        let all = await index.search(prefix: "a", limit: 10)
        XCTAssertEqual(all.count, 3)
        let any = await index.search(matching: "", limit: 1).map(\.name)
        XCTAssertEqual(any, ["ab"])
    }

    func testPredicateIsAppliedBeforeLimit() async {
        let index = await index(["a", "ab", "abc"])
        let byPrefix = await index.search(prefix: "a", limit: 1, where: { $0.name == "abc" }).map(\.name)
        XCTAssertEqual(byPrefix, ["abc"])
        let byMatch = await index.search(matching: "a", limit: 1, where: { $0.name == "abc" }).map(\.name)
        XCTAssertEqual(byMatch, ["abc"])
    }

    /// Better matches come first and fill the limit; equal ones are in name order.
    func testMatchingSearchKeepsTheBestMatches() async {
        let index = await index(["getName", "names", "Name", "name", "nameTag"])
        let all = await index.search(matching: "name").map(\.name)
        XCTAssertEqual(all, ["name", "Name", "nameTag", "names", "getName"])
        let three = await index.search(matching: "name", limit: 3).map(\.name)
        XCTAssertEqual(three, ["name", "Name", "nameTag"])
        let none = await index.search(matching: "name", limit: 0)
        XCTAssertTrue(none.isEmpty)
    }
}

private func makeSymbol(name: String, kind: SymbolKind, documentID: DocumentID) -> Symbol {
    let position = TextPosition(line: 0, column: 0, utf16Offset: 0)
    return Symbol(
        name: name,
        kind: kind,
        documentID: documentID,
        range: TextRange(start: position, end: position)
    )
}
