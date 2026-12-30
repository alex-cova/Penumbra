import EditorIntelligence
import XCTest
@testable import JavaIntelligence

final class JavaExtractInterfaceTests: XCTestCase {
    private var fixture: JavaReferenceFixture!
    private var markerOffsets: [String: Int] = [:]

    override func setUpWithError() throws {
        fixture = try JavaReferenceFixture()
    }

    // MARK: - The interface and the class

    private let calc = """
    package p;

    import java.util.List;

    /** A calculator. */
    public class €Calc {
        private int total;

        public Calc() {}

        /** Adds two numbers. */
        public int add(int a, int b) { return a + b; }

        @Deprecated
        public int sub(int a, int b) { return a - b; }

        public static Calc of() { return new Calc(); }

        public List<String> history() throws java.io.IOException { return null; }

        int packagePrivate() { return 1; }

        private int hidden() { return 2; }

        @Override public String toString() { return "Calc"; }
    }
    """

    func testExtractsTheChosenPublicMethodsAndImplementsThem() async throws {
        try add("p/Calc.java", calc)
        let plan = try await planExtract(file: "p/Calc.java", name: "ICalc", members: ["add(int,int)", "sub(int,int)", "history()"])
        XCTAssertNil(plan.blockingError)
        let created = try XCTUnwrap(plan.fileCreations.first)
        XCTAssertEqual(created.url.standardizedFileURL.path, fixture.url("p/ICalc.java").standardizedFileURL.path)
        let text = created.contents
        XCTAssertTrue(text.hasPrefix("package p;\n\nimport java.util.List;\n\npublic interface ICalc {"), text)
        XCTAssertTrue(text.contains("    int add(int a, int b);"), text)
        XCTAssertTrue(text.contains("    @Deprecated\n    int sub(int a, int b);"), text)
        XCTAssertTrue(text.contains("    List<String> history() throws java.io.IOException;"), text)
        XCTAssertFalse(text.contains("of()") || text.contains("hidden") || text.contains("packagePrivate") || text.contains("toString"), text)
        XCTAssertFalse(text.contains("{ return"), "no bodies")
        XCTAssertEqual(parses(text), true, text)

        let result = try apply(plan)
        let cls = try XCTUnwrap(result["p/Calc.java"])
        XCTAssertTrue(cls.contains("public class Calc implements ICalc {"), cls)
        XCTAssertTrue(cls.contains("@Override\n    public int add(int a, int b)"), cls)
        XCTAssertTrue(cls.contains("@Override\n    @Deprecated\n    public int sub"), cls)
        XCTAssertTrue(cls.contains("public static Calc of()"), "what stayed is untouched")
        XCTAssertEqual(parses(cls), true, cls)
    }

    func testJavadocIsCopiedUnlessLeftBehind() async throws {
        try add("p/Calc.java", calc)
        var plan = try await planExtract(file: "p/Calc.java", name: "ICalc", members: ["add(int,int)"], javadoc: true)
        XCTAssertTrue(plan.fileCreations[0].contents.contains("    /** Adds two numbers. */\n    int add(int a, int b);"), plan.fileCreations[0].contents)
        plan = try await planExtract(file: "p/Calc.java", name: "ICalc", members: ["add(int,int)"], javadoc: false)
        XCTAssertFalse(plan.fileCreations[0].contents.contains("Adds two numbers"))
    }

    func testAMethodThatAlreadyOverridesKeepsItsAnnotationAndGetsNoSecond() async throws {
        try add("p/Calc.java", calc)
        let plan = try await planExtract(file: "p/Calc.java", name: "ICalc", members: ["toString()"])
        XCTAssertNil(plan.blockingError)
        XCTAssertFalse(plan.fileCreations[0].contents.contains("@Override"), "the interface's copy drops it")
        let cls = try XCTUnwrap(apply(plan)["p/Calc.java"])
        XCTAssertEqual(cls.components(separatedBy: "@Override").count - 1, 1, cls)
    }

    func testTheClassKeepsItsExistingSupertypes() async throws {
        try add("p/Base.java", "package p; public class Base {}")
        try add("p/A.java", "package p;\npublic class €A extends Base implements Runnable, java.io.Serializable {\n    public void run() {}\n}")
        var plan = try await planExtract(file: "p/A.java", name: "IA", members: ["run()"])
        var cls = try XCTUnwrap(apply(plan)["p/A.java"])
        XCTAssertTrue(cls.contains("implements Runnable, java.io.Serializable, IA {"), cls)

        try add("p/B.java", "package p;\npublic class €B extends Base {\n    public void go() {}\n}")
        plan = try await planExtract(file: "p/B.java", name: "IB", members: ["go()"])
        cls = try XCTUnwrap(apply(plan)["p/B.java"])
        XCTAssertTrue(cls.contains("public class B extends Base implements IB {"), cls)
    }

