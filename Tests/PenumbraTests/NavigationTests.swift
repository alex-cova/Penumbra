import XCTest
import EditorIntelligence

final class NavigationTests: XCTestCase {
    func testGoToDefinitionReturnsSingleLocation() async {
        let index = SymbolIndex()
        let documentID = DocumentID()
        let range = makeRange(line: 0, startColumn: 0, endColumn: 4)
        let symbol = Symbol(name: "greet", kind: .function, documentID: documentID, range: range)
        await index.index([symbol], for: documentID)

        let provider = GoToDefinitionProvider(index: index)
        let context = makeNavigationContext(documentID: documentID, text: "greet()", offset: 2)
        let result = await provider.provide(context: context)

        guard case .single(let location) = result else {
            return XCTFail("Expected a single location")
        }
        XCTAssertEqual(location.displayName, "greet")
        XCTAssertEqual(location.documentID, documentID)
    }

    func testFindReferencesReturnsMultipleLocations() async {
        let index = SymbolIndex()
        let documentID = DocumentID()
        let first = Symbol(name: "greet", kind: .function, documentID: documentID, range: makeRange(line: 0, startColumn: 0, endColumn: 5))
        let second = Symbol(name: "greet", kind: .function, documentID: documentID, range: makeRange(line: 1, startColumn: 0, endColumn: 5))
        await index.index([first, second], for: documentID)

        let provider = FindReferencesProvider(index: index)
        let context = makeNavigationContext(documentID: documentID, text: "greet()", offset: 2, kind: .references)
        let result = await provider.provide(context: context)

        guard case .multiple(let locations) = result else {
            return XCTFail("Expected multiple locations")
        }
        XCTAssertEqual(locations.count, 2)
    }

    func testBreadcrumbReturnsEnclosingSymbols() async {
        let index = SymbolIndex()
        let documentID = DocumentID()
        let outer = Symbol(name: "outer", kind: .function, documentID: documentID, range: makeRange(line: 0, startColumn: 0, endColumn: 50))
        let inner = Symbol(name: "inner", kind: .variable, documentID: documentID, range: makeRange(line: 0, startColumn: 10, endColumn: 20))
        await index.index([outer, inner], for: documentID)

        let provider = BreadcrumbProvider(index: index)
        let context = makeNavigationContext(documentID: documentID, text: String(repeating: "x", count: 50), offset: 15)
        let result = await provider.provide(context: context)

        guard case .multiple(let locations) = result else {
            return XCTFail("Expected multiple locations")
        }
        XCTAssertEqual(locations.map(\.displayName), ["outer", "inner"])
    }

    func testNavigationEngineReturnsFirstResult() async {
        let first = MockNavigationProvider(name: "First", result: .single(makeLocation(name: "first")))
        let second = MockNavigationProvider(name: "Second", result: .single(makeLocation(name: "second")))
        let engine = NavigationEngine(providers: [first, second])
        let context = makeNavigationContext(documentID: DocumentID(), text: "foo", offset: 0)
        let result = await engine.navigate(context: context)
        guard case .single(let location) = result else {
            return XCTFail("Expected single result")
        }
        XCTAssertEqual(location.displayName, "first")
    }

    func testNavigationEngineAsksOnlyPrimaryProvidersWhenOneClaimsTheContext() async {
        let fallback = MockNavigationProvider(name: "Fallback", result: .single(makeLocation(name: "fallback")))
        let primary = MockNavigationProvider(name: "Primary", result: nil, isPrimary: true)
        let engine = NavigationEngine(providers: [primary, fallback])
        let context = makeNavigationContext(documentID: DocumentID(), text: "foo", offset: 0)
        let navigated = await engine.navigate(context: context)
        XCTAssertNil(navigated, "A primary provider with no answer must not fall through to a fallback")
        let collected = await engine.collect(context: context)
        XCTAssertTrue(collected.isEmpty)
    }

    func testNavigationEngineUsesPrimaryResultOverEarlierFallback() async {
        let fallback = MockNavigationProvider(name: "Fallback", result: .single(makeLocation(name: "fallback")))
        let primary = MockNavigationProvider(name: "Primary", result: .single(makeLocation(name: "primary")), isPrimary: true)
        let engine = NavigationEngine(providers: [fallback, primary])
        let context = makeNavigationContext(documentID: DocumentID(), text: "foo", offset: 0)
        guard case .single(let location)? = await engine.navigate(context: context) else {
            return XCTFail("Expected single result")
        }
        XCTAssertEqual(location.displayName, "primary")
    }

