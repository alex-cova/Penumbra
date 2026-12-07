import EditorIntelligence
import XCTest

/// Two editors on one file (a split) ask the registry's routed providers about the same text.
final class SharedProviderResultsTests: XCTestCase {
    private struct Service: LanguageService {
        let name = "fake"
        let languageIdentifiers: Set<String> = ["x"]
        let providers: LanguageProviders
        var policy: LanguagePolicy { .none }
        var tier: LanguageServiceTier = .semantic
        var lineMarkerDescriptors: [LineMarkerDescriptor] { [] }
    }

    private final class Provider: InlayHintProviding, CodeVisionProviding, @unchecked Sendable {
        private let lock = NSLock()
        private var hintCalls = 0
        private var lensCalls = 0
        private var cancellations = 0
        private var isHeld = false
        var offsets = [2, 12, 22]

        var calls: Int { lock.withLock { hintCalls } }
        var lensRequests: Int { lock.withLock { lensCalls } }
        var cancelled: Int { lock.withLock { cancellations } }
        func hold(_ held: Bool) { lock.withLock { isHeld = held } }
        private var held: Bool { lock.withLock { isHeld } }

        func inlayHints(for document: Document, in range: EditorIntelligence.TextRange) async -> [EditorIntelligence.InlayHint] {
            lock.withLock { hintCalls += 1 }
            while held {
                if Task.isCancelled {
                    lock.withLock { cancellations += 1 }
                    return []
                }
                try? await Task.sleep(nanoseconds: 2_000_000)
            }
            return offsets.filter { $0 >= range.start.utf16Offset && $0 <= range.end.utf16Offset }
                .map { EditorIntelligence.InlayHint(utf16Offset: $0, label: "h\($0)") }
        }

        func codeVisionAnchors(for document: Document) async -> [Int] { offsets }

        func codeVision(for document: Document, anchors: [Int]) async -> [CodeVisionLens] {
            lock.withLock { lensCalls += 1 }
            return anchors.map { CodeVisionLens(utf16Offset: $0, entries: [CodeVisionEntry(id: "usages", text: "1 usage")]) }
        }
    }

    private let provider = Provider()
    private lazy var registry = LanguageServiceRegistry(services: [
        Service(providers: LanguageProviders(inlayHints: provider, codeVision: provider)),
    ])
    private let documentID = DocumentID()

    private func document(
        _ text: String = String(repeating: "x", count: 40), id: DocumentID? = nil, version: Int = 1
    ) -> Document {
        let zero = TextPosition(line: 0, column: 0, utf16Offset: 0)
        return Document(
            id: id ?? documentID, url: URL(fileURLWithPath: "/tmp/a.x"), displayName: "a.x",
            contentSnapshot: TextSnapshot(version: version, text: text),
            selection: Selection(range: EditorIntelligence.TextRange(start: zero, end: zero)), cursor: Cursor(position: zero),
            viewport: Viewport(x: 0, y: 0, width: 100, height: 100), languageIdentifier: "x"
        )
    }

