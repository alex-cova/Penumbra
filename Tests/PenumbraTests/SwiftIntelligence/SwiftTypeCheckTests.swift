import EditorIntelligence
import Foundation
import SwiftIntelligence
import XCTest

/// The native type errors. Every quiet case here is valid Swift that a looser check would mark red.
final class SwiftTypeCheckTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("swift-check-\(UUID().uuidString)")
            .standardizedFileURL
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    private static let model = """
    struct Box: Equatable, Codable {
        var width = 0
        private var secret = 0
        init(width: Int, height: Int = 0) {}
        init() {}
        func resize(to width: Int, animated: Bool = false) {}
        static var empty: Box { Box() }
        static func make(_ width: Int) -> Box { Box() }
        #if DEBUG
        var debugOnly: Int { 0 }
        #endif
    }
    extension Box {
        var area: Int { width }
    }
    enum Mode { case on, off }
    protocol Shape { func draw() }
    extension Shape { func outline() {} }
    final class Circle: Shape { func draw() {} }

    """

    private func findings(_ body: String, model: String = SwiftTypeCheckTests.model) async throws -> [String] {
        try model.write(to: root.appendingPathComponent("Model.swift"), atomically: true, encoding: .utf8)
        let url = root.appendingPathComponent("Use.swift")
        try body.write(to: url, atomically: true, encoding: .utf8)
        let index = SwiftIndex()
        await index.setRoot(root)
        let origin = TextPosition(line: 0, column: 0, utf16Offset: 0)
        let document = Document(
            url: url, displayName: "Use.swift", contentSnapshot: TextSnapshot(version: 1, text: body),
            selection: Selection(range: EditorIntelligence.TextRange(start: origin, end: origin)),
            cursor: Cursor(position: origin), viewport: Viewport(x: 0, y: 0, width: 800, height: 600),
            languageIdentifier: "swift")
        return await SwiftTypeCheckDiagnosticProvider(index: index).diagnostics(for: document)
            .map { "\($0.range.start.line + 1):\($0.code ?? "")" }
    }

    func testAMissingMemberOfAProjectTypeIsAnError() async throws {
        let found = try await findings("""
        func use(box: Box, circle: Circle) {
            box.heigth
            let other = Box()
            _ = other.widht
            Box.emtpy
            Mode.of
            circle.fill()
        }
        """)
        XCTAssertEqual(found, ["2:no-member", "4:no-member", "5:no-member", "6:no-member", "7:no-member"])
    }

    /// `main.swift`: a top-level `let` is a declaration, not a local binding.
    func testAGlobalOfTheFileIsTypedLikeALocal() async throws {
        let found = try await findings("""
        let box = Box()
        box.area
        box.heigth
        box.resize(width: 1)
        """)
        XCTAssertEqual(found, ["3:no-member", "4:argument-labels"])
    }

    func testAStringArgumentDoesNotHideTheTypeAndItsBracketsAreNotCounted() async throws {
        let model = "struct Tag { var name = \"\"; init(name: String) {} }\n"
        let found = try await findings("""
        let tag = Tag(name: "a) \\" (")
        tag.nmae
        let empty = Tag(name: "")
        empty.nmae
        _ = Tag(nmae: "x")
        let joined = Tag(name: "\\(1)")
        joined.nmae
        """, model: model)
        XCTAssertEqual(found, ["2:no-member", "4:no-member", "5:argument-labels"])
    }

    func testLabelsNoOverloadTakesAreAnError() async throws {
        let found = try await findings("""
        func use(box: Box) {
            box.resize(width: 1)
            box.resize(to: 1, animate: true)
            _ = Box(widht: 1)
            _ = Box.make(width: 1)
        }
        """)
        XCTAssertEqual(found, ["2:argument-labels", "3:argument-labels", "4:argument-labels", "5:argument-labels"])
        let bare = try await findings("""
        struct Counter {
            func add(_ value: Int, times: Int) {}
            func use() {
                add(1, times: 2)
                add(1)
                add(times: 2, 1)
            }
        }
        """)
        XCTAssertEqual(bare, ["5:argument-labels", "6:argument-labels"])
    }

    func testValidUsesStayQuiet() async throws {
        let found = try await findings("""
        struct Screen {
            let box: Box
            func use(other: Box, circle: Circle, maybe: Box?) throws {
                box.width = box.area
                self.box.area
                other.resize(to: 1)
                other.resize(to: 1, animated: true)
                _ = other.secret
                _ = other.debugOnly
                _ = other.hashValue
                _ = try JSONEncoder().encode(other)
                _ = Box(width: 1)
                _ = Box(width: 1, height: 2)
                _ = Box()
                _ = Box.empty
                _ = Box.make(1)
                _ = Box.resize(other)
                _ = [1].map(Box.make(_:))
                _ = Mode.on
                circle.draw()
                circle.outline()
                maybe.map { $0 }
                let text = Box().area.description
                _ = text.count
                let later = Box.empty
                _ = later.anything
                let chained = Box()
                    .area
                _ = chained.magnitude
            }
        }
        """)
        XCTAssertEqual(found, [])
    }

    func testTypesThatCouldHaveMembersTheIndexCannotSeeAreNotJudged() async throws {
        let model = """
        import SwiftUI
        struct Screen: View { var body: some View { Text("") } }
        @Observable final class Store {}
        struct Pair<T> {}
        struct Twin {}
        struct Outer { struct Twin {} }
        struct Aliased {}
        typealias Other = Aliased
        extension Other { func added() {} }
        final class Legacy: NSObject {}
        @dynamicMemberLookup struct Loose {}
        """
        let found = try await findings("""
        func use(screen: Screen, store: Store, pair: Pair, twin: Twin, aliased: Aliased, legacy: Legacy, loose: Loose, text: String) {
            screen.padding()
            store.anything
            pair.anything
            twin.anything
            aliased.added()
            legacy.description
            loose.anything
            text.anything
        }
        """, model: model)
        XCTAssertEqual(found, [])
    }

    /// This repository compiles, so anything reported in it is a false error. Slow (it reads every file).
    func testTheRepositorysOwnSwiftHasNoFindings() async throws {
        guard ProcessInfo.processInfo.environment["SWIFT_PARITY"] == "1" else {
            throw XCTSkip("Runs only with SWIFT_PARITY=1")
        }
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .standardizedFileURL
        let index = SwiftIndex()
        await index.setRoot(repository)
        let provider = SwiftTypeCheckDiagnosticProvider(index: index)
        let origin = TextPosition(line: 0, column: 0, utf16Offset: 0)
        var found: [String] = []
        var files = 0
        for folder in ["Sources", "Umbra/Sources", "Packages"] {
            let enumerator = FileManager.default.enumerator(
                at: repository.appendingPathComponent(folder), includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            while let url = enumerator?.nextObject() as? URL {
                guard url.pathExtension == "swift", !url.path.contains("/Fixtures/"),
                      let text = try? String(contentsOf: url, encoding: .utf8), await index.contains(url.standardizedFileURL)
                else { continue }
                files += 1
                let document = Document(
                    url: url, displayName: url.lastPathComponent, contentSnapshot: TextSnapshot(version: 1, text: text),
                    selection: Selection(range: EditorIntelligence.TextRange(start: origin, end: origin)),
                    cursor: Cursor(position: origin), viewport: Viewport(x: 0, y: 0, width: 800, height: 600),
                    languageIdentifier: "swift")
                found += await provider.diagnostics(for: document)
                    .map { "\(url.lastPathComponent):\($0.range.start.line + 1) \($0.message)" }
            }
        }
        XCTAssertGreaterThan(files, 500)
        try? found.joined(separator: "\n").write(
            to: FileManager.default.temporaryDirectory.appendingPathComponent("swift-check-repository.txt"),
            atomically: true, encoding: .utf8)
        XCTAssertEqual(found, [])
    }

    func testANameADependencyMightAlsoDeclareIsNotJudged() async throws {
        let found = try await findings("""
        import MongoKitten
        func use(box: Box) {
            box.anything
            _ = Box(other: 1)
        }
        """)
        XCTAssertEqual(found, [])
    }

    func testAFileWithACompilationConditionIsNotJudged() async throws {
        let found = try await findings("""
        func use(box: Box) {
            #if os(Linux)
            box.linuxOnly()
            #endif
        }
        """)
        XCTAssertEqual(found, [])
    }
}
