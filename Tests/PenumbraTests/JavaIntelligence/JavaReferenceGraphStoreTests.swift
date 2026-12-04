import XCTest
@testable import JavaIntelligence

final class JavaReferenceGraphStoreTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("xrefs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func entry(_ path: String, symbols: [String], names: Set<String> = [], surface: UInt64 = 7, hierarchy: UInt64 = 9) -> JavaReferenceGraphEntry {
        let references = symbols.enumerated().map { index, symbol in
            JavaStoredReference(
                symbol: symbol, byteStart: index * 10, byteLength: 4,
                kind: [.declaration, .read, .write, .call, .typeReference, .import, .constructorCall, .methodReference][index % 8],
                confidence: index % 3 == 0 ? .ambiguous : .exact)
        }
        return JavaReferenceGraphEntry(
            relativePath: path, stamp: JavaStamp(size: Int64(100 + symbols.count), modificationDate: 12.5),
            references: JavaFileReferences(references: references, declarations: Dictionary(uniqueKeysWithValues: names.enumerated().map { ($1, UInt64($0 + 1) &* 0x9E37_79B9_7F4A_7C15) }), surfaceHash: surface, hierarchyHash: hierarchy, hierarchy: ["p.\(path.count)\u{1F}Base,Runnable", "p.Inner\u{1F}"], contentHash: surface &* 31 &+ 5))
    }

    func testADamagedRangeSurvivesTheShard() throws {
        var damaged = entry("a/Red.java", symbols: ["T|p.Red", "M|p.Red|go|"], names: ["Red", "go"])
        damaged.references.damaged = [40..<90, 120..<125]
        let clean = entry("a/Clean.java", symbols: ["T|p.Clean"], names: ["Clean"])
        let url = directory.appendingPathComponent("xrefs.idx")
        try JavaReferenceGraphShardWriter().write([damaged, clean], to: url)
        let reader = try JavaReferenceGraphShardReader(url: url)
        XCTAssertEqual(reader.files.map(\.damagedCount), [2, 0])
        XCTAssertEqual(reader.allEntries(), [damaged, clean])
    }

    func testAShardRoundTripsEveryFileExactly() throws {
        let entries = [
            entry("a/A.java", symbols: ["T|p.A", "M|p.A|run|int", "M|p.A|run|int", "?M|run", "F|p.A|x", "C|p.A|", "T|p.B", "M|p.B|go|"], names: ["A", "run", "x"]),
            entry("b/B.java", symbols: ["T|p.A"], names: ["B"], surface: 1, hierarchy: 2),
            entry("c/Empty.java", symbols: [], names: []),
        ]
        let url = directory.appendingPathComponent("xrefs.idx")
        try JavaReferenceGraphShardWriter().write(entries, to: url)
        let reader = try JavaReferenceGraphShardReader(url: url)
        XCTAssertEqual(reader.files.map(\.relativePath), ["a/A.java", "b/B.java", "c/Empty.java"])
        XCTAssertEqual(reader.allEntries(), entries)
        XCTAssertEqual(reader.files[1].surfaceHash, 1)
        XCTAssertEqual(reader.files[1].hierarchyHash, 2)
        XCTAssertEqual(reader.files[1].contentHash, 36, "the hash of the text the answers came from travels with them")
        XCTAssertEqual(reader.files[0].stamp, JavaStamp(size: 108, modificationDate: 12.5))
    }

    func testTheSymbolPostingsNameTheFilesThatReferenceIt() throws {
        let url = directory.appendingPathComponent("xrefs.idx")
        try JavaReferenceGraphShardWriter().write([
            entry("A.java", symbols: ["T|p.A", "M|p.A|run|"]), entry("B.java", symbols: ["T|p.A"]), entry("C.java", symbols: ["F|p.C|x"]),
        ], to: url)
        let reader = try JavaReferenceGraphShardReader(url: url)
        XCTAssertEqual(reader.fileIDs(referencing: "T|p.A"), [0, 1])
        XCTAssertEqual(reader.fileIDs(referencing: "M|p.A|run|"), [0])
        XCTAssertEqual(reader.fileIDs(referencing: "T|nothing"), [])
        XCTAssertEqual(reader.fileIndex(forRelativePath: "C.java"), 2)
        XCTAssertNil(reader.fileIndex(forRelativePath: "D.java"))
    }

    func testDamageIsRefusedNotMisread() throws {
        let url = directory.appendingPathComponent("xrefs.idx")
        try JavaReferenceGraphShardWriter().write([entry("A.java", symbols: ["T|p.A"])], to: url)
        var bytes = try Data(contentsOf: url)

        var wrongMagic = bytes
        wrongMagic[0] = 0x58
        let magicURL = directory.appendingPathComponent("magic.idx")
        try wrongMagic.write(to: magicURL)
        XCTAssertThrowsError(try JavaReferenceGraphShardReader(url: magicURL))

        var wrongVersion = bytes
        wrongVersion[4] = 99
        let versionURL = directory.appendingPathComponent("version.idx")
        try wrongVersion.write(to: versionURL)
        XCTAssertThrowsError(try JavaReferenceGraphShardReader(url: versionURL))

        bytes.removeLast(bytes.count / 2)
        let truncatedURL = directory.appendingPathComponent("truncated.idx")
        try bytes.write(to: truncatedURL)
        XCTAssertThrowsError(try JavaReferenceGraphShardReader(url: truncatedURL))
    }

    func testTheShardHasItsOwnPathBesideTheOthers() {
        let paths = JavaIndexPaths(root: directory)
        let source = URL(fileURLWithPath: "/proj/src")
        XCTAssertEqual(paths.projectReferenceGraphShard(for: source).lastPathComponent, "xrefs.idx")
        XCTAssertEqual(
            paths.projectReferenceGraphShard(for: source).deletingLastPathComponent(),
            paths.projectNameIndexShard(for: source).deletingLastPathComponent())
    }
}
