import XCTest
@testable import JavaIntelligence

/// The stored reference graph must answer exactly what a search of the same files answers. For every symbol a
/// feature-dense project declares, the usages read back from `JavaFileReferenceExtractor`'s output are compared, file
/// by file, with `JavaFileUsageResolver`'s.
final class JavaReferenceGraphParityTests: XCTestCase {
    private var fixture: JavaReferenceFixture!

    override func setUpWithError() throws {
        fixture = try JavaReferenceFixture()
    }

    static let project: [(String, String)] = [
        ("p/Shape.java", """
        package p;
        public interface Shape {
            double area();
            default String label() { return "shape " + area(); }
            static Shape unit() { return new Square(1); }
        }
        """),
        ("p/Square.java", """
        package p;
        public class Square extends Base implements Shape {
            public static final int SIDES = 4;
            private final double side;
            public Square(double side) { super("square"); this.side = side; }
            public Square() { this(1); }
            @Override public double area() { return side * side; }
            public double area(double scale) { return area() * scale; }
            public Square grow(Square other) { return new Square(side + other.side); }
        }
        """),
        ("p/Base.java", """
        package p;
        public abstract class Base {
            protected final String name;
            protected Base(String name) { this.name = name; }
            public String describe() { return name; }
            public abstract double area();
            public static int count(Base... shapes) { return shapes.length; }
        }
        """),
        ("p/Color.java", """
        package p;
        public enum Color {
            RED("r"), GREEN("g");
            private final String code;
            Color(String code) { this.code = code; }
            public String code() { return code; }
        }
        """),
        ("q/User.java", """
        package q;
        import p.*;
        import static p.Color.RED;
        import java.util.function.DoubleSupplier;
        import java.util.function.Function;
        class User<T extends Shape> {
            T held;
            Square sq = new Square(2);
            DoubleSupplier sup = sq::area;
            Function<Square, Double> fn = Square::area;
            double run(Square s, Shape shape, Unknown mystery) {
                double a = s.area() + s.area(2.0) + shape.area();
                String d = s.describe() + shape.label() + Shape.unit().label();
                Color c = RED;
                String code = Color.GREEN.code() + c.code();
                int n = Base.count(s, new Square(), s.grow(s));
                mystery.area();
                helper().area();
                Object read = mystery.name;
                long sides = Square.SIDES + s.SIDES;
                return a + n + sides + held.area();
            }
            class Inner extends Square {
                Inner() { super(3); }
                @Override public double area() { return super.area() + 1; }
            }
        }
        """),
    ]

    private func targets(of source: String, url: URL) -> [JavaSymbolID] {
        var ids: [JavaSymbolID] = []
        for stub in JavaSourceStubBuilder.build(source: source, url: url).classes {
            ids.append(.type(qualifiedName: stub.qualifiedName))
            for method in stub.methods {
                if method.isConstructor {
                    ids.append(.constructor(declaringClass: stub.qualifiedName, parameterKeys: JavaTypeKeys.keys(of: method)))
                } else {
                    ids.append(.method(declaringClass: stub.qualifiedName, name: method.name, parameterKeys: JavaTypeKeys.keys(of: method)))
                }
            }
            for field in stub.fields { ids.append(.field(declaringClass: stub.qualifiedName, name: field.name)) }
        }
        return ids
    }

    private func summary(_ usages: [JavaUsage]) -> [String] {
        usages.map { "\($0.byteRange.lowerBound)-\($0.byteRange.upperBound) \($0.kind) \($0.confidence)" }.sorted()
    }

    func testStoredReferencesEqualASearchOfEachFile() async throws {
        for (name, source) in Self.project { try fixture.add(name, source) }
        let environment = try await fixture.build()
        var allTargets: [JavaSymbolID] = []
        for (name, source) in Self.project { allTargets += targets(of: source, url: fixture.url(name)) }
        XCTAssertGreaterThan(allTargets.count, 25, "the fixture should declare plenty to compare")

        var compared = 0
        var nonEmpty = 0
        for (name, source) in Self.project {
            let url = fixture.url(name)
            let extracted = await JavaFileReferenceExtractor.extract(source: source, url: url, environment: environment)
            let stored = try XCTUnwrap(extracted, "\(name) did not extract")
            let locator = JavaUsageLocator(url: url, text: source)
            for target in allTargets {
                let expected = await JavaFileUsageResolver.usages(of: [target], source: source, url: url, environment: environment)[target] ?? []
                let actual = stored.usages(of: target, locator: locator)
                XCTAssertEqual(summary(actual), summary(expected), "\(target) in \(name)")
                compared += 1
                if !expected.isEmpty { nonEmpty += 1 }
            }
        }
        XCTAssertGreaterThan(nonEmpty, 40, "most comparisons should be over real usages, not two empty lists (\(nonEmpty) of \(compared))")
    }