    func testTypeParametersGoToTheInterfaceAndTheImplementsClause() async throws {
        try add("p/Box.java", """
        package p;
        public class €Box<T extends Number, U> {
            public T first() { return null; }
            public <R> R map(java.util.function.Function<T, R> f) { return null; }
        }
        """)
        let plan = try await planExtract(file: "p/Box.java", name: "IBox", members: ["first()", "map(Function)"])
        XCTAssertNil(plan.blockingError)
        let text = plan.fileCreations[0].contents
        XCTAssertTrue(text.contains("public interface IBox<T extends Number, U> {"), text)
        XCTAssertTrue(text.contains("    T first();"), text)
        XCTAssertTrue(text.contains("    <R> R map(java.util.function.Function<T, R> f);"), text)
        let cls = try XCTUnwrap(apply(plan)["p/Box.java"])
        XCTAssertTrue(cls.contains("public class Box<T extends Number, U> implements IBox<T, U> {"), cls)
    }

    func testEnumsAndRecordsCanImplementOne() async throws {
        try add("p/Mode.java", "package p;\npublic enum €Mode {\n    ON, OFF;\n    public boolean active() { return this == ON; }\n}")
        var plan = try await planExtract(file: "p/Mode.java", name: "IMode", members: ["active()"])
        XCTAssertNil(plan.blockingError)
        var cls = try XCTUnwrap(apply(plan)["p/Mode.java"])
        XCTAssertTrue(cls.contains("public enum Mode implements IMode {"), cls)
        XCTAssertTrue(cls.contains("@Override\n    public boolean active()"), cls)

        try add("p/Pt.java", "package p;\npublic record €Pt(int x, int y) {\n    public int sum() { return x + y; }\n}")
        plan = try await planExtract(file: "p/Pt.java", name: "IPt", members: ["sum()"])
        XCTAssertNil(plan.blockingError)
        cls = try XCTUnwrap(apply(plan)["p/Pt.java"])
        XCTAssertTrue(cls.contains("public record Pt(int x, int y) implements IPt {"), cls)
    }

    func testAnotherPackageGetsItsFileImportsAndTheClassImportsIt() async throws {
        try add("p/Money.java", "package p;\npublic class Money {}")
        try add("p/Wallet.java", """
        package p;

        import java.util.List;
        import java.util.Map;

        public class €Wallet {
            public Money balance() { return null; }
            public List<String> names() { return null; }
        }
        """)
        let plan = try await planExtract(file: "p/Wallet.java", name: "IWallet", package: "p.api", members: ["balance()", "names()"])
        XCTAssertNil(plan.blockingError)
        let created = plan.fileCreations[0]
        XCTAssertEqual(created.url.standardizedFileURL.path, fixture.url("p/api/IWallet.java").standardizedFileURL.path)
        XCTAssertTrue(created.contents.hasPrefix("package p.api;\n\nimport java.util.List;\nimport p.Money;\n\npublic interface IWallet {"), created.contents)
        XCTAssertFalse(created.contents.contains("java.util.Map"), "an import the signatures do not use stays behind")
        let cls = try XCTUnwrap(apply(plan)["p/Wallet.java"])
        XCTAssertTrue(cls.contains("import p.api.IWallet;"), cls)
        XCTAssertTrue(cls.contains("implements IWallet"), cls)
    }

    func testAPackagePrivateClassGetsAPackagePrivateInterface() async throws {
        try add("p/Hidden.java", "package p;\nclass €Hidden {\n    public void go() {}\n}")
        let plan = try await planExtract(file: "p/Hidden.java", name: "IHidden", members: ["go()"])
        XCTAssertTrue(plan.fileCreations[0].contents.contains("\ninterface IHidden {"), plan.fileCreations[0].contents)
        XCTAssertFalse(plan.fileCreations[0].contents.contains("public interface"))
    }

    // MARK: - Refusals and options

