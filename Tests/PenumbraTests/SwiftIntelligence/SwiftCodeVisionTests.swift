import EditorIntelligence
import Foundation
import SwiftIntelligence
import XCTest

final class SwiftCodeVisionTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("swift-code-vision-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// The lenses of the first file, as `name: label, label`.
    private func lenses(_ files: [String: String], opening name: String) async throws -> [String: String] {
        for (file, text) in files {
            try text.write(to: root.appendingPathComponent(file), atomically: true, encoding: .utf8)
        }
        let index = SwiftIndex()
        await index.setRoot(root)
        let provider = SwiftCodeVisionProvider(index: index)
        let text = try XCTUnwrap(files[name])
        let start = TextPosition(line: 0, column: 0, utf16Offset: 0)
        let document = Document(
            url: root.appendingPathComponent(name), displayName: name,
            contentSnapshot: TextSnapshot(version: 1, text: text),
            selection: Selection(range: TextRange(start: start, end: start)), cursor: Cursor(position: start),
            viewport: Viewport(x: 0, y: 0, width: 800, height: 600), languageIdentifier: "swift")
        let anchors = await provider.codeVisionAnchors(for: document)
        var result: [String: String] = [:]
        for lens in await provider.codeVision(for: document, anchors: anchors) {
            let tail = (text as NSString).substring(from: lens.utf16Offset)
            let symbol = String(tail.prefix { $0.isLetter || $0.isNumber || $0 == "_" })
            result[symbol] = lens.entries.map(\.text).joined(separator: ", ")
        }
        return result
    }

    func testUsagesAreCountedAcrossFiles() async throws {
        let found = try await lenses([
            "A.swift": "struct Greeter {\n    func greet() {}\n    func unused() {}\n    private func secret() { secret() }\n}\n",
            "B.swift": "func use() {\n    let g = Greeter()\n    g.greet()\n    g.greet()\n}\n"
        ], opening: "A.swift")
        XCTAssertEqual(found["Greeter"], "1 usage")
        XCTAssertEqual(found["greet"], "2 usages")
        XCTAssertEqual(found["unused"], "no usages")
        XCTAssertEqual(found["secret"], "1 usage")
    }

    func testAnUnresolvableUseNeverReadsAsAnExactCount() async throws {
        let found = try await lenses([
            "A.swift": "struct Box {\n    func open() {}\n    func shut() {}\n}\nfunc use(box: Box) {\n    box.shut()\n    mystery().open()\n    mystery().shut()\n}\n"
        ], opening: "A.swift")
        XCTAssertEqual(found["open"], "", "maybe used: no claim at all")
        XCTAssertEqual(found["shut"], "1+ usages")
    }

    func testProtocolsAndClassesCountWhatIsBelowThem() async throws {
        let found = try await lenses([
            "A.swift": "protocol Shape {\n    func area() -> Double\n}\nclass Base {\n    func run() {}\n}\nclass Leaf {}\n",
            "B.swift": "struct Square: Shape {\n    func area() -> Double { 1 }\n}\nstruct Circle {}\nextension Circle: Shape {\n    func area() -> Double { 3 }\n}\nclass Sub: Base {\n    override func run() {}\n}\n"
        ], opening: "A.swift")
        XCTAssertTrue(found["Shape"]?.hasSuffix("2 implementations") == true, "\(found)")
        XCTAssertTrue(found["area"]?.hasSuffix("2 implementations") == true, "\(found)")
        XCTAssertTrue(found["Base"]?.hasSuffix("1 subclass") == true, "\(found)")
        XCTAssertTrue(found["run"]?.hasSuffix("1 override") == true, "\(found)")
        XCTAssertFalse(found["Leaf"]?.contains("subclass") == true, "\(found)")
    }
}