    func testFindReferencesProviderSkipsConfiguredLanguages() async {
        let index = SymbolIndex()
        let documentID = DocumentID()
        let symbol = Symbol(name: "foo", kind: .function, documentID: documentID, range: makeRange(line: 0, startColumn: 0, endColumn: 3))
        await index.index([symbol], for: documentID)
        let context = makeNavigationContext(documentID: documentID, text: "foo", offset: 0, kind: .references, languageIdentifier: "java")
        let skipping = FindReferencesProvider(index: index, skippingLanguages: ["java"])
        let skipped = await skipping.provide(context: context)
        XCTAssertNil(skipped)
        let plain = FindReferencesProvider(index: index)
        let found = await plain.provide(context: context)
        XCTAssertNotNil(found)
    }

    func testNavigationEngineCollectsAllResults() async {
        let first = MockNavigationProvider(name: "First", result: .single(makeLocation(name: "first")))
        let second = MockNavigationProvider(name: "Second", result: .single(makeLocation(name: "second")))
        let engine = NavigationEngine(providers: [first, second])
        let context = makeNavigationContext(documentID: DocumentID(), text: "foo", offset: 0)
        let results = await engine.collect(context: context)
        XCTAssertEqual(results.count, 2)
    }

    /// F-14: a stalled higher-priority provider must not hold go-to-definition past the grace period.
    func testNavigateReturnsFastAnswerPastStalledProvider() async {
        let slow = MockNavigationProvider(
            name: "Slow",
            result: .single(makeLocation(name: "slow")),
            delay: .seconds(30)
        )
        let fast = MockNavigationProvider(name: "Fast", result: .single(makeLocation(name: "fast")))
        let engine = NavigationEngine(providers: [slow, fast], priorityGrace: .milliseconds(50))
        let started = ContinuousClock.now
        let result = await engine.navigate(context: makeNavigationContext(documentID: DocumentID(), text: "foo", offset: 0))
        guard case .single(let location) = result else {
            return XCTFail("Expected single result")
        }
        XCTAssertEqual(location.displayName, "fast")
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5))
    }

    /// F-14: a provider that ignores cancellation still must not hold the answer.
    func testNavigateIgnoresUncooperativeProvider() async {
        let stuck = UncooperativeNavigationProvider(seconds: 3)
        let fast = MockNavigationProvider(name: "Fast", result: .single(makeLocation(name: "fast")))
        let engine = NavigationEngine(providers: [stuck, fast], priorityGrace: .milliseconds(50))
        let started = ContinuousClock.now
        let result = await engine.navigate(context: makeNavigationContext(documentID: DocumentID(), text: "foo", offset: 0))
        guard case .single(let location) = result else {
            return XCTFail("Expected single result")
        }
        XCTAssertEqual(location.displayName, "fast")
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(1))
    }

    /// F-14: collect is bounded by the grace period too — a stalled provider yields a partial
    /// result, not a hang.
    func testCollectBoundsWaitOnStalledProvider() async {
        let slow = MockNavigationProvider(
            name: "Slow",
            result: .single(makeLocation(name: "slow")),
            delay: .seconds(30)
        )
        let fast = MockNavigationProvider(name: "Fast", result: .single(makeLocation(name: "fast")))
        let engine = NavigationEngine(providers: [slow, fast], priorityGrace: .milliseconds(50))
        let started = ContinuousClock.now
        let results = await engine.collect(context: makeNavigationContext(documentID: DocumentID(), text: "foo", offset: 0))
        XCTAssertEqual(results.count, 1)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5))
    }

    func testStreamYieldsAPartialProviderResultsAsTheyArrive() async {
        let one = NavigationResult.single(makeLocation(name: "one"))
        let two = NavigationResult.multiple([makeLocation(name: "one"), makeLocation(name: "two")])
        let provider = StreamingNavigationProvider(updates: [one, two], delay: .milliseconds(20))
        let fallback = MockNavigationProvider(name: "Fallback", result: .single(makeLocation(name: "fallback")))
        let engine = NavigationEngine(providers: [fallback, provider])
        var collected: [NavigationResult] = []
        for await result in await engine.stream(context: makeNavigationContext(documentID: DocumentID(), text: "foo", offset: 0, kind: .references)) {
            collected.append(result)
        }
        XCTAssertEqual(collected.count, 2)
        XCTAssertEqual(collected.map(\.locations.count), [1, 2])
        XCTAssertEqual(collected.last?.locations.map(\.displayName), ["one", "two"])
    }

    func testStreamFallsBackToAProviderThatDoesNotStream() async {
        let provider = MockNavigationProvider(name: "Plain", result: .single(makeLocation(name: "plain")))
        let engine = NavigationEngine(providers: [provider])
        var collected: [NavigationResult] = []
        for await result in await engine.stream(context: makeNavigationContext(documentID: DocumentID(), text: "foo", offset: 0, kind: .references)) {
            collected.append(result)
        }
        XCTAssertEqual(collected.map { $0.locations.map(\.displayName) }, [["plain"]])
    }

    func testStreamStopsWhenTheConsumerCancels() async {
        let updates = (0..<100).map { NavigationResult.single(makeLocation(name: "hit\($0)")) }
        let provider = StreamingNavigationProvider(updates: updates, delay: .milliseconds(50))
        let engine = NavigationEngine(providers: [provider])
        let stream = await engine.stream(context: makeNavigationContext(documentID: DocumentID(), text: "foo", offset: 0, kind: .references))
        let task = Task {
            var count = 0
            for await _ in stream {
                count += 1
                if count == 1 { break }
            }
            return count
        }
        let count = await task.value
        XCTAssertEqual(count, 1)
    }

    func testSymbolIndexPrefixAndExactSearch() async {
        let index = SymbolIndex()
        let documentID = DocumentID()
        let alpha = Symbol(name: "alpha", kind: .function, documentID: documentID, range: makeRange(line: 0, startColumn: 0, endColumn: 5))
        let beta = Symbol(name: "beta", kind: .function, documentID: documentID, range: makeRange(line: 0, startColumn: 0, endColumn: 4))
        await index.index([alpha, beta], for: documentID)

        let prefixResults = await index.search(prefix: "al")
        XCTAssertEqual(prefixResults.map(\.name), ["alpha"])

        let exactResults = await index.search(exact: "beta")
        XCTAssertEqual(exactResults.map(\.name), ["beta"])
    }
}

