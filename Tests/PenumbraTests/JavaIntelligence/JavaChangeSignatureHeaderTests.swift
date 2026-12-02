import EditorIntelligence
import XCTest
@testable import JavaIntelligence

/// Change Method Signature's header changes: return type, access level and `throws`, applied to the whole override
/// family, with the call sites they can break counted in warnings.
final class JavaChangeSignatureHeaderTests: XCTestCase {
    private var fixture: JavaReferenceFixture!
    private var markerOffsets: [String: Int] = [:]

    override func setUpWithError() throws {
        fixture = try JavaReferenceFixture()
    }

    // MARK: Return type

    func testTheReturnTypeChangesOnEveryMemberOfTheFamily() async throws {
        try add("p/Shape.java", "package p;\npublic interface Shape { int area(); }\n")
        try add("p/Square.java", "package p;\npublic class Square implements Shape {\n    public int €area() { return 4; }\n}\n")
        let plan = try await plan(request: header(name: "area") { $0.returnType = "long" })
        XCTAssertNil(plan.blockingError)
        let result = try apply(plan)
        XCTAssertTrue(try XCTUnwrap(result["p/Shape.java"]).contains("long area();"))
        XCTAssertTrue(try XCTUnwrap(result["p/Square.java"]).contains("public long area()"))
    }

    func testCallersThatUseTheResultAreCountedAndOnesThatDoNotAreNot() async throws {
        try add("p/T.java", """
        package p;
        class T {
            int €size() { return 1; }
            void a() { int n = size(); }
            void b() { size(); }
            long c() { return size() + 1; }
        }
        """)
        let plan = try await plan(request: header { $0.returnType = "String" })
        XCTAssertTrue(plan.warnings.contains { $0.contains("2 call sites use the result") }, "\(plan.warnings)")
    }

    func testAConstructorHasNoReturnType() async throws {
        try add("p/T.java", "package p;\nclass T {\n    €T(int a) {}\n}\n")
        let plan = try await plan(request: header(name: "T") { $0.returnType = "int" })
        XCTAssertEqual(plan.blockingError, "A constructor has no return type.")
    }

    // MARK: Access

    func testWideningInsertsTheKeywordAndKeepsAnnotations() async throws {
        try add("p/T.java", """
        package p;
        class T {
            void €run() {}
            @Deprecated
            static void other() {}
        }
        """)
        let plan = try await plan(request: header { $0.visibility = .public })
        XCTAssertNil(plan.blockingError)
        XCTAssertTrue(try XCTUnwrap(apply(plan)["p/T.java"]).contains("    public void run() {}"))
    }

    func testAnAnnotationIsKeptInFrontOfTheNewKeyword() async throws {
        try add("p/T.java", "package p;\nclass T {\n    @Deprecated\n    static void €run() {}\n}\n")
        let text = try await after("p/T.java", header { $0.visibility = .protected })
        XCTAssertTrue(text.contains("@Deprecated\n    protected static void run() {}"), text)
        try add("p/U.java", "package p;\nclass U {\n    @Deprecated void €run() {}\n}\n")
        let only = try await after("p/U.java", caretIn: "p/U.java", header { $0.visibility = .public })
        XCTAssertTrue(only.contains("@Deprecated public void run() {}"), only)
    }

    func testAnExistingKeywordIsReplacedOrRemoved() async throws {
        try add("p/T.java", "package p;\npublic class T {\n    public void €run() {}\n}\n")
        let narrowed = try await after("p/T.java", header { $0.visibility = .protected })
        XCTAssertTrue(narrowed.contains("protected void run() {}"), narrowed)
        let packagePrivate = try await after("p/T.java", header { $0.visibility = .packagePrivate })
        XCTAssertTrue(packagePrivate.contains("    void run() {}"), packagePrivate)
        XCTAssertFalse(packagePrivate.contains("public void run"), packagePrivate)
    }

    func testAccessAndReturnTypeThatStartAtTheSameByteAreOneEdit() async throws {
        try add("p/T.java", "package p;\nclass T {\n    void €run() {}\n}\n")
        let plan = try await plan(request: header { $0.visibility = .public; $0.returnType = "int" })
        XCTAssertNil(plan.blockingError)
        XCTAssertTrue(try XCTUnwrap(apply(plan)["p/T.java"]).contains("public int run() {}"))
    }