    func testRefusals() async throws {
        try add("p/Calc.java", calc)
        try add("p/Taken.java", "package p; public interface Taken {}")
        var plan = try await planExtract(file: "p/Calc.java", name: "Taken", members: ["add(int,int)"])
        XCTAssertNotNil(plan.blockingError, "a type of that name exists")
        plan = try await planExtract(file: "p/Calc.java", name: "1bad", members: ["add(int,int)"])
        XCTAssertNotNil(plan.blockingError, "not an identifier")
        plan = try await planExtract(file: "p/Calc.java", name: "ICalc", members: [])
        XCTAssertNotNil(plan.blockingError, "nothing chosen")
        plan = try await planExtract(file: "p/Calc.java", name: "ICalc", members: ["hidden()"])
        XCTAssertNotNil(plan.blockingError, "a private method cannot be in an interface")
        plan = try await planExtract(file: "p/Calc.java", name: "ICalc", members: ["of()"])
        XCTAssertNotNil(plan.blockingError, "nor a static one")
        plan = try await planExtract(file: "p/Calc.java", name: "Calc", members: ["add(int,int)"])
        XCTAssertNotNil(plan.blockingError, "the class's own name")
        try "package p; public interface ICalc {}".write(to: fixture.url("p/ICalc.java"), atomically: true, encoding: .utf8)
        plan = try await planExtract(file: "p/Calc.java", name: "ICalc", members: ["add(int,int)"])
        XCTAssertNotNil(plan.blockingError, "the file exists already")
    }

    func testTheDescriptorListsEligibleMethodsAndLeavesObjectOnesUnticked() async throws {
        try add("p/Calc.java", calc)
        let (provider, context) = try await providerAndContext(caretIn: "p/Calc.java")
        let available = await provider.availableRefactorings(context)
        let descriptor = try XCTUnwrap(available.first { $0.id == .extractInterface })
        XCTAssertEqual(descriptor.parameterKeys, ["interfaceName", "targetPackage", "members", "useInterface", "copyJavadoc"])
        XCTAssertEqual(descriptor.suggestedParameters["interfaceName"], "ICalc")
        XCTAssertEqual(descriptor.suggestedParameters["targetPackage"], "p")
        let members = try XCTUnwrap(JavaExtractInterfaceMember.members(fromJSON: descriptor.suggestedParameters["members"]))
        XCTAssertEqual(members.map(\.id), ["add(int,int)", "sub(int,int)", "history()", "toString()"])
        XCTAssertEqual(members.first { $0.id == "add(int,int)" }?.signature, "int add(int a, int b)")
        XCTAssertEqual(members.filter(\.isSelected).map(\.id), ["add(int,int)", "sub(int,int)", "history()"], "toString is Object's: unticked")
    }

    func testNotOfferedForInterfacesNestedTypesOrClassesWithNothingToOffer() async throws {
        try add("p/I.java", "package p; public interface €I { void go(); }")
        var (provider, context) = try await providerAndContext(caretIn: "p/I.java")
        var available = await provider.availableRefactorings(context)
        XCTAssertNil(available.first { $0.id == .extractInterface }, "an interface")

        try add("p/Outer.java", "package p; public class Outer { public static class €Inner { public void go() {} } }")
        (provider, context) = try await providerAndContext(caretIn: "p/Outer.java")
        available = await provider.availableRefactorings(context)
        XCTAssertNil(available.first { $0.id == .extractInterface }, "a nested class")

        try add("p/Empty.java", "package p; public class €Empty { void a() {} private void b() {} public static void c() {} }")
        (provider, context) = try await providerAndContext(caretIn: "p/Empty.java")
        available = await provider.availableRefactorings(context)
        XCTAssertNil(available.first { $0.id == .extractInterface }, "no public instance method")
    }

    // MARK: - Use the interface where possible

    private let service = """
    package p;

    public class €Service {
        public void start() {}
        public void stop() {}
        public int count() { return 0; }
        public void reset() {}
    }
    """

    private func plan(_ extra: [(String, String)], extract: [String] = ["start()", "stop()", "count()"], package: String? = nil) async throws -> (WorkspaceEditPlan, [String: String]) {
        try add("p/Service.java", service)
        for (name, text) in extra { try add(name, text) }
        let plan = try await planExtract(file: "p/Service.java", name: "IService", package: package, members: extract, use: true)
        XCTAssertNil(plan.blockingError)
        return (plan, try apply(plan))
    }