private actor StreamingNavigationProvider: NavigationProvider {
    let name = "Streaming"
    private let updates: [NavigationResult]
    private let delay: Duration?

    init(updates: [NavigationResult], delay: Duration? = nil) {
        self.updates = updates
        self.delay = delay
    }

    nonisolated func isPrimary(for context: NavigationContext) -> Bool { false }

    func provide(context: NavigationContext) async -> NavigationResult? {
        updates.last
    }

    func stream(context: NavigationContext) async -> AsyncStream<NavigationResult>? {
        let updates = updates
        let delay = delay
        return AsyncStream { continuation in
            let task = Task {
                for update in updates {
                    if let delay { try? await Task.sleep(for: delay) }
                    if Task.isCancelled { break }
                    continuation.yield(update)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

private actor MockNavigationProvider: NavigationProvider {
    let name: String
    let result: NavigationResult?
    private let primary: Bool
    private let delay: Duration?

    init(name: String, result: NavigationResult?, isPrimary: Bool = false, delay: Duration? = nil) {
        self.name = name
        self.result = result
        self.primary = isPrimary
        self.delay = delay
    }

    nonisolated func isPrimary(for context: NavigationContext) -> Bool {
        primary
    }

    func provide(context: NavigationContext) async -> NavigationResult? {
        if let delay {
            try? await Task.sleep(for: delay)
        }
        return result
    }
}

/// Waits on a dispatch timer, so cancelling its task does not end the wait.
private struct UncooperativeNavigationProvider: NavigationProvider {
    let seconds: Double
    let name = "Uncooperative"

    func provide(context: NavigationContext) async -> NavigationResult? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { continuation.resume() }
        }
        return .single(Location(
            documentID: DocumentID(),
            url: nil,
            range: EditorIntelligence.TextRange(
                start: TextPosition(line: 0, column: 0, utf16Offset: 0),
                end: TextPosition(line: 0, column: 0, utf16Offset: 0)
            ),
            displayName: "stuck"
        ))
    }
}

private func makeNavigationContext(
    documentID: DocumentID,
    text: String,
    offset: Int,
    kind: NavigationKind = .definition,
    languageIdentifier: String? = nil
) -> NavigationContext {
    let snapshot = TextSnapshot(version: 0, text: text)
    let position = TextPosition(line: 0, column: offset, utf16Offset: offset)
    let document = Document(
        id: documentID,
        url: nil,
        displayName: "test",
        contentSnapshot: snapshot,
        selection: Selection(range: TextRange(start: position, end: position)),
        cursor: Cursor(position: position),
        viewport: Viewport(x: 0, y: 0, width: 100, height: 100),
        languageIdentifier: languageIdentifier
    )
    return NavigationContext(
        document: document,
        cursor: Cursor(position: position),
        selection: Selection(range: TextRange(start: position, end: position)),
        kind: kind
    )
}

private func makeRange(line: Int, startColumn: Int, endColumn: Int) -> EditorIntelligence.TextRange {
    EditorIntelligence.TextRange(
        start: TextPosition(line: line, column: startColumn, utf16Offset: startColumn),
        end: TextPosition(line: line, column: endColumn, utf16Offset: endColumn)
    )
}

private func makeLocation(name: String) -> Location {
    Location(
        documentID: DocumentID(),
        url: nil,
        range: makeRange(line: 0, startColumn: 0, endColumn: 0),
        displayName: name
    )
}
