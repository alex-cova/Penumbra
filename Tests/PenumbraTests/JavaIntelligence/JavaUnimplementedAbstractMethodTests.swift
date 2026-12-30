import EditorIntelligence
import XCTest
@testable import JavaIntelligence

/// `unimplemented-abstract-method`: javac's `does.not.override.abstract`, with every missing method listed. The rule
/// is index-backed and must stay silent whenever the hierarchy is not fully known.
final class JavaUnimplementedAbstractMethodTests: XCTestCase {
    private var scratch: URL!
    private let url = URL(fileURLWithPath: "/proj/T.java")

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("java-unimplemented-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: scratch)
    }

    private func findings(_ source: String, libraries: [String], includeObject: Bool = true) async throws -> [JavaInspection] {
        let index = try await makeIndex(libraries: (includeObject ? [objectLib, enumLib, recordLib] : []) + libraries)
        let tree = try XCTUnwrap(JavaSyntaxParser().parse(source))
        let context = try XCTUnwrap(JavaInspectionContext(source: source, tree: tree, url: url, index: index))
        return await JavaInspectionRunner.runTyped(context: context, enabled: [.unimplementedAbstractMethod])
            .filter { $0.id == JavaInspectionRule.unimplementedAbstractMethod.code }
    }

    private func makeIndex(libraries: [String]) async throws -> JavaIndex {
        var stubs: [JavaClassStub] = []
        for (number, library) in libraries.enumerated() {
            let file = scratch.appendingPathComponent("Lib\(number).java")
            try library.write(to: file, atomically: true, encoding: .utf8)
            stubs.append(contentsOf: JavaSourceStubBuilder.build(source: library, url: file).classes)
        }
        let shard = scratch.appendingPathComponent("\(UUID().uuidString).idx")
        try JavaIndexShardWriter().write(stubs, stamp: JavaStamp(size: 0, modificationDate: 0), to: shard)
        let index = JavaIndex()
        await index.setSources([.init(precedence: 1, reader: try JavaIndexShardReader(url: shard))])
        return index
    }

    private let objectLib = """
    package java.lang;
    public class Object {
        public String toString() { return null; }
        public boolean equals(Object o) { return false; }
        public int hashCode() { return 0; }
    }
    """

    /// Source enums and records extend these; without them in the index the hierarchy is not closed and the rule
    /// (rightly) says nothing.
    private let enumLib = "package java.lang;\npublic abstract class Enum<E> { public final String name() { return null; } public final int ordinal() { return 0; } }"
    private let recordLib = "package java.lang;\npublic abstract class Record {\n    public abstract boolean equals(Object obj);\n    public abstract int hashCode();\n    public abstract String toString();\n}"

    private let widget = "public class Widget {}"

    private let processor = """
    public interface Processor {
        void apply(Widget w);
        int count();
        default String label() { return "p"; }
        static Processor none() { return null; }
    }
    """

    // MARK: From the JDK's class files

    /// Class files mark no method `default`; the reader has to work it out, or every JDK default method looks missing.
    func testAJDKInterfaceAsksOnlyForItsAbstractMethods() async throws {
        let fixture = JavaReferenceFixture.required(indexingJDK: true)
        let source = """
        package p;

        class Items implements Iterable<String> {
            public java.util.Iterator<String> iterator() { return null; }
        }
        """
        try fixture.add("p/Items.java", source)
        let environment = try await fixture.build()
        let tree = try XCTUnwrap(JavaSyntaxParser().parse(source))
        let context = try XCTUnwrap(JavaInspectionContext(
            source: source, tree: tree, url: fixture.url("p/Items.java"), index: environment.index
        ))
        let found = await JavaInspectionRunner.runTyped(context: context, enabled: [.unimplementedAbstractMethod])
        XCTAssertTrue(found.isEmpty, "\(found)")
    }

    /// A method far up the class chain implements an interface added lower down (`Component.getFont` and
    /// `MenuContainer`, which `Frame` implements).
    func testASuperclassMethodImplementsAnInterfaceAddedBelowIt() async throws {
        let root = "public class Root { public String font() { return null; } }"
        let base = "public class Base extends Root {}"
        let named = "public interface Named { String font(); }"
        let middle = "public class Middle extends Base implements Named {}"
        let found = try await findings("class Leaf extends Middle {}\n", libraries: [root, base, named, middle])
        XCTAssertTrue(found.isEmpty, "\(found)")
    }

