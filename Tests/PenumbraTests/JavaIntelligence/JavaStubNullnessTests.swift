import XCTest
@testable import JavaIntelligence

/// A method stub records what the annotations on its result promise, from a source file, from a class file (declaration
/// annotations of either retention and JSpecify-style type annotations) and through the shard encoding, so a call into
/// another file or a dependency can be judged without parsing its declaration.
final class JavaStubNullnessTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("stub-nullness-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func nullness(_ stubs: [JavaClassStub], _ method: String) -> JavaDeclaredNullness? {
        stubs.flatMap(\.methods).first { $0.name == method }?.returnNullness
    }

    // MARK: Source

    private let sourceFile = """
    package p;
    import java.util.List;
    public class Api {
        @Nullable public String nullable() { return null; }
        @org.jetbrains.annotations.NotNull String nonNull() { return ""; }
        @CheckForNull String checkForNull() { return null; }
        @Nullable @NonNull String both() { return ""; }
        @Deprecated String unrelated() { return ""; }
        String plain() { return ""; }
        @Nullable String[] elements() { return null; }
        @Nullable List<String> generic() { return null; }
        @Nullable void nothing() {}
    }
    """

    func testASourceStubRecordsTheNullnessItsAnnotationsPromise() {
        let stubs = JavaSourceStubBuilder.build(source: sourceFile, url: URL(fileURLWithPath: "/p/Api.java")).classes
        XCTAssertEqual(nullness(stubs, "nullable"), .nullable)
        XCTAssertEqual(nullness(stubs, "nonNull"), .nonNull, "a qualified annotation name counts by its simple name")
        XCTAssertEqual(nullness(stubs, "checkForNull"), .nullable)
        XCTAssertNil(nullness(stubs, "both"), "contradictory promises promise nothing")
        XCTAssertNil(nullness(stubs, "unrelated"))
        XCTAssertNil(nullness(stubs, "plain"))
        XCTAssertNil(nullness(stubs, "elements"), "`@Nullable String[]` is about the elements in one convention and the array in the other")
        XCTAssertEqual(nullness(stubs, "generic"), .nullable)
        XCTAssertNil(nullness(stubs, "nothing"), "a void result is never null, whatever the annotation says")
    }

    // MARK: The shard

    func testTheNullnessSurvivesTheShardEncoding() throws {
        let stubs = JavaSourceStubBuilder.build(source: sourceFile, url: URL(fileURLWithPath: "/p/Api.java")).classes
        let shard = directory.appendingPathComponent("a.idx")
        try JavaIndexShardWriter().write(stubs, stamp: JavaStamp(size: 0, modificationDate: 0), to: shard)
        let reader = try JavaIndexShardReader(url: shard)
        let read = try XCTUnwrap(reader.classStub(named: "p.Api"))
        XCTAssertEqual(nullness([read], "nullable"), .nullable)
        XCTAssertEqual(nullness([read], "nonNull"), .nonNull)
        XCTAssertNil(nullness([read], "plain"))
        XCTAssertEqual(read, stubs.first { $0.qualifiedName == "p.Api" })
    }

    func testTheShardListsTheNamesOfItsNullableMethods() throws {
        let stubs = JavaSourceStubBuilder.build(source: sourceFile, url: URL(fileURLWithPath: "/p/Api.java")).classes
        let shard = directory.appendingPathComponent("names.idx")
        try JavaIndexShardWriter().write(stubs, stamp: JavaStamp(size: 0, modificationDate: 0), to: shard)
        let reader = try JavaIndexShardReader(url: shard)
        XCTAssertEqual(reader.nullableMethodNames, ["nullable", "checkForNull", "generic"], "@NonNull ones and unannotated ones are not listed")
        let empty = directory.appendingPathComponent("empty.idx")
        try JavaIndexShardWriter().write([], stamp: JavaStamp(size: 0, modificationDate: 0), to: empty)
        XCTAssertEqual(try JavaIndexShardReader(url: empty).nullableMethodNames, [])
    }

    func testTheShardFormatWasBumpedSoOlderShardsAreRebuilt() {
        XCTAssertGreaterThanOrEqual(JavaIndexShardWriter.formatVersion, 5)
    }

    // MARK: Class files

    private func compileApi() async throws -> JavaClassStub {
        try await JavaAnnotatedLibraryFixture.compile("p.Api", in: directory)
    }

    func testAClassFileRecordsNullnessFromDeclarationAndTypeAnnotations() async throws {
        let api = try await compileApi()
        XCTAssertEqual(nullness([api], "jspecify"), .nullable, "a JSpecify type annotation on the return type")
        XCTAssertEqual(nullness([api], "jetbrains"), .nullable, "JetBrains' has CLASS retention: an invisible annotation")
        XCTAssertEqual(nullness([api], "notNull"), .nonNull)
        XCTAssertEqual(nullness([api], "checkForNull"), .nullable, "a runtime declaration annotation")
        XCTAssertNil(nullness([api], "unrelated"))
        XCTAssertNil(nullness([api], "plain"))
    }

    func testATypeAnnotationInsideTheTypeIsNotAboutTheResult() async throws {
        let api = try await compileApi()
        XCTAssertNil(nullness([api], "elements"), "`@Nullable String[]` annotates the elements: the type path leads into the array")
        XCTAssertEqual(nullness([api], "arrayItself"), .nullable, "`String @Nullable []` annotates the array itself")
        XCTAssertNil(nullness([api], "typeArgument"), "`List<@Nullable String>` annotates a type argument")
    }

    func testAParameterAnnotationIsNotTheResultsNullness() async throws {
        let api = try await compileApi()
        let method = try XCTUnwrap(api.methods.first { $0.name == "jetbrains" })
        XCTAssertEqual(method.returnNullness, .nullable, "it is the method's own annotation, not the parameter's")
        let plain = try XCTUnwrap(api.methods.first { $0.name == "plain" })
        XCTAssertNil(plain.returnNullness)
    }

    func testTheClassFileNullnessSurvivesTheShard() async throws {
        let api = try await compileApi()
        let shard = directory.appendingPathComponent("lib.idx")
        try JavaIndexShardWriter().write([api], stamp: JavaStamp(size: 0, modificationDate: 0), to: shard)
        XCTAssertEqual(try JavaIndexShardReader(url: shard).nullableMethodNames, ["jspecify", "jetbrains", "checkForNull", "arrayItself"])
        let read = try XCTUnwrap(try JavaIndexShardReader(url: shard).classStub(named: "p.Api"))
        XCTAssertEqual(nullness([read], "jspecify"), .nullable)
        XCTAssertEqual(nullness([read], "notNull"), .nonNull)
        XCTAssertEqual(read, api)
    }
}
