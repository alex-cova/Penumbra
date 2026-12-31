import XCTest
import EditorIntelligence
@testable import JavaIntelligence

final class JavaGoToImplementationTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("java-impl-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: scratch)
    }

    // MARK: - Types

    func testInterfaceNameInAReferenceListsEveryImplementor() async throws {
        let shape = try write("Shape.java", "interface Shape { double area(); }")
        let circle = try write("Circle.java", "class Circle implements Shape { public double area() { return 1; } }")
        let square = try write("Square.java", "class Square implements Shape { public double area() { return 2; } }")
        let other = try write("Other.java", "class Other { }")
        let hits = try await implementations("class T { €Shape s; }", indexing: [shape, circle, square, other])
        XCTAssertEqual(hits.map(\.text).sorted(), ["Circle", "Square"])
    }

    func testCaretOnATypeDeclarationNameListsSubtypesTransitively() async throws {
        let base = try write("Base.java", "abstract class Base { }")
        let mid = try write("Mid.java", "abstract class Mid extends Base { }")
        let leaf = try write("Leaf.java", "class Leaf extends Mid { }")
        let hits = try await implementations("abstract class €Base { }", url: base.url, indexing: [base, mid, leaf])
        XCTAssertEqual(hits.map(\.text).sorted(), ["Leaf", "Mid"])
    }

    func testTypeWithoutSubtypesResolvesToNothing() async throws {
        let lonely = try write("Lonely.java", "class Lonely { }")
        let result = try await navigate("class T { €Lonely l; }", indexing: [lonely])
        XCTAssertNil(result)
    }

    /// A project class below a library interface through a library class (`MyList extends
    /// AbstractList`, below `List`): the inheritor table does not see through the library, so this
    /// target keeps the closure scan.
    func testProjectClassBelowALibraryTypeThroughALibraryClassIsFound() async throws {
        func ref(_ name: String) -> JavaTypeRef { .classType(qualifiedName: name, arguments: [], outer: nil) }
        let library = [
            JavaClassStub(
                binaryName: "lib.Base", qualifiedName: "lib.Base", simpleName: "Base", packageName: "lib", kind: .interfaceKind,
                modifiers: [.publicFlag, .abstractFlag], origin: .jdkModule("test")
            ),
            JavaClassStub(
                binaryName: "lib.AbstractBase", qualifiedName: "lib.AbstractBase", simpleName: "AbstractBase", packageName: "lib",
                kind: .classKind, modifiers: [.publicFlag, .abstractFlag], interfaces: [ref("lib.Base")], origin: .jdkModule("test")
            ),
        ]
        let mine = try write("Mine.java", "package app; import lib.AbstractBase; class Mine extends AbstractBase { }")
        let unrelated = try write("Unrelated.java", "package app; class Unrelated { }")
        let index = JavaIndex()
        await index.setSources([
            .init(precedence: 1, reader: try writeShard((stubs(of: mine) + stubs(of: unrelated)))),
            .init(precedence: 3, reader: try writeShard(library)),
        ])
        let provider = JavaGoToDefinitionProvider(
            index: index, indexPaths: JavaIndexPaths(root: scratch.appendingPathComponent("cache", isDirectory: true))
        )
        let result = await provide(
            "package app; import lib.Base; class T { €Base b; }", url: scratch.appendingPathComponent("T.java"), provider: provider
        )
        let location: Location
        switch result {
        case .single(let only)?: location = only
        case .multiple(let all)?: location = try XCTUnwrap(all.first); XCTAssertEqual(all.count, 1)
        case nil: return XCTFail("expected Mine as the implementation")
        }
        XCTAssertEqual(location.url?.lastPathComponent, "Mine.java")
    }

    // MARK: - Methods

    func testAbstractMethodCallListsEveryOverride() async throws {
        let shape = try write("Shape.java", "interface Shape { double area(); }")
        let circle = try write("Circle.java", "class Circle implements Shape { public double area() { return 1; } }")
        let square = try write("Square.java", "class Square implements Shape { public double area() { return 2; } }")
        let hits = try await implementations(
            "class T { double m(Shape s) { return s.€area(); } }", indexing: [shape, circle, square]
        )
        XCTAssertEqual(hits.map(\.text), ["area", "area"])
        XCTAssertEqual(hits.compactMap { $0.location.url?.lastPathComponent }.sorted(), ["Circle.java", "Square.java"])
    }

    func testCaretOnAMethodDeclarationListsOverridesInSubclasses() async throws {
        let base = try write("Base.java", "abstract class Base { abstract void run(); }")
        let child = try write("Child.java", "class Child extends Base { void run() {} }")
        let hits = try await implementations(
            "abstract class Base { abstract void €run(); }", url: base.url, indexing: [base, child]
        )
        XCTAssertEqual(hits.map(\.text), ["run"])
        XCTAssertEqual(hits.first?.location.url?.lastPathComponent, "Child.java")
    }

    func testOverloadsWithDifferentParametersAreNotOverrides() async throws {
        let base = try write("Base.java", "abstract class Base { abstract void run(String s); }")
        let child = try write("Child.java", "class Child extends Base { void run(String s) {} void run(int n) {} }")
        let hits = try await implementations(
            "abstract class Base { abstract void €run(String s); }", url: base.url, indexing: [base, child]
        )
        XCTAssertEqual(hits.count, 1)
        let source = try XCTUnwrap(hits.first).source
        let location = try XCTUnwrap(hits.first).location
        let nsSource = source as NSString
        // The single hit is the `String` overload: the `int` one is declared after it.
        let intOverload = nsSource.range(of: "run(int n)").location
        XCTAssertLessThan(location.range.start.utf16Offset, intOverload)
    }

    func testInterfaceRedeclarationIsNotAnImplementation() async throws {
        let base = try write("Base.java", "interface Base { void run(); }")
        let sub = try write("Sub.java", "interface Sub extends Base { void run(); }")
        let impl = try write("Impl.java", "class Impl implements Sub { public void run() {} }")
        let hits = try await implementations(
            "interface Base { void €run(); }", url: base.url, indexing: [base, sub, impl]
        )
        XCTAssertEqual(hits.compactMap { $0.location.url?.lastPathComponent }, ["Impl.java"])
    }

    func testStaticAndConstructorMembersAreNotImplementations() async throws {
        let base = try write("Base.java", "class Base { void run() {} }")
        let child = try write("Child.java", "class Child extends Base { static void run() {} Child() {} }")
        let result = try await navigate("class Base { void €run() {} }", url: base.url, indexing: [base, child])
        XCTAssertNil(result)
    }

    // MARK: - Generics

    func testGenericInterfaceMethodFindsOverridesWithConcreteTypeArguments() async throws {
        let cmp = try write("Cmp.java", "interface Cmp<T> { int compareTo(T o); }")
        let foo = try write("Foo.java", "class Foo implements Cmp<Foo> { public int compareTo(Foo o) { return 0; } }")
        let bar = try write("Bar.java", "class Bar implements Cmp<String> { public int compareTo(String o) { return 1; } }")
        // A same-name method with a primitive parameter cannot bind the type variable.
        let baz = try write("Baz.java", "class Baz implements Cmp<Foo> { public int compareTo(Foo o) { return 2; } public int compareTo(int n) { return 3; } }")
        let hits = try await implementations(
            "interface Cmp<T> { int €compareTo(T o); }", url: cmp.url, indexing: [cmp, foo, bar, baz]
        )
        XCTAssertEqual(hits.map { $0.location.url?.lastPathComponent }, ["Bar.java", "Baz.java", "Foo.java"])
        XCTAssertEqual(hits.map(\.location.displayName), ["Bar.compareTo(String o)", "Baz.compareTo(Foo o)", "Foo.compareTo(Foo o)"])
    }

    func testGenericCallThroughAParameterizedReceiverFindsTheOverride() async throws {
        let cmp = try write("Cmp.java", "interface Cmp<T> { int compareTo(T o); }")
        let foo = try write("Foo.java", "class Foo implements Cmp<Foo> { public int compareTo(Foo o) { return 0; } }")
        let hits = try await implementations(
            "class T { int m(Cmp<Foo> c, Foo f) { return c.€compareTo(f); } }", indexing: [cmp, foo]
        )
        XCTAssertEqual(hits.map(\.text), ["compareTo"])
    }

    func testOverrideMatchingRules() {
        func target(_ types: [JavaTypeRef]) -> JavaMethodStub {
            JavaMethodStub(name: "m", parameters: types.map { JavaParameterStub(name: nil, type: $0) }, returnType: .void, modifiers: [])
        }
        let variable = JavaTypeRef.typeVariable(name: "T")
        XCTAssertTrue(JavaNavigationSession.overrides(candidate: ["Foo"], target: target([variable])))
        XCTAssertFalse(JavaNavigationSession.overrides(candidate: ["int"], target: target([variable])))
        XCTAssertFalse(JavaNavigationSession.overrides(candidate: ["Foo", "Foo"], target: target([variable])))
        XCTAssertTrue(JavaNavigationSession.overrides(candidate: ["Foo[]"], target: target([.array(element: variable)])))
        XCTAssertFalse(JavaNavigationSession.overrides(candidate: ["Foo"], target: target([.array(element: variable)])))
        XCTAssertTrue(JavaNavigationSession.overrides(candidate: ["int"], target: target([.primitive(.int)])))
        XCTAssertFalse(JavaNavigationSession.overrides(candidate: ["long"], target: target([.primitive(.int)])))
    }

    // MARK: - Anonymous classes and enum constants

    func testAnonymousClassesImplementTheirInterface() async throws {
        let task = try write("Task.java", "interface Task { void run(); }")
        let impl = try write("Impl.java", "class Impl implements Task { public void run() {} }")
        let use = try write("Use.java", "class Use { Task t = new Task() { public void run() {} }; }")
        let unrelated = try write("Other.java", "class Other { Object o = new Object() { }; }")
        let hits = try await implementations("class T { €Task t; }", indexing: [task, impl, use, unrelated])
        XCTAssertEqual(hits.map(\.location.displayName), ["Impl", "new Task() {…}"])
        XCTAssertEqual(hits.map { $0.location.url?.lastPathComponent }, ["Impl.java", "Use.java"])
        XCTAssertEqual(hits.last?.text, "Task")
    }

    func testAnonymousClassOverridesAreFoundForAMethodCall() async throws {
        let task = try write("Task.java", "interface Task { void run(int n, String s); }")
        let impl = try write("Impl.java", "class Impl implements Task { public void run(int n, String s) {} }")
        let use = try write("Use.java", """
        import java.util.List;
        class Use {
            Task t = new Task() {
                public void run(int n, String s) {}
                public void run(String other) {}
            };
        }
        """)
        let hits = try await implementations("class T { void m(Task t) { t.€run(1, \"x\"); } }", indexing: [task, impl, use])
        XCTAssertEqual(hits.map(\.location.displayName), ["Impl.run(int n, String s)", "new Task() {…}.run(int, String)"])
        XCTAssertEqual(hits.map(\.text), ["run", "run"])
    }

    func testAnonymousSubclassOfAnImplementorCountsAsAnImplementation() async throws {
        let task = try write("Task.java", "interface Task { void run(); }")
        let impl = try write("Impl.java", "class Impl implements Task { public void run() {} }")
        let use = try write("Use.java", "class Use { Task t = new Impl() { public void run() {} }; }")
        let hits = try await implementations("interface Task { void €run(); }", url: task.url, indexing: [task, impl, use])
        XCTAssertEqual(hits.map(\.location.displayName), ["Impl.run()", "new Impl() {…}.run()"])
    }

    func testEnumConstantBodiesOverrideInterfaceAndEnumMethods() async throws {
        let fn = try write("Fn.java", "interface Fn { int apply(int a); }")
        let op = try write("Op.java", """
        enum Op implements Fn {
            PLUS { public int apply(int a) { return a; } },
            MINUS { public int apply(int a) { return -a; } };
        }
        """)
        let hits = try await implementations("interface Fn { int €apply(int a); }", url: fn.url, indexing: [fn, op])
        XCTAssertEqual(hits.map(\.location.displayName), ["PLUS.apply(int)", "MINUS.apply(int)"])
        XCTAssertEqual(hits.map(\.text), ["apply", "apply"])

        let abstractEnum = try write("Shape.java", """
        enum Shape {
            SQUARE { int sides() { return 4; } },
            LINE { int sides() { return 2; } };
            abstract int sides();
        }
        """)
        let own = try await implementations(
            abstractEnum.source.replacingOccurrences(of: "abstract int sides", with: "abstract int €sides"),
            url: abstractEnum.url, indexing: [abstractEnum]
        )
        XCTAssertEqual(own.map(\.location.displayName), ["SQUARE.sides()", "LINE.sides()"])
    }

    func testFilesThatDoNotMentionTheTargetAreNotSearchedForAnonymousClasses() async throws {
        let task = try write("Task.java", "interface Task { void run(); }")
        let use = try write("Use.java", "class Use { Runnable r = new Runnable() { public void run() {} }; }")
        let result = try await navigate("class T { €Task t; }", indexing: [task, use])
        XCTAssertNil(result)
    }

    // MARK: - Lambdas, method references and library implementations

    func testLambdasAndMethodReferencesImplementTheInterfaceMethod() async throws {
        let fn = try write("Fn.java", "interface Fn { int €apply(int a); }")
        let use = try write("Use.java", """
        interface Other { int other(int a); }
        class Use {
            Fn lambda = x -> x + 1;
            Fn reference = Math::abs;
            Other unrelated = x -> x * 2;
        }
        """)
        let hits = try await implementations("interface Fn { int €apply(int a); }", url: fn.url, indexing: [fn, use])
        XCTAssertEqual(hits.map { $0.location.url?.lastPathComponent }, ["Use.java", "Use.java"])
        XCTAssertEqual(hits.count, 2)
        XCTAssertTrue(hits.first?.location.displayName.contains("lambda") == true, "\(hits.map(\.location.displayName))")
        XCTAssertTrue(hits.last?.location.displayName.contains("Math::abs") == true, "\(hits.map(\.location.displayName))")
    }

    func testLambdasImplementingATypeAreListedWithItsClasses() async throws {
        let fn = try write("Fn.java", "interface Fn { int apply(int a); }")
        let impl = try write("Impl.java", "class Impl implements Fn { public int apply(int a) { return a; } }")
        let use = try write("Use.java", "class Use { Fn lambda = x -> x; }")
        let hits = try await implementations("class T { €Fn f; }", indexing: [fn, impl, use])
        XCTAssertEqual(hits.compactMap { $0.location.url?.lastPathComponent }.sorted(), ["Impl.java", "Use.java"])
        XCTAssertTrue(hits.contains { $0.location.displayName.contains("lambda") }, "\(hits.map(\.location.displayName))")
    }

    func testLibraryImplementationsAppearWithAttachedSources() async throws {
        let jdk = scratch.appendingPathComponent("jdk", isDirectory: true)
        let moduleDir = jdk.appendingPathComponent("java.base/java/util", isDirectory: true)
        try FileManager.default.createDirectory(at: moduleDir, withIntermediateDirectories: true)
        let interfaceSource = "package java.util;\npublic interface Greeter {\n    String greet();\n}\n"
        let classSource = "package java.util;\npublic class GreeterImpl implements Greeter {\n    public String greet() { return \"hi\"; }\n}\n"
        try interfaceSource.write(to: moduleDir.appendingPathComponent("Greeter.java"), atomically: true, encoding: .utf8)
        try classSource.write(to: moduleDir.appendingPathComponent("GreeterImpl.java"), atomically: true, encoding: .utf8)
        let srcZip = jdk.appendingPathComponent("lib/src.zip")
        try FileManager.default.createDirectory(at: srcZip.deletingLastPathComponent(), withIntermediateDirectories: true)
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.currentDirectoryURL = jdk
        zip.arguments = ["-qr", srcZip.path, "java.base"]
        try zip.run()
        zip.waitUntilExit()
        XCTAssertEqual(zip.terminationStatus, 0)

        func ref(_ name: String) -> JavaTypeRef { .classType(qualifiedName: name, arguments: [], outer: nil) }
        let greeter = JavaClassStub(
            binaryName: "java.util.Greeter", qualifiedName: "java.util.Greeter", simpleName: "Greeter",
            packageName: "java.util", kind: .interfaceKind, modifiers: [.publicFlag, .abstractFlag],
            methods: [JavaMethodStub(name: "greet", parameters: [], returnType: .classType(qualifiedName: "java.lang.String", arguments: [], outer: nil), modifiers: [.publicFlag, .abstractFlag])],
            origin: .jdkModule("java.base")
        )
        let impl = JavaClassStub(
            binaryName: "java.util.GreeterImpl", qualifiedName: "java.util.GreeterImpl", simpleName: "GreeterImpl",
            packageName: "java.util", kind: .classKind, modifiers: [.publicFlag], interfaces: [ref("java.util.Greeter")],
            methods: [JavaMethodStub(name: "greet", parameters: [], returnType: .classType(qualifiedName: "java.lang.String", arguments: [], outer: nil), modifiers: [.publicFlag])],
            origin: .jdkModule("java.base")
        )
        let paths = JavaIndexPaths(root: scratch.appendingPathComponent("cache", isDirectory: true))
        let libraryShard = scratch.appendingPathComponent("jdk.idx")
        try FileManager.default.createDirectory(at: libraryShard.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JavaIndexShardWriter().write([greeter, impl], stamp: JavaStamp(size: 0, modificationDate: 0), to: libraryShard)
        let index = JavaIndex()
        await index.setSources([.init(precedence: 3, reader: try JavaIndexShardReader(url: libraryShard))])
        let provider = JavaGoToDefinitionProvider(index: index, indexPaths: paths)
        await provider.setJDKHome(jdk)
        let result = await provide("import java.util.Greeter; class T { €Greeter g; }", url: scratch.appendingPathComponent("T.java"), provider: provider)
        let locations: [Location]
        switch result {
        case .single(let location)?: locations = [location]
        case .multiple(let all)?: locations = all
        case nil: return XCTFail("expected the library implementation")
        }
        XCTAssertEqual(locations.map { $0.displayName }, ["GreeterImpl"])
        let url = try XCTUnwrap(locations.first?.url)
        XCTAssertTrue(JavaAttachedSources.isExtractedSource(url))
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(text.contains("class GreeterImpl"), text)
    }

    // MARK: - Ordering

    func testResultsAreInFileOrderNoMatterHowTheIndexHoldsThem() async throws {
        let shape = try write("Shape.java", "interface Shape { }")
        let zed = try write("Zed.java", "class Zed implements Shape { }")
        let alpha = try write("Alpha.java", "class Alpha implements Shape { }")
        let mid = try write("Mid.java", "class Mid implements Shape { }")
        for order in [[zed, alpha, mid], [mid, zed, alpha], [alpha, mid, zed]] {
            let hits = try await implementations("class T { €Shape s; }", indexing: [shape] + order)
            XCTAssertEqual(hits.map { $0.location.url?.lastPathComponent }, ["Alpha.java", "Mid.java", "Zed.java"])
        }
    }

    // MARK: - Scope

    func testMainSourceSetDoesNotSeeATestOnlyImplementor() async throws {
        let mainDir = scratch.appendingPathComponent("src/main/java", isDirectory: true)
        let testDir = scratch.appendingPathComponent("src/test/java", isDirectory: true)
        let service = try write("Service.java", "interface Service { }", in: mainDir)
        let fake = try write("FakeService.java", "class FakeService implements Service { }", in: testDir)
        let paths = JavaIndexPaths(root: scratch.appendingPathComponent("cache", isDirectory: true))
        let mainShard = paths.projectSourcesShard(for: mainDir.standardizedFileURL)
        let testShard = paths.projectSourcesShard(for: testDir.standardizedFileURL)
        let index = JavaIndex()
        await index.setSources([
            .init(precedence: 1, reader: try writeShard(stubs(of: service), to: mainShard), shardPath: mainShard.path),
            .init(precedence: 1, reader: try writeShard(stubs(of: fake), to: testShard), shardPath: testShard.path)
        ])
        let model = JavaGradleProjectModel(
            formatVersion: 2, gradleVersion: "9.0",
            subprojects: [.init(
                path: ":", directory: scratch,
                sourceSets: [
                    .init(name: "main", sourceDirs: [mainDir]),
                    .init(name: "test", sourceDirs: [testDir], projectDependencies: [.init(projectPath: ":", sourceSetName: "main")])
                ]
            )]
        )
        let provider = JavaGoToDefinitionProvider(index: index, indexPaths: paths)
        await provider.setSourceSetClasspath(model, indexPaths: paths)

        let fromMain = await provide(
            "class App { €Service s; }", url: mainDir.appendingPathComponent("App.java"), provider: provider
        )
        XCTAssertNil(fromMain)
        let fromTest = await provide(
            "class AppTest { €Service s; }", url: testDir.appendingPathComponent("AppTest.java"), provider: provider
        )
        guard case .single(let location)? = fromTest else { return XCTFail("Expected FakeService, got \(String(describing: fromTest))") }
        XCTAssertEqual(location.url?.lastPathComponent, "FakeService.java")
    }

    // MARK: - Go to Definition on an abstract declaration (⌘-click)

    func testDefinitionOnAnInterfaceDeclarationListsImplementors() async throws {
        let shape = try write("Shape.java", "interface Shape { double area(); }")
        let circle = try write("Circle.java", "class Circle implements Shape { public double area() { return 1; } }")
        let square = try write("Square.java", "class Square implements Shape { public double area() { return 2; } }")
        let hits = try await implementations(
            "interface €Shape { double area(); }", url: shape.url, indexing: [shape, circle, square], kind: .definition
        )
        XCTAssertEqual(hits.map(\.text).sorted(), ["Circle", "Square"])
    }

    func testDefinitionOnAnAbstractClassDeclarationListsSubclasses() async throws {
        let base = try write("Base.java", "abstract class Base { }")
        let leaf = try write("Leaf.java", "class Leaf extends Base { }")
        let hits = try await implementations("abstract class €Base { }", url: base.url, indexing: [base, leaf], kind: .definition)
        XCTAssertEqual(hits.map(\.text), ["Leaf"])
    }

    func testDefinitionOnAnInterfaceMethodDeclarationListsOverrides() async throws {
        let shape = try write("Shape.java", "interface Shape { double area(); }")
        let circle = try write("Circle.java", "class Circle implements Shape { public double area() { return 1; } }")
        let square = try write("Square.java", "class Square implements Shape { public double area() { return 2; } }")
        let hits = try await implementations(
            "interface Shape { double €area(); }", url: shape.url, indexing: [shape, circle, square], kind: .definition
        )
        XCTAssertEqual(hits.compactMap { $0.location.url?.lastPathComponent }.sorted(), ["Circle.java", "Square.java"])
    }

    func testDefinitionOnADefaultMethodDeclarationListsOverrides() async throws {
        let task = try write("Task.java", "interface Task { default void run() {} }")
        let impl = try write("Impl.java", "class Impl implements Task { public void run() {} }")
        let hits = try await implementations(
            "interface Task { default void €run() {} }", url: task.url, indexing: [task, impl], kind: .definition
        )
        XCTAssertEqual(hits.compactMap { $0.location.url?.lastPathComponent }, ["Impl.java"])
    }

    func testDefinitionOnAnAbstractMethodDeclarationListsOverrides() async throws {
        let base = try write("Base.java", "abstract class Base { abstract void run(); }")
        let child = try write("Child.java", "class Child extends Base { void run() {} }")
        let hits = try await implementations(
            "abstract class Base { abstract void €run(); }", url: base.url, indexing: [base, child], kind: .definition
        )
        XCTAssertEqual(hits.compactMap { $0.location.url?.lastPathComponent }, ["Child.java"])
    }

    func testDefinitionOnConcreteOrStaticDeclarationsSelectsTheDeclaration() async throws {
        let base = try write("Base.java", "class Base { void run() {} }")
        let child = try write("Child.java", "class Child extends Base { void run() {} }")
        let util = try write("Util.java", "interface Util { static void help() {} int LIMIT = 1; }")
        let files = [base, child, util]
        let concreteClass = try await implementations("class €Base { void run() {} }", url: base.url, indexing: files, kind: .definition)
        XCTAssertEqual(concreteClass.map(\.text), ["Base"])
        let concreteMethod = try await implementations("class Base { void €run() {} }", url: base.url, indexing: files, kind: .definition)
        XCTAssertEqual(concreteMethod.map(\.text), ["run"])
        let staticMethod = try await implementations("interface Util { static void €help() {} }", url: util.url, indexing: files, kind: .definition)
        XCTAssertEqual(staticMethod.map(\.text), ["help"])
        let field = try await implementations("interface Util { static void help() {} int €LIMIT = 1; }", url: util.url, indexing: files, kind: .definition)
        XCTAssertEqual(field.map(\.text), ["LIMIT"])
    }

    func testDefinitionOnAnInterfaceReferenceStillOpensTheInterface() async throws {
        let shape = try write("Shape.java", "interface Shape { double area(); }")
        let circle = try write("Circle.java", "class Circle implements Shape { public double area() { return 1; } }")
        let hits = try await implementations("class T { €Shape s; }", indexing: [shape, circle], kind: .definition)
        XCTAssertEqual(hits.compactMap { $0.location.url?.lastPathComponent }, ["Shape.java"])
    }

    // MARK: - Fixtures

    private struct Fixture {
        let url: URL
        let source: String
    }

    private struct Hit {
        let location: Location
        let source: String
        var text: String {
            let ns = source as NSString
            let start = max(0, min(location.range.start.utf16Offset, ns.length))
            let end = max(start, min(location.range.end.utf16Offset, ns.length))
            return ns.substring(with: NSRange(location: start, length: end - start))
        }
    }


    private func write(_ name: String, _ source: String, in directory: URL? = nil) throws -> Fixture {
        let folder = directory ?? scratch!
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(name)
        try source.write(to: url, atomically: true, encoding: .utf8)
        return Fixture(url: url, source: source)
    }

    private func stubs(of fixture: Fixture) -> [JavaClassStub] {
        JavaSourceStubBuilder.build(source: fixture.source, url: fixture.url).classes
    }

    private func writeShard(_ stubs: [JavaClassStub], to url: URL? = nil) throws -> JavaIndexShardReader {
        let url = url ?? scratch.appendingPathComponent("\(UUID().uuidString).idx")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JavaIndexShardWriter().write(stubs, stamp: JavaStamp(size: 0, modificationDate: 0), to: url)
        return try JavaIndexShardReader(url: url)
    }

    private func navigate(
        _ marked: String, url: URL? = nil, indexing files: [Fixture], kind: NavigationKind = .implementation
    ) async throws -> NavigationResult? {
        let index = JavaIndex()
        await index.setSources([.init(precedence: 1, reader: try writeShard(files.flatMap(stubs(of:))))])
        let provider = JavaGoToDefinitionProvider(
            index: index, indexPaths: JavaIndexPaths(root: scratch.appendingPathComponent("cache", isDirectory: true))
        )
        return await provide(marked, url: url ?? scratch.appendingPathComponent("T.java"), provider: provider, kind: kind)
    }

    private func implementations(
        _ marked: String, url: URL? = nil, indexing files: [Fixture], kind: NavigationKind = .implementation
    ) async throws -> [Hit] {
        let result = try await navigate(marked, url: url, indexing: files, kind: kind)
        let locations: [Location]
        switch result {
        case .single(let location)?: locations = [location]
        case .multiple(let all)?: locations = all
        case nil: return []
        }
        return try locations.map { location in
            let url = try XCTUnwrap(location.url)
            return Hit(location: location, source: try String(contentsOf: url, encoding: .utf8))
        }
    }

    private func provide(
        _ marked: String, url: URL, provider: JavaGoToDefinitionProvider, kind: NavigationKind = .implementation
    ) async -> NavigationResult? {
        let marker = marked.range(of: "€")!
        let source = marked.replacingOccurrences(of: "€", with: "")
        let utf16 = marked.utf16.distance(from: marked.utf16.startIndex, to: marker.lowerBound.samePosition(in: marked.utf16)!)
        let position = JavaNavigationText.position(utf16Offset: utf16, in: source)
        let document = Document(
            url: url, displayName: url.lastPathComponent,
            contentSnapshot: TextSnapshot(version: 0, text: source),
            selection: Selection(range: TextRange(start: position, end: position)),
            cursor: Cursor(position: position),
            viewport: Viewport(x: 0, y: 0, width: 100, height: 100),
            languageIdentifier: "java"
        )
        return await provider.provide(context: NavigationContext(
            document: document, cursor: Cursor(position: position), selection: document.selection, kind: kind
        ))
    }
}