    func testAJFrameSubclassNeedsNothing() async throws {
        let jdk = try ParityTestSupport.requireJDK()
        let stubs = try JDKIndexRoot.make(for: jdk).root.readStubs().filter { stub in
            guard case .jdkModule(let module) = stub.origin else {
                return false
            }
            return module == "java.base" || module == "java.desktop"
        }
        let shard = scratch.appendingPathComponent("\(UUID().uuidString).idx")
        try JavaIndexShardWriter().write(stubs, stamp: JavaStamp(size: 0, modificationDate: 0), to: shard)
        let index = JavaIndex()
        await index.setSources([.init(precedence: 3, reader: try JavaIndexShardReader(url: shard))])
        let source = "import javax.swing.JFrame;\nclass Window extends JFrame {}\n"
        let tree = try XCTUnwrap(JavaSyntaxParser().parse(source))
        let context = try XCTUnwrap(JavaInspectionContext(source: source, tree: tree, url: url, index: index))
        let found = await JavaInspectionRunner.runTyped(context: context, enabled: [.unimplementedAbstractMethod])
        XCTAssertTrue(found.isEmpty, "\(found)")
    }

    // MARK: Reported

    func testAClassThatImplementsNothingListsEveryMissingMethod() async throws {
        let source = "class Impl implements Processor {\n}\n"
        let found = try await findings(source, libraries: [widget, processor])
        XCTAssertEqual(found.count, 1)
        let message = try XCTUnwrap(found.first?.message)
        XCTAssertTrue(message.contains("Impl is not abstract"), message)
        XCTAssertTrue(message.contains("apply(Widget)"), message)
        XCTAssertTrue(message.contains("count()"), message)
        XCTAssertFalse(message.contains("label"), "a default method needs no implementation")
        XCTAssertFalse(message.contains("none"), "a static interface method is not inherited")
        XCTAssertEqual(found.first?.severity, .error)
    }

    func testTheFindingIsOnTheClassName() async throws {
        let source = "class Impl implements Processor {\n}\n"
        let found = try await findings(source, libraries: [widget, processor])
        let name = (source as NSString).range(of: "Impl")
        XCTAssertEqual(found.first?.range.start.utf16Offset, name.location)
        XCTAssertEqual(found.first?.range.end.utf16Offset, name.location + name.length)
    }

    func testOneMissingMethodNamesItsOwner() async throws {
        let source = "class Impl implements Processor {\n    public void apply(Widget w) {}\n}\n"
        let found = try await findings(source, libraries: [widget, processor])
        XCTAssertEqual(found.map(\.message), ["Impl is not abstract and does not override abstract method count() in Processor"])
    }

    func testAbstractClassMethodsToo() async throws {
        let base = "public abstract class Base { public abstract void run(); abstract int size(); public void helper() {} }"
        let found = try await findings("class Leaf extends Base {\n    public void run() {}\n}\n", libraries: [base])
        XCTAssertEqual(found.map(\.message), ["Leaf is not abstract and does not override abstract method size() in Base"])
    }

    func testAnAnonymousClassAndAnEnumConstantBody() async throws {
        let anonymous = "class T {\n    Processor p = new Processor() {\n        public int count() { return 0; }\n    };\n}\n"
        let found = try await findings(anonymous, libraries: [widget, processor])
        XCTAssertEqual(found.count, 1)
        XCTAssertTrue(found.first?.message.contains("Anonymous class derived from Processor") == true)
        XCTAssertTrue(found.first?.message.contains("apply(Widget)") == true)

        let constant = "enum Mode implements Processor {\n    A { public int count() { return 1; } },\n    B { public void apply(Widget w) {} public int count() { return 2; } };\n}\n"
        let enumFound = try await findings(constant, libraries: [widget, processor])
        XCTAssertEqual(enumFound.count, 1)
        XCTAssertTrue(enumFound.first?.message.contains("Mode.A") == true)
    }

    func testARecordAndAPlainEnum() async throws {
        let record = try await findings("record R(int x) implements Processor {}\n", libraries: [widget, processor])
        XCTAssertEqual(record.count, 1)
        let plainEnum = try await findings("enum E implements Processor { ONE, TWO }\n", libraries: [widget, processor])
        XCTAssertEqual(plainEnum.count, 1)
    }

    // MARK: Silent

    /// `java.lang.Record` declares `equals`, `hashCode` and `toString` abstract, and the compiler writes them.
    func testARecordOwesNothingItsCompilerWrites() async throws {
        let plain = try await findings("public record Order(long id, long amount) {\n}\n", libraries: [])
        XCTAssertEqual(plain.map(\.message), [])
        let accessor = try await findings(
            "interface HasID { long id(); }\nrecord Order(long id) implements HasID {}\n", libraries: [])
        XCTAssertEqual(accessor.map(\.message), [])
    }