    func testAnInterfaceMethodStaysPublicAndItsImplementationsFollow() async throws {
        try add("p/Shape.java", "package p;\npublic interface Shape { void area(); }\n")
        try add("p/Square.java", "package p;\npublic class Square implements Shape {\n    public void €area() {}\n}\n")
        let refused = try await plan(request: header(name: "area") { $0.visibility = .protected })
        XCTAssertEqual(refused.blockingError, "An interface method is always public.")
        let allowed = try await plan(request: header(name: "area") { $0.visibility = .public; $0.returnType = "int" })
        let result = try apply(allowed)
        XCTAssertTrue(try XCTUnwrap(result["p/Shape.java"]).contains("int area();"), "\(result)")
        XCTAssertFalse(try XCTUnwrap(result["p/Shape.java"]).contains("public int area"), "an interface method keeps no keyword")
    }

    func testAMethodWithAFamilyCannotBePrivate() async throws {
        try add("p/Base.java", "package p;\npublic class Base { public void run() {} }\n")
        try add("p/Sub.java", "package p;\npublic class Sub extends Base {\n    @Override public void €run() {}\n}\n")
        let plan = try await plan(request: header { $0.visibility = .private })
        XCTAssertEqual(plan.blockingError, "A method that overrides or is overridden cannot be private.")
    }

    func testNarrowingWarnsAboutCallersOutsideTheNewScope() async throws {
        try add("p/T.java", "package p;\npublic class T {\n    public void €run() {}\n}\n")
        try add("q/User.java", "package q;\nimport p.T;\nclass User { void go(T t) { t.run(); t.run(); } }\n")
        try add("p/Near.java", "package p;\nclass Near { void go(T t) { t.run(); } }\n")
        let packagePrivate = try await plan(request: header { $0.visibility = .packagePrivate })
        XCTAssertTrue(packagePrivate.warnings.contains { $0.contains("2 call sites are outside the new access scope") }, "\(packagePrivate.warnings)")
        let privatePlan = try await plan(request: header { $0.visibility = .private })
        XCTAssertTrue(privatePlan.warnings.contains { $0.contains("3 call sites are outside the new access scope") }, "\(privatePlan.warnings)")
        let widened = try await plan(request: header { $0.visibility = .public })
        XCTAssertEqual(widened.blockingError, "Change the method name, its parameters or its header.")
    }

    // MARK: throws

    func testAddingAThrowsClauseWarnsAboutCallersThatDoNotHandleIt() async throws {
        try add("p/T.java", """
        package p;
        import java.io.IOException;
        class T {
            void €run() {}
            void bare() { run(); }
            void caught() { try { run(); } catch (IOException e) {} }
            void broad() { try { run(); } catch (Exception e) {} }
            void declared() throws IOException { run(); }
            void declaredBroad() throws Exception { run(); }
            void inLambda() { Runnable r = () -> run(); }
        }
        """)
        let plan = try await plan(request: header { $0.thrownTypes = ["IOException"] })
        XCTAssertNil(plan.blockingError)
        XCTAssertTrue(try XCTUnwrap(apply(plan)["p/T.java"]).contains("void run() throws IOException {}"))
        XCTAssertTrue(plan.warnings.contains { $0.contains("2 call sites do not handle IOException") }, "\(plan.warnings)")
    }

    func testAnUncheckedExceptionNeedsNoHandlingAndNoWarning() async throws {
        try add("p/T.java", "package p;\nclass T {\n    void €run() {}\n    void bare() { run(); }\n}\n")
        let plan = try await plan(request: header { $0.thrownTypes = ["IllegalStateException"] })
        XCTAssertTrue(try XCTUnwrap(apply(plan)["p/T.java"]).contains("void run() throws IllegalStateException {}"))
        XCTAssertFalse(plan.warnings.contains { $0.contains("handle") }, "\(plan.warnings)")
    }

    func testThrowsIsReplacedAndRemoved() async throws {
        try add("p/T.java", "package p;\nclass T {\n    void €run() throws Exception {}\n}\n")
        let replaced = try await after("p/T.java", header { $0.thrownTypes = ["java.io.IOException", "InterruptedException"] })
        XCTAssertTrue(replaced.contains("void run() throws java.io.IOException, InterruptedException {}"), replaced)
        let removed = try await after("p/T.java", header { $0.thrownTypes = [] })
        XCTAssertTrue(removed.contains("void run() {}"), removed)
    }

    func testThrowsGoesOnEveryMemberOfTheFamily() async throws {
        try add("p/Task.java", "package p;\npublic interface Task { void run(); }\n")
        try add("p/Job.java", "package p;\npublic class Job implements Task {\n    public void €run() {}\n}\n")
        let result = try apply(try await plan(request: header { $0.thrownTypes = ["Exception"] }))
        XCTAssertTrue(try XCTUnwrap(result["p/Task.java"]).contains("void run() throws Exception;"), "\(result)")
        XCTAssertTrue(try XCTUnwrap(result["p/Job.java"]).contains("public void run() throws Exception {}"), "\(result)")
    }

