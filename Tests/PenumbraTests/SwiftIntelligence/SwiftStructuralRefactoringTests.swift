import Foundation
import SwiftIntelligence
import XCTest

/// Inline function, extract protocol, move type to file and encapsulate property. `‸` is the caret.
final class SwiftStructuralRefactoringTests: XCTestCase {
    private func caret(_ marked: String) -> (text: String, byte: Int) {
        let parts = marked.components(separatedBy: "‸")
        return (parts.joined(), parts[0].utf8.count)
    }

    private func apply(_ edits: [SwiftTextEdit], to text: String) -> String {
        var bytes = Array(text.utf8)
        for edit in edits.sorted(by: { $0.bytes.lowerBound > $1.bytes.lowerBound }) {
            bytes.replaceSubrange(edit.bytes, with: Array(edit.replacement.utf8))
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private func inlined(_ marked: String) -> String {
        let (text, byte) = caret(marked)
        switch SwiftInlineFunction.inline(in: text, caret: byte) {
        case .success(let outcome):
            return apply(outcome.edits, to: text)
        case .failure(let failure): return "refused: " + failure.message
        }
    }

    func testInlinesAnExpressionFunctionWithItsArguments() {
        XCTAssertEqual(
            inlined("func ‸double(_ x: Int) -> Int { return x * 2 }\nlet a = double(3 + 1)\nlet b = double(4) + 1\n"),
            "let a = (3 + 1) * 2\nlet b = (4 * 2) + 1\n")
    }

    func testInlinesAVoidFunctionIntoStatements() {
        XCTAssertEqual(
            inlined("func ‸greet(name: String) {\n    print(\"hi\")\n    print(name)\n}\nfunc run() {\n    greet(name: \"a\")\n}\n"),
            "func run() {\n    print(\"hi\")\n    print(\"a\")\n}\n")
    }

    func testRefusesWhatWouldChangeWhatRuns() {
        XCTAssertTrue(inlined("func ‸twice(_ x: Int) -> Int { x + x }\nlet a = twice(next())\n").hasPrefix("refused:"))
        XCTAssertTrue(inlined("func ‸f() -> Int { f() }\nlet a = f()\n").hasPrefix("refused:"))
        XCTAssertTrue(inlined("func ‸f() {}\nlet g = f\nfunc h() { f() }\n").hasPrefix("refused:"))
        XCTAssertTrue(inlined("struct S {\n    var n = 1\n    func ‸m() -> Int { n }\n}\nfunc f(s: S) -> Int { s.m() }\n").hasPrefix("refused:"))
    }

    func testExtractsAProtocolFromVisibleMembers() throws {
        let (text, byte) = caret("import Foundation\n\nstruct ‸Store {\n    private var cache = 0\n    let id: UUID\n    var count = 0\n    func save(_ item: String, force: Bool = false) throws {}\n}\n")
        let outcome = try SwiftExtractProtocol.extract(from: text, caret: byte, name: "Storing").get()
        XCTAssertTrue(apply(outcome.edits, to: text).contains("struct Store: Storing {"))
        XCTAssertEqual(outcome.file, """
        import Foundation

        protocol Storing {
            var id: UUID { get }
            var count: Int { get set }
            func save(_ item: String, force: Bool) throws
        }

        """)
    }

    func testMovesATypeWithItsDocCommentAndExtensions() throws {
        let (text, byte) = caret("import Foundation\n\nstruct A {}\n\n/// The second.\nstruct ‸B {}\n\nextension B {\n    func f() {}\n}\n")
        let outcome = try SwiftMoveTypeToFile.move(from: text, caret: byte).get()
        XCTAssertEqual(outcome.name, "B")
        XCTAssertEqual(apply(outcome.edits, to: text), "import Foundation\n\nstruct A {}\n")
        XCTAssertEqual(outcome.file, "import Foundation\n\n/// The second.\nstruct B {}\n\nextension B {\n    func f() {}\n}\n")
    }

    func testMoveRefusesWhenSomethingPrivateWouldBeLost() {
        let (text, byte) = caret("private let limit = 1\nstruct ‸B { let n = limit }\nstruct A {}\n")
        XCTAssertThrowsError(try SwiftMoveTypeToFile.move(from: text, caret: byte).get())
    }

    func testEncapsulateRefusesWhatARenameWouldBreak() {
        for source in [
            "struct U { var ‸name: String }\nlet u = U(name: \"a\")\n",
            "final class U: Codable { var ‸name = \"\" }\n",
            "final class U { var ‸name = \"\" }\nextension U: Decodable {}\n",
            "@Model final class U { var ‸name = \"\" }\n",
            "final class U { var ‸name = \"\" { didSet { name = name.lowercased() } } }\n",
        ] {
            let (text, byte) = caret(source)
            XCTAssertThrowsError(try SwiftEncapsulateProperty.edits(in: text, caret: byte).get(), source)
        }
        let (text, byte) = caret("struct U {\n    var ‸name: String\n    init(name: String) { self.name = name }\n}\n")
        XCTAssertNoThrow(try SwiftEncapsulateProperty.edits(in: text, caret: byte).get())
    }

    func testEncapsulatesAPropertyAndRewritesInitializerAssignments() throws {
        let (text, byte) = caret("final class C {\n    var ‸name: String\n    init(name: String) {\n        self.name = name\n    }\n    func f() { name = \"x\" }\n}\n")
        let result = apply(try SwiftEncapsulateProperty.edits(in: text, caret: byte).get(), to: text)
        XCTAssertEqual(result, """
        final class C {
            private var _name: String
            var name: String {
                get { _name }
                set { _name = newValue }
            }
            init(name: String) {
                self._name = name
            }
            func f() { name = "x" }
        }

        """)
    }
}

/// Every declaration of this package's Swift code, through all four: no edits may overlap, and what
/// they leave must still parse.
final class SwiftStructuralRefactoringRepositoryTests: XCTestCase {
    func testResultsOnRealCodeStillParse() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let folder = root.appendingPathComponent("Sources/SwiftIntelligence")
        let files = (FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
            .filter { $0.pathExtension == "swift" }.sorted { $0.path < $1.path }
        XCTAssertFalse(files.isEmpty)
        var applied: [String: Int] = [:]
        var problems: [String] = []
        let pattern = try NSRegularExpression(pattern: #"\b(?:func|var|struct|class|enum|actor) +([A-Za-z_][A-Za-z0-9_]*)"#)
        for url in files {
            let text = try String(contentsOf: url, encoding: .utf8)
            guard let before = SwiftAnalysis.parse(text), before.model.errors.isEmpty else { continue }
            var tried: [String: Int] = [:]
            for match in pattern.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length)) {
                let caret = (text as NSString).substring(to: match.range(at: 1).location).utf8.count
                func check(_ kind: String, _ edits: [SwiftTextEdit], new: String? = nil) {
                    // A handful of each per file is plenty, and every one parses the whole file.
                    guard tried[kind, default: 0] < 4 else { return }
                    tried[kind, default: 0] += 1
                    var bytes = Array(text.utf8)
                    var limit = bytes.count
                    for edit in edits.sorted(by: { $0.bytes.lowerBound > $1.bytes.lowerBound }) {
                        guard edit.bytes.upperBound <= limit else {
                            return problems.append("\(kind) \(url.lastPathComponent)@\(caret): overlapping edits")
                        }
                        limit = edit.bytes.lowerBound
                        bytes.replaceSubrange(edit.bytes, with: Array(edit.replacement.utf8))
                    }
                    for result in [String(decoding: bytes, as: UTF8.self), new].compactMap({ $0 }) {
                        if SwiftAnalysis.parse(result)?.model.errors.isEmpty != true {
                            problems.append("\(kind) \(url.lastPathComponent)@\(caret): does not parse")
                        }
                    }
                    applied[kind, default: 0] += 1
                }
                if case .success(let outcome) = SwiftInlineFunction.inline(in: text, caret: caret) {
                    check("inline", outcome.edits)
                }
                if case .success(let outcome) = SwiftExtractProtocol.extract(from: text, caret: caret, name: "ZzExtracted") {
                    check("protocol", outcome.edits, new: outcome.file)
                }
                if case .success(let outcome) = SwiftMoveTypeToFile.move(from: text, caret: caret) {
                    check("move", outcome.edits, new: outcome.file)
                }
                if case .success(let edits) = SwiftEncapsulateProperty.edits(in: text, caret: caret) {
                    check("encapsulate", edits)
                }
            }
        }
        print("structural refactorings applied: \(applied)")
        XCTAssertEqual(problems, [])
    }
}