    func testAFullyImplementedClassIsSilent() async throws {
        let source = "class Impl implements Processor {\n    public void apply(Widget w) {}\n    public int count() { return 1; }\n}\n"
        let silent = try await findings(source, libraries: [widget, processor])
        XCTAssertEqual(silent, [])
    }

    func testAbstractClassesAndInterfacesAreNotJudged() async throws {
        let abstractClass = try await findings("abstract class Impl implements Processor {}\n", libraries: [widget, processor])
        XCTAssertEqual(abstractClass, [])
        let interface = try await findings("interface Sub extends Processor {}\n", libraries: [widget, processor])
        XCTAssertEqual(interface, [])
    }

    func testAnImplementationInheritedFromASuperclassCounts() async throws {
        let base = "public class Base { public void apply(Widget w) {} public int count() { return 0; } }"
        let silent = try await findings("class Impl extends Base implements Processor {}\n", libraries: [widget, processor, base])
        XCTAssertEqual(silent, [])
    }

    func testGenericImplementationsAreMatchedThroughSubstitution() async throws {
        let handler = "public interface Handler<T> { void accept(T value); }"
        let direct = try await findings("class H implements Handler<String> {\n    public void accept(String s) {}\n}\n", libraries: [handler])
        XCTAssertEqual(direct, [])
        let base = "public abstract class Base<T> { public abstract void accept(T value); }"
        let mid = "public class Mid extends Base<String> { public void accept(String s) {} }"
        let leaf = try await findings("class Leaf extends Mid {}\n", libraries: [base, mid])
        XCTAssertEqual(leaf, [])
        let unimplemented = try await findings("class H implements Handler<String> {}\n", libraries: [handler])
        XCTAssertEqual(unimplemented.count, 1)
    }

    func testObjectMethodsDeclaredByAnInterfaceAreImplementedByObject() async throws {
        let comparator = "public interface Cmp<T> { int compare(T a, T b); boolean equals(Object o); }"
        let found = try await findings("class C implements Cmp<String> {\n    public int compare(String a, String b) { return 0; }\n}\n", libraries: [comparator])
        XCTAssertEqual(found, [])
    }

    func testAnEnumWhoseConstantsEachImplementTheMethodIsSilent() async throws {
        let source = "enum Op implements Processor {\n    A { public void apply(Widget w) {} public int count() { return 1; } },\n    B { public void apply(Widget w) {} public int count() { return 2; } };\n}\n"
        let silent = try await findings(source, libraries: [widget, processor])
        XCTAssertEqual(silent, [])
    }

    func testAnEnumOrRecordWithoutTheirJDKBaseClassesIndexedIsUnknown() async throws {
        let silent = try await findings("enum E implements Processor { ONE }\n", libraries: [widget, processor], includeObject: false)
        XCTAssertEqual(silent, [])
    }

    func testAnUnknownSupertypeMakesTheAnswerUnknown() async throws {
        // `Missing` is not in the index: the abstract methods it may declare are unknowable.
        let silent = try await findings("class Impl implements Missing {}\n", libraries: [widget])
        XCTAssertEqual(silent, [])
        let partly = try await findings("class Impl implements Processor, Missing {}\n", libraries: [widget, processor])
        XCTAssertEqual(partly, [])
    }

    func testALombokClassIsSilent() async throws {
        let lombokBase = "import lombok.Data;\n@Data public abstract class Base { public abstract void run(); }"
        let silent = try await findings("class Leaf extends Base {}\n", libraries: [lombokBase])
        XCTAssertEqual(silent, [])
    }

    // MARK: Catalogue

    func testItIsInTheCatalogueAndTheMergerKnowsItsJavacTwin() {
        XCTAssertEqual(JavaInspectionRule(code: "unimplemented-abstract-method"), .unimplementedAbstractMethod)
        XCTAssertEqual(JavaInspectionRule.unimplementedAbstractMethod.group, .compilerIssues)
        XCTAssertEqual(JavaInspectionRule.unimplementedAbstractMethod.defaultSeverity, .error)
        XCTAssertEqual(JavaDiagnosticsMerger.errorGroups(forInspection: "unimplemented-abstract-method"), ["compiler.err.does.not.override.abstract"])
        XCTAssertNotNil(JavaInspectionRegistry.typedInspection(for: .unimplementedAbstractMethod))
    }
}