    func testBadExceptionNamesAreRefused() async throws {
        try add("p/T.java", "package p;\nclass T {\n    void €run() {}\n}\n")
        let plan = try await plan(request: header { $0.thrownTypes = ["not a type"] })
        XCTAssertEqual(plan.blockingError, "Enter valid exception type names.")
    }

    func testAnUnchangedHeaderIsRefused() async throws {
        try add("p/T.java", "package p;\nclass T {\n    void €run() throws Exception {}\n}\n")
        let plan = try await plan(request: header { $0.thrownTypes = ["Exception"]; $0.returnType = "void" })
        XCTAssertEqual(plan.blockingError, "Change the method name, its parameters or its header.")
    }

    func testHeaderAndParametersChangeTogether() async throws {
        try add("p/T.java", "package p;\nclass T {\n    void €run(int a) {}\n    void use() { run(1); }\n}\n")
        let request = header(parameters: [
            JavaSignatureParameter(oldIndex: 0, type: "int", name: "a"),
            JavaSignatureParameter(oldIndex: nil, type: "int", name: "b", callSiteValue: "0"),
        ]) {
            $0.returnType = "int"; $0.visibility = .public; $0.thrownTypes = ["Exception"]
        }
        let text = try await after("p/T.java", request)
        XCTAssertTrue(text.contains("public int run(int a, int b) throws Exception {}"), text)
        XCTAssertTrue(text.contains("run(1, 0);"), text)
    }

    // MARK: Delegate

    private func extra(_ count: Int = 1) -> [JavaSignatureParameter] {
        [JavaSignatureParameter(oldIndex: 0, type: "int", name: "a"),
         JavaSignatureParameter(oldIndex: nil, type: "int", name: "b", callSiteValue: "0")]
    }

    func testTheOldMethodStaysAsADelegateAndCallersAreLeftAlone() async throws {
        try add("p/T.java", """
        package p;
        class T {
            int €run(int a) { return a; }
            int use() { return run(1); }
        }
        """)
        let text = try await after("p/T.java", header(parameters: extra()) { $0.keepsDelegate = true })
        XCTAssertTrue(text.contains("int run(int a, int b) { return a; }"), text)
        XCTAssertTrue(text.contains("    int run(int a) {\n        return run(a, 0);\n    }"), text)
        XCTAssertTrue(text.contains("return run(1);"), "the caller is untouched: \(text)")
    }

    func testRenamingWithADelegateKeepsTheOldNameForwarding() async throws {
        try add("p/T.java", "package p;\nclass T {\n    void €old(int a) {}\n    void use() { old(1); }\n}\n")
        let request = header(name: "fresh", parameters: [JavaSignatureParameter(oldIndex: 0, type: "int", name: "a")]) { $0.keepsDelegate = true }
        let text = try await after("p/T.java", request)
        XCTAssertTrue(text.contains("void fresh(int a) {}"), text)
        XCTAssertTrue(text.contains("void old(int a) {\n        fresh(a);\n    }"), text)
        XCTAssertTrue(text.contains("old(1);"), text)
    }

    func testAnInterfaceGetsADefaultDelegateAndImplementationsTakeTheNewSignature() async throws {
        try add("p/Task.java", "package p;\npublic interface Task {\n    void run(int a);\n}\n")
        try add("p/Job.java", "package p;\npublic class Job implements Task {\n    @Override public void €run(int a) {}\n}\n")
        let plan = try await plan(request: header(parameters: extra()) { $0.keepsDelegate = true })
        XCTAssertNil(plan.blockingError)
        let result = try apply(plan)
        let task = try XCTUnwrap(result["p/Task.java"])
        XCTAssertTrue(task.contains("void run(int a, int b);"), task)
        XCTAssertTrue(task.contains("default void run(int a) {\n        run(a, 0);\n    }"), task)
        XCTAssertTrue(try XCTUnwrap(result["p/Job.java"]).contains("public void run(int a, int b) {}"), "\(result)")
        XCTAssertEqual(result["p/Job.java"]?.components(separatedBy: "run(").count, 2, "no delegate in the implementation: \(result)")
    }

    func testAnAbstractRootKeepsAConcreteDelegate() async throws {
        try add("p/Base.java", "package p;\npublic abstract class Base {\n    protected abstract int €size(int a);\n}\n")
        let text = try await after("p/Base.java", header(name: "size", parameters: extra()) { $0.keepsDelegate = true })
        XCTAssertTrue(text.contains("protected abstract int size(int a, int b);"), text)
        XCTAssertTrue(text.contains("protected int size(int a) {\n        return size(a, 0);\n    }"), text)
    }