    func testLocalsParametersAndPrivateFieldsThatOnlyUseTheInterfaceAreRetyped() async throws {
        let (_, result) = try await plan([("p/User.java", """
        package p;

        class User {
            private Service svc = new Service();

            void run(Service param, java.util.List<Service> items) {
                Service local = new Service();
                local.start();
                param.stop();
                svc.count();
                if (local != null && local.equals("x") && param == svc) { local.toString(); }
                for (Service each : items) { each.start(); }
            }
        }
        """)])
        let user = try XCTUnwrap(result["p/User.java"])
        XCTAssertTrue(user.contains("private IService svc = new Service();"), user)
        XCTAssertTrue(user.contains("void run(IService param, java.util.List<Service> items)"), "a type argument is not a declaration's type: \(user)")
        XCTAssertTrue(user.contains("IService local = new Service();"), user)
        XCTAssertTrue(user.contains("for (IService each :"), user)
        XCTAssertEqual(parses(user), true, user)
    }

    func testAnythingTheInterfaceCannotDoKeepsTheDeclaration() async throws {
        let (plan, result) = try await plan([("p/User.java", """
        package p;

        class User {
            Service make() { return new Service(); }

            void run(Service viaMethodNotInInterface, Service passedOn, Service returned, Service cast, Service copy) {
                viaMethodNotInInterface.reset();
                helper(passedOn);
                Service other = copy;
                use((Object) cast);
            }

            Service ret(Service returned) { return returned; }
            void helper(Service s) {}
            void use(Object o) {}
        }
        """)])
        let user = try XCTUnwrap(result["p/User.java"])
        XCTAssertTrue(user.contains("run(Service viaMethodNotInInterface, Service passedOn"), "reset() is not in the interface, helper(...) takes the class: \(user)")
        XCTAssertTrue(user.contains("Service make()"), "return types stay")
        XCTAssertTrue(user.contains("Service ret(Service returned)"), "returned as a Service")
        XCTAssertTrue(user.contains("Service other = copy;"), user)
        XCTAssertTrue(plan.warnings.contains { $0.contains("stay as they are") }, "\(plan.warnings)")
    }

    func testAParameterOfAnOverriddenMethodAndOfAnExtractedMethodStays() async throws {
        let (_, result) = try await plan([
            ("p/Base.java", "package p;\nclass Base {\n    void take(Service s) { s.start(); }\n}"),
            ("p/Sub.java", "package p;\nclass Sub extends Base {\n    @Override void take(Service s) { s.stop(); }\n}"),
            ("p/Free.java", "package p;\nclass Free {\n    void take(Service s) { s.start(); }\n}")
        ])
        XCTAssertNil(result["p/Base.java"], "its parameter belongs to an override family")
        XCTAssertNil(result["p/Sub.java"])
        XCTAssertTrue(try XCTUnwrap(result["p/Free.java"]).contains("void take(IService s)"))
    }

    func testAMethodInTheClassItselfKeepsItsOwnSignature() async throws {
        try add("p/Cmp.java", """
        package p;

        public class €Cmp {
            private int v;
            public boolean same(Cmp other) { return other.v == v; }
            public int get() { return v; }
        }
        """)
        let plan = try await planExtract(file: "p/Cmp.java", name: "ICmp", members: ["same(Cmp)", "get()"], use: true)
        let cls = try XCTUnwrap(apply(plan)["p/Cmp.java"])
        XCTAssertTrue(cls.contains("public boolean same(Cmp other)"), "it must keep matching the interface's: \(cls)")
        XCTAssertTrue(plan.fileCreations[0].contents.contains("boolean same(Cmp other);"), plan.fileCreations[0].contents)
    }

    func testOtherPackagesGetTheImport() async throws {
        let (_, result) = try await plan([("q/User.java", """
        package q;

        import p.Service;

        class User {
            void run(Service s) { s.start(); }
        }
        """)], package: "p.api")
        let user = try XCTUnwrap(result["q/User.java"])
        XCTAssertTrue(user.contains("import p.api.IService;"), user)
        XCTAssertTrue(user.contains("void run(IService s)"), user)
    }

    /// Retyping a variable to the interface must not switch the overload a call runs.
    func testAVariableWhoseOtherOverloadIsCalledKeepsItsType() async throws {
        // Telling the overloads apart needs `Object` and `String`.
        fixture.indexesJDK = true
        try add("p/Printer.java", """
        package p;

        public class €Printer {
            public void print(Object value) {
                System.out.println("object");
            }

            public void print(String value) {
                System.out.println("string");
            }
        }
        """)
        try add("p/Main.java", """
        package p;

        public class Main {
            public static void main(String[] args) {
                Printer printer = new Printer();
                printer.print("x");
                Printer other = new Printer();
                other.print(new Object());
            }
        }
        """)
        let plan = try await planExtract(file: "p/Printer.java", name: "Printing", members: ["print(Object)"], use: true)
        let files = try assertBehaviorPreserved(plan, fixture: fixture)
        let main = try XCTUnwrap(files["p/Main.java"])
        XCTAssertTrue(main.contains("Printer printer = new Printer();"), main)
        XCTAssertTrue(main.contains("Printing other = new Printer();"), main)
    }