    func testACallOnAnUntypedReceiverIsStoredAsANameOnlyAmbiguity() async throws {
        for (name, source) in Self.project { try fixture.add(name, source) }
        let environment = try await fixture.build()
        let source = try XCTUnwrap(Self.project.last?.1)
        let extracted = await JavaFileReferenceExtractor.extract(source: source, url: fixture.url("q/User.java"), environment: environment)
        let stored = try XCTUnwrap(extracted)
        XCTAssertTrue(stored.references.contains { $0.symbol == JavaSymbolKey.ambiguousMethod("area") && $0.confidence == .ambiguous })
    }

    func testABrokenFileIsNotStored() async throws {
        let broken = "package p;\npublic class Broken {\n    void run( {\n}\n"
        try fixture.add("p/Broken.java", broken)
        let environment = try await fixture.build()
        let stored = await JavaFileReferenceExtractor.extract(source: broken, url: fixture.url("p/Broken.java"), environment: environment)
        XCTAssertNil(stored, "a file that does not parse stays answered on demand")
    }

    func testOnlyTheNamesWhoseDeclarationsMovedAreChanged() {
        func references(_ source: String) -> JavaFileReferences {
            let surface = JavaDeclarationSurface.of(JavaSourceStubBuilder.build(source: source, url: URL(fileURLWithPath: "/p/T.java")))
            return JavaFileReferences(references: [], declarations: surface.declarations, surfaceHash: surface.surfaceHash,
                                      hierarchyHash: surface.hierarchyHash, hierarchy: surface.hierarchy)
        }
        let before = references("package p;\nclass T implements Runnable { public void run() {} int keep(int a) { return a; } }")
        XCTAssertEqual(references("package p;\nclass T implements Runnable { public void run() {} int keep(int a) { return a; } void added() {} }").changedNames(from: before), ["added"],
                       "an added member changes its own name and nothing else: not `run`, which every class declares")
        XCTAssertEqual(references("package p;\nclass T implements Runnable { public void run() {} int keep(long a) { return 0; } }").changedNames(from: before), ["keep"],
                       "a signature change moves the name even though the name is still there")
        XCTAssertEqual(references("package p;\nclass T implements Runnable { public void run() {} }").changedNames(from: before), ["keep"], "a removed member")
        XCTAssertEqual(references("package p;\nclass T implements Runnable { public void run() { int body = 1; } int keep(int a) { return a + 1; } }").changedNames(from: before), [],
                       "a body edit changes no name")
        XCTAssertEqual(references("package p;\nclass T {}").changedNames(from: nil), ["T"], "a new file: all of its names")
    }

    func testOnlyATypeThatKeepsExistingWithOtherSupertypesMovesTheHierarchy() {
        func references(_ source: String) -> JavaFileReferences {
            let surface = JavaDeclarationSurface.of(JavaSourceStubBuilder.build(source: source, url: URL(fileURLWithPath: "/p/T.java")))
            return JavaFileReferences(references: [], declarations: surface.declarations, surfaceHash: surface.surfaceHash,
                                      hierarchyHash: surface.hierarchyHash, hierarchy: surface.hierarchy)
        }
        let before = references("package p;\nclass A extends Base {}\nclass B {}")
        XCTAssertFalse(references("package p;\nclass A extends Base {}\nclass B {}\nclass C extends A {}").hierarchyMoved(from: before),
                       "a new type cannot change what an existing file meant: it can only be reached by its name")
        XCTAssertFalse(references("package p;\nclass A extends Base {}").hierarchyMoved(from: before), "nor can a removed one")
        XCTAssertTrue(references("package p;\nclass A extends Other {}\nclass B {}").hierarchyMoved(from: before))
        XCTAssertTrue(references("package p;\nclass A extends Base implements Runnable {}\nclass B {}").hierarchyMoved(from: before))
        XCTAssertFalse(before.hierarchyMoved(from: before))
    }

    func testTheSurfaceChangesWithASignatureAndNotWithABody() async throws {
        func surface(_ source: String) -> JavaDeclarationSurface.Result {
            JavaDeclarationSurface.of(JavaSourceStubBuilder.build(source: source, url: URL(fileURLWithPath: "/p/T.java")))
        }
        let base = surface("package p;\nclass T { int f(int a) { return a; } }")
        let body = surface("package p;\nclass T { int f(int a) { return a + 1; } }")
        XCTAssertEqual(base.surfaceHash, body.surfaceHash, "a body edit leaves the surface alone")
        let added = surface("package p;\nclass T { int f(int a) { return a; } void g() {} }")
        XCTAssertNotEqual(base.surfaceHash, added.surfaceHash)
        XCTAssertEqual(base.hierarchyHash, added.hierarchyHash, "adding a method does not move the hierarchy")
        XCTAssertNotNil(added.declarations["g"])
        let retyped = surface("package p;\nclass T { long f(int a) { return a; } }")
        XCTAssertNotEqual(base.surfaceHash, retyped.surfaceHash)
        let reparented = surface("package p;\nclass T extends Object { int f(int a) { return a; } }")
        XCTAssertNotEqual(base.hierarchyHash, reparented.hierarchyHash)
    }
}