    func testADelegateNeedsADifferentSignature() async throws {
        try add("p/T.java", "package p;\nclass T {\n    int €run(int a) { return a; }\n}\n")
        let same = try await plan(request: header { $0.keepsDelegate = true; $0.returnType = "long" })
        XCTAssertEqual(same.blockingError, "A delegate needs a different name or parameter list.")
        try add("p/C.java", "package p;\nclass C {\n    €C(int a) {}\n}\n")
        let constructor = try await plan(caretIn: "p/C.java", request: header(name: "C", parameters: extra()) { $0.keepsDelegate = true })
        XCTAssertEqual(constructor.blockingError, "A constructor cannot keep a delegate.")
    }

    // MARK: Method references

    private func addY() -> [JavaSignatureParameter] {
        [JavaSignatureParameter(oldIndex: 0, type: "int", name: "x"),
         JavaSignatureParameter(oldIndex: nil, type: "int", name: "y", callSiteValue: "0")]
    }

    func testAStaticReferenceKeepsItsArityAndPassesTheNewValue() async throws {
        try add("p/T.java", """
        package p;
        import java.util.function.Function;
        class T {
            static int €twice(int x) { return x * 2; }
            Function<Integer, Integer> f = T::twice;
        }
        """)
        let text = try await after("p/T.java", header(name: "twice", parameters: addY()) { _ in })
        XCTAssertTrue(text.contains("Function<Integer, Integer> f = (arg0) -> T.twice(arg0, 0);"), text)
    }

    func testAnUnboundInstanceReferenceTakesTheReceiverAsItsFirstArgument() async throws {
        try add("p/T.java", """
        package p;
        import java.util.function.BiFunction;
        class T {
            int €size(int a) { return a; }
            BiFunction<T, Integer, Integer> g = T::size;
        }
        """)
        let text = try await after("p/T.java", header(name: "size", parameters: addY()) { _ in })
        XCTAssertTrue(text.contains("(arg0, arg1) -> arg0.size(arg1, 0)"), text)
    }

    func testBoundReferencesOnThisAndSuperAreConverted() async throws {
        try add("p/T.java", """
        package p;
        import java.util.function.IntUnaryOperator;
        class T {
            int €run(int x) { return x; }
            IntUnaryOperator a = this::run;
        }
        """)
        let text = try await after("p/T.java", header(parameters: addY()) { _ in })
        XCTAssertTrue(text.contains("IntUnaryOperator a = (arg0) -> this.run(arg0, 0);"), text)
    }

    /// `other::run` reads `other` once, when the reference is made; a lambda would read it on every call, so a
    /// variable that is reassigned (or null at creation) would behave differently, and a local that is not
    /// effectively final could not be captured at all. These stay as they are, with a warning that says why.
    func testReferencesOnAVariableOrFieldAreLeftAloneAndExplained() async throws {
        try add("p/T.java", """
        package p;
        import java.util.function.IntUnaryOperator;
        class T {
            int €run(int x) { return x; }
            T other = this;
            static final T INSTANCE = new T();
            IntUnaryOperator b = other::run;
            IntUnaryOperator c = this.other::run;
            IntUnaryOperator d = INSTANCE::run;
            IntUnaryOperator e(T local) { return local::run; }
        }
        """)
        let plan = try await plan(request: header(parameters: addY()) { _ in })
        let text = try XCTUnwrap(apply(plan)["p/T.java"])
        for reference in ["other::run", "this.other::run", "INSTANCE::run", "local::run"] {
            XCTAssertTrue(text.contains(reference), "\(reference) must stay: \(text)")
        }
        XCTAssertFalse(text.contains("->"), text)
        let warning = try XCTUnwrap(plan.warnings.first { $0.contains("may no longer compile") }, "\(plan.warnings)")
        XCTAssertTrue(warning.contains("4 method references"), warning)
        XCTAssertTrue(warning.contains("read it again on every call"), warning)
    }

    func testReorderingAndRemovingArePassedThroughTheLambda() async throws {
        try add("p/T.java", """
        package p;
        import java.util.function.BiFunction;
        class T {
            static int €mix(int a, int b) { return a - b; }
            BiFunction<Integer, Integer, Integer> swapped = T::mix;
        }
        """)
        let swapped = [JavaSignatureParameter(oldIndex: 1, type: "int", name: "b"), JavaSignatureParameter(oldIndex: 0, type: "int", name: "a")]
        let text = try await after("p/T.java", header(name: "mix", parameters: swapped) { _ in })
        XCTAssertTrue(text.contains("(arg0, arg1) -> T.mix(arg1, arg0)"), text)
        let dropped = [JavaSignatureParameter(oldIndex: 1, type: "int", name: "b")]
        let removed = try await after("p/T.java", header(name: "mix", parameters: dropped) { _ in })
        XCTAssertTrue(removed.contains("(arg0, arg1) -> T.mix(arg1)"), removed)
    }