    private func range(_ lower: Int, _ upper: Int) -> EditorIntelligence.TextRange {
        EditorIntelligence.TextRange(
            start: TextPosition(line: 0, column: lower, utf16Offset: lower),
            end: TextPosition(line: 0, column: upper, utf16Offset: upper)
        )
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<1000 where !condition() { try await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertTrue(condition())
    }

    func testASecondEditorIsServedWithoutAskingTheProviderAgain() async {
        let first = await registry.inlayHints.inlayHints(for: document(), in: range(0, 30))
        // The other pane numbers its documents on its own and is scrolled a little differently.
        let second = await registry.inlayHints.inlayHints(for: document(version: 9), in: range(10, 30))
        XCTAssertEqual(first.map(\.utf16Offset), [2, 12, 22])
        XCTAssertEqual(second.map(\.utf16Offset), [12, 22])
        XCTAssertEqual(provider.calls, 1)
    }

    func testARangeNotCoveredIsAsked() async {
        _ = await registry.inlayHints.inlayHints(for: document(), in: range(10, 20))
        let wider = await registry.inlayHints.inlayHints(for: document(), in: range(0, 30))
        XCTAssertEqual(wider.map(\.utf16Offset), [2, 12, 22])
        XCTAssertEqual(provider.calls, 2)
    }

    func testALongAnswerServesOnlyTheSameRequest() async {
        provider.offsets = Array(0..<80)
        let text = String(repeating: "x", count: 100)
        _ = await registry.inlayHints.inlayHints(for: document(text), in: range(0, 90))
        _ = await registry.inlayHints.inlayHints(for: document(text), in: range(0, 90))
        XCTAssertEqual(provider.calls, 1)
        _ = await registry.inlayHints.inlayHints(for: document(text), in: range(10, 20))
        XCTAssertEqual(provider.calls, 2, "a provider bounds its work, so a long answer may have gaps")
    }

    func testChangedTextOfTheSameLengthIsNeverServedFromTheOldAnswer() async {
        _ = await registry.inlayHints.inlayHints(for: document("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"), in: range(0, 30))
        _ = await registry.inlayHints.inlayHints(for: document("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaab"), in: range(0, 30))
        XCTAssertEqual(provider.calls, 2)
    }

    func testAnEditInAnotherDocumentDropsWhatWasShared() async {
        let other = DocumentID()
        _ = await registry.inlayHints.inlayHints(for: document(), in: range(0, 30))
        _ = await registry.inlayHints.inlayHints(for: document("class B {}", id: other), in: range(0, 5))
        _ = await registry.inlayHints.inlayHints(for: document(), in: range(0, 30))
        XCTAssertEqual(provider.calls, 2, "looking at another file keeps the answer")
        _ = await registry.inlayHints.inlayHints(for: document("class C {}", id: other), in: range(0, 5))
        _ = await registry.inlayHints.inlayHints(for: document(), in: range(0, 30))
        XCTAssertEqual(provider.calls, 4, "an edit there may have changed what this file's hints mean")
    }

    func testInvalidationAsksAgain() async {
        let hints = registry.inlayHints
        _ = await hints.inlayHints(for: document(), in: range(0, 30))
        hints.invalidateSharedInlayHints()
        _ = await hints.inlayHints(for: document(), in: range(0, 30))
        XCTAssertEqual(provider.calls, 2)
    }

    func testRequestsRunningTogetherAreOneRequestAndSurviveOneEditorLeaving() async throws {
        provider.hold(true)
        let hints = registry.inlayHints
        let document = document()
        let whole = range(0, 30)
        let part = range(10, 30)
        let first = Task { await hints.inlayHints(for: document, in: whole) }
        try await waitUntil { self.provider.calls == 1 }
        let second = Task { await hints.inlayHints(for: document, in: part) }
        try await Task.sleep(nanoseconds: 50_000_000)
        first.cancel()
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(provider.cancelled, 0, "someone still waits")
        provider.hold(false)
        let received = await second.value
        _ = await first.value
        XCTAssertEqual(received.map(\.utf16Offset), [12, 22])
        XCTAssertEqual(provider.calls, 1)
    }

    func testARequestNobodyWaitsForIsCancelledAndNotKept() async throws {
        provider.hold(true)
        let hints = registry.inlayHints
        let document = document()
        let whole = range(0, 30)
        let only = Task { await hints.inlayHints(for: document, in: whole) }
        try await waitUntil { self.provider.calls == 1 }
        only.cancel()
        _ = await only.value
        XCTAssertEqual(provider.cancelled, 1)
        provider.hold(false)
        let again = await hints.inlayHints(for: document, in: whole)
        XCTAssertEqual(again.count, 3)
        XCTAssertEqual(provider.calls, 2)
    }

    /// A host invalidates and then asks again, which cancels the request it had running. Forgetting that
    /// request must not stop the cancellation from reaching the provider, or the old work competes with the new.
    func testAnInvalidatedRequestIsStillCancelledWhenItsEditorGivesUp() async throws {
        provider.hold(true)
        let hints = registry.inlayHints
        let document = document()
        let whole = range(0, 30)
        let stale = Task { await hints.inlayHints(for: document, in: whole) }
        try await waitUntil { self.provider.calls == 1 }
        hints.invalidateSharedInlayHints()
        let fresh = Task { await hints.inlayHints(for: document, in: whole) }
        try await waitUntil { self.provider.calls == 2 }
        stale.cancel()
        try await waitUntil { self.provider.cancelled == 1 }
        provider.hold(false)
        _ = await stale.value
        let received = await fresh.value
        XCTAssertEqual(received.count, 3)
        XCTAssertEqual(provider.cancelled, 1, "only the stale request")
    }

    /// Both editors waiting on one request get their own range of it, whichever resumes first.
    func testEveryEditorSharingARequestGetsItsOwnRange() async throws {
        for _ in 0..<10 {
            registry.inlayHints.invalidateSharedInlayHints()
            provider.hold(true)
            let hints = registry.inlayHints
            let document = document()
            let whole = range(0, 30)
            let part = range(10, 30)
            let calls = provider.calls
            let first = Task { await hints.inlayHints(for: document, in: whole) }
            try await waitUntil { self.provider.calls == calls + 1 }
            let second = Task { await hints.inlayHints(for: document, in: part) }
            let third = Task { await hints.inlayHints(for: document, in: part) }
            try await Task.sleep(nanoseconds: 20_000_000)
            provider.hold(false)
            let (a, b, c) = (await first.value, await second.value, await third.value)
            XCTAssertEqual(a.map(\.utf16Offset), [2, 12, 22])
            XCTAssertEqual(b.map(\.utf16Offset), [12, 22])
            XCTAssertEqual(c.map(\.utf16Offset), [12, 22])
            XCTAssertEqual(provider.calls, calls + 1)
        }
    }

    func testCodeVisionLabelsAreShared() async {
        let first = await registry.codeVision.codeVision(for: document(), anchors: [2, 12, 22])
        let second = await registry.codeVision.codeVision(for: document(version: 4), anchors: [12])
        XCTAssertEqual(first.count, 3)
        XCTAssertEqual(second.map(\.utf16Offset), [12])
        XCTAssertEqual(provider.lensRequests, 1)
        registry.codeVision.invalidateSharedCodeVision()
        _ = await registry.codeVision.codeVision(for: document(), anchors: [12])
        XCTAssertEqual(provider.lensRequests, 2)
    }
}