    func testUseInterfaceOffLeavesEveryUseAlone() async throws {
        try add("p/Service.java", service)
        try add("p/User.java", "package p;\nclass User {\n    void run(Service s) { s.start(); }\n}")
        let plan = try await planExtract(file: "p/Service.java", name: "IService", members: ["start()"], use: false)
        XCTAssertNil(try apply(plan)["p/User.java"])
    }

    // MARK: - Helpers

    private func add(_ name: String, _ marked: String) throws {
        if let marker = marked.range(of: "€") {
            markerOffsets[name] = marked.utf16.distance(from: marked.utf16.startIndex, to: marker.lowerBound.samePosition(in: marked.utf16)!)
        }
        try fixture.add(name, marked)
    }

    private func parses(_ text: String) -> Bool? {
        JavaSyntaxParser().parse(text).map { !$0.rootNode.hasError }
    }

    private func providerAndContext(caretIn file: String) async throws -> (JavaRefactoringProvider, RefactoringContext) {
        let environment = try await fixture.build()
        let provider = JavaRefactoringProvider(
            index: environment.index, indexPaths: JavaIndexPaths(root: fixture.root.appendingPathComponent("cache")),
            candidates: JavaTextScanCandidateSource()
        )
        await provider.setRoots([fixture.root])
        let source = try XCTUnwrap(fixture.sources[file])
        let position = JavaNavigationText.position(utf16Offset: try XCTUnwrap(markerOffsets[file]), in: source)
        let document = Document(
            url: fixture.url(file), displayName: file,
            contentSnapshot: TextSnapshot(version: 0, text: source),
            selection: Selection(range: EditorIntelligence.TextRange(start: position, end: position)),
            cursor: Cursor(position: position),
            viewport: Viewport(x: 0, y: 0, width: 100, height: 100),
            languageIdentifier: "java"
        )
        return (provider, RefactoringContext(document: document, cursor: document.cursor, selection: document.selection))
    }

    private func planExtract(
        file: String, name: String, package: String? = nil, members: [String], use: Bool = false, javadoc: Bool = true
    ) async throws -> WorkspaceEditPlan {
        let (provider, context) = try await providerAndContext(caretIn: file)
        let all = (JavaExtractInterfaceMember.members(
            fromJSON: await provider.availableRefactorings(context).first { $0.id == .extractInterface }?.suggestedParameters["members"]
        ) ?? []).map { $0.id }
        let chosen = Set(members)
        // Members the request names but the class does not offer are passed on, so the refusals can be tested.
        let list = Set(all + members).sorted().map { JavaExtractInterfaceMember(id: $0, signature: $0, isSelected: chosen.contains($0)) }
        return try await provider.plan(.extractInterface, context: context, parameters: [
            "interfaceName": name,
            "targetPackage": package ?? (fixture.sources[file].flatMap(declaredPackage) ?? ""),
            "members": JavaExtractInterfaceMember.json(list),
            "useInterface": use ? "true" : "false",
            "copyJavadoc": javadoc ? "true" : "false"
        ])
    }

    private func declaredPackage(_ source: String) -> String? {
        source.range(of: #"(?m)^package\s+([\w.]+);"#, options: .regularExpression).map {
            String(source[$0]).replacingOccurrences(of: "package", with: "").replacingOccurrences(of: ";", with: "").trimmingCharacters(in: .whitespaces)
        }
    }

    /// The text of every file the plan edits, with the plan applied.
    private func apply(_ plan: WorkspaceEditPlan) throws -> [String: String] {
        let edit = plan.workspaceEdit()
        var result: [String: String] = [:]
        let prefix = fixture.root.standardizedFileURL.path + "/"
        for url in edit.changes.keys {
            var text = try String(contentsOf: url, encoding: .utf8) as NSString
            for change in edit.orderedEdits(for: url) {
                let length = change.range.end.utf16Offset - change.range.start.utf16Offset
                text = text.replacingCharacters(in: NSRange(location: change.range.start.utf16Offset, length: length), with: change.replacement) as NSString
            }
            result[url.standardizedFileURL.path.replacingOccurrences(of: prefix, with: "")] = text as String
        }
        return result
    }
}