    func testAPureRenameJustRenamesTheReference() async throws {
        try add("p/T.java", """
        package p;
        import java.util.function.IntUnaryOperator;
        class T {
            static int €old(int x) { return x; }
            IntUnaryOperator f = T::old;
        }
        """)
        let text = try await after("p/T.java", header(name: "fresh", parameters: [JavaSignatureParameter(oldIndex: 0, type: "int", name: "x")]) { _ in })
        XCTAssertTrue(text.contains("IntUnaryOperator f = T::fresh;"), text)
    }

    func testTheLambdaParametersAvoidNamesTheFileAlreadyUses() async throws {
        try add("p/T.java", """
        package p;
        import java.util.function.IntUnaryOperator;
        class T {
            static int €run(int x) { int arg0 = x; return arg0; }
            IntUnaryOperator f = T::run;
        }
        """)
        let text = try await after("p/T.java", header(parameters: addY()) { _ in })
        XCTAssertTrue(text.contains("(arg1) -> T.run(arg1, 0)"), text)
    }

    func testAReferenceWhoseReceiverIsAnExpressionStaysAWarning() async throws {
        try add("p/T.java", """
        package p;
        import java.util.function.IntUnaryOperator;
        class T {
            int €run(int x) { return x; }
            T make() { return this; }
            IntUnaryOperator f = make()::run;
        }
        """)
        let plan = try await plan(request: header(parameters: addY()) { _ in })
        let text = try XCTUnwrap(apply(plan)["p/T.java"])
        XCTAssertTrue(text.contains("make()::run"), text)
        XCTAssertTrue(plan.warnings.contains { $0.contains("may no longer compile") }, "\(plan.warnings)")
    }

    // MARK: Scaffold

    private func header(
        name: String = "run", parameters: [JavaSignatureParameter]? = nil,
        _ configure: (inout JavaChangeSignature.Request) -> Void
    ) -> JavaChangeSignature.Request {
        var request = parameters.map { JavaChangeSignature.Request(newName: name, parameters: $0) }
            ?? JavaChangeSignature.Request(newName: name, addParameter: nil, removeLastParameter: false)
        configure(&request)
        return request
    }

    /// The text of `file` after the plan for `request` is applied.
    private func after(_ file: String, caretIn caret: String? = nil, _ request: JavaChangeSignature.Request) async throws -> String {
        let plan = try await self.plan(caretIn: caret, request: request)
        return try XCTUnwrap(apply(plan)[file], "no edit in \(file): \(plan.blockingError ?? "")")
    }

    private func add(_ name: String, _ marked: String) throws {
        if let marker = marked.range(of: "€") {
            markerOffsets[name] = marked.utf16.distance(from: marked.utf16.startIndex, to: marker.lowerBound.samePosition(in: marked.utf16)!)
        }
        try fixture.add(name, marked)
    }

    private func plan(caretIn file: String? = nil, request: JavaChangeSignature.Request) async throws -> WorkspaceEditPlan {
        let environment = try await fixture.build()
        let caretFile = file ?? markerOffsets.keys.sorted().first!
        let caret = try XCTUnwrap(markerOffsets[caretFile])
        return await JavaChangeSignature.plan(
            source: try XCTUnwrap(fixture.sources[caretFile]), caretOffset: caret, url: fixture.url(caretFile),
            request: request, index: environment.index, candidates: JavaTextScanCandidateSource(),
            roots: [fixture.root], environment: environment, isReadOnly: { _ in false }
        )
    }

    private func apply(_ plan: WorkspaceEditPlan) throws -> [String: String] {
        let edit = plan.workspaceEdit()
        var result: [String: String] = [:]
        for url in edit.changes.keys {
            var text = try String(contentsOf: url, encoding: .utf8) as NSString
            for change in edit.orderedEdits(for: url) {
                let length = change.range.end.utf16Offset - change.range.start.utf16Offset
                text = text.replacingCharacters(
                    in: NSRange(location: change.range.start.utf16Offset, length: length), with: change.replacement
                ) as NSString
            }
            let prefix = fixture.root.standardizedFileURL.path + "/"
            result[url.standardizedFileURL.path.replacingOccurrences(of: prefix, with: "")] = text as String
        }
        return result
    }
}
