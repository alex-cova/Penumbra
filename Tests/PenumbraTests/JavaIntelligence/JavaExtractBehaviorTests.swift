import EditorIntelligence
@testable import JavaIntelligence
import XCTest

/// Extract Variable, Method, Constant and Field must not change what a program does: each case runs before
/// and after with `javac`, or the refactoring refuses. The selection is between `«` and `»`.
final class JavaExtractBehaviorTests: XCTestCase {
    private lazy var fixture = JavaReferenceFixture.required(indexingJDK: true)
    private var selection = NSRange()

    // MARK: - Extract Variable

    func testALoopConditionIsNotEvaluatedOnce() async throws {
        try main("""
        int remaining = 2;
        int rounds;

        void run() {
            while («more()») {
                System.out.println("step");
                if (++rounds > 5) break;
            }
        }

        boolean more() {
            return remaining-- > 0;
        }
        """)
        let plan = try await plan(.extractVariable, name: "again")
        XCTAssertEqual(plan.blockingError?.contains("repeatedly"), true, plan.blockingError ?? "transformed")
    }

    func testAShortCircuitOperandStaysConditional() async throws {
        try main("""
        String text;

        void run() {
            boolean ok = text != null && «text.length() > 0»;
            System.out.println(ok);
        }
        """)
        try assertBehaviorPreservedOrRefused(try await plan(.extractVariable, name: "longEnough"), fixture: fixture)
    }

    func testEvaluationOrderWithinAStatementIsKept() async throws {
        try main("""
        void run() {
            System.out.println(first() + «second()»);
        }

        int first() {
            System.out.print("first ");
            return 1;
        }

        int second() {
            System.out.print("second ");
            return 2;
        }
        """)
        try assertBehaviorPreservedOrRefused(try await plan(.extractVariable, name: "two"), fixture: fixture)
    }

    func testABracelessBranchStaysConditional() async throws {
        try main("""
        void run() {
            boolean skip = true;
            if (!skip)
                System.out.println(«compute()»);
        }

        int compute() {
            System.out.println("computed");
            return 1;
        }
        """)
        try assertBehaviorPreservedOrRefused(try await plan(.extractVariable, name: "value"), fixture: fixture)
    }

    func testANewNameDoesNotHideAField() async throws {
        try main("""
        int total = 10;

        void run() {
            int x = «2 + 3»;
            System.out.println(x + total);
        }
        """)
        try assertBehaviorPreservedOrRefused(try await plan(.extractVariable, name: "total"), fixture: fixture)
    }

    func testAPlainExpressionIsStillExtracted() async throws {
        try main("""
        void run() {
            int a = 2;
            System.out.println(«a * a»);
        }
        """)
        try assertBehaviorPreserved(try await plan(.extractVariable, name: "square"), fixture: fixture)
    }

    // MARK: - Extract Method

    func testAWrittenLocalIsReturned() async throws {
        try main("""
        void run() {
            int[] values = {1, 2, 3};
            int sum = 0;
            «for (int v : values) {
                sum += v;
            }»
            System.out.println(sum);
        }
        """)
        try assertBehaviorPreservedOrRefused(try await plan(.extractMethod, name: "addAll"), fixture: fixture)
    }

    func testANestedReturnStillLeavesTheCaller() async throws {
        try main("""
        void run() {
            show(null);
        }

        void show(String x) {
            «if (x == null) {
                return;
            }
            System.out.println(x);»
            System.out.println("after");
        }
        """)
        try assertBehaviorPreservedOrRefused(try await plan(.extractMethod, name: "print"), fixture: fixture)
    }

    func testALocalDeclaredInTheSelectionIsStillAvailable() async throws {
        try main("""
        void run() {
            int base = 2;
            «int twice = base * 2;
            System.out.println("in");»
            System.out.println(twice);
        }
        """)
        try assertBehaviorPreservedOrRefused(try await plan(.extractMethod, name: "doubled"), fixture: fixture)
    }

    func testACheckedExceptionStillCompiles() async throws {
        try main("""
        void run() {
            try {
                «pause();»
                System.out.println("ran");
            } catch (InterruptedException e) {
                System.out.println("interrupted");
            }
        }

        void pause() throws InterruptedException {
            Thread.sleep(1);
        }
        """)
        try assertBehaviorPreservedOrRefused(try await plan(.extractMethod, name: "rest"), fixture: fixture)
    }

    func testPlainStatementsAreStillExtracted() async throws {
        try main("""
        void run() {
            String name = "x";
            «System.out.println("hello " + name);
            System.out.println("bye " + name);»
        }
        """)
        try assertBehaviorPreserved(try await plan(.extractMethod, name: "greet"), fixture: fixture)
    }

    // MARK: - Extract Constant and Field

    func testAConstantIsNotSharedState() async throws {
        try main("""
        void run() {
            count();
            count();
        }

        void count() {
            java.util.List<Integer> seen = «new java.util.ArrayList<>()»;
            seen.add(1);
            System.out.println(seen.size());
        }
        """)
        try assertBehaviorPreservedOrRefused(try await plan(.extractConstant, name: "SEEN"), fixture: fixture)
    }

    func testAFieldIsInitializedWhereItWas() async throws {
        try main("""
        void run() {
            count();
            count();
        }

        void count() {
            java.util.List<Integer> seen = «new java.util.ArrayList<>()»;
            seen.add(1);
            System.out.println(seen.size());
        }
        """)
        try assertBehaviorPreservedOrRefused(try await plan(.extractField, name: "seenItems"), fixture: fixture)
    }

    func testAnExpressionStatementBecomesADeclaration() async throws {
        try main("""
        int count;

        void run() {
            «next()»;
            System.out.println(count);
        }

        int next() {
            return ++count;
        }
        """)
        try assertBehaviorPreserved(try await plan(.extractVariable, name: "value"), fixture: fixture)
    }

    func testAnInferredTypeIsImported() async throws {
        try main("""
        void run() {
            System.out.println(«java.util.Arrays.asList(1, 2)».size());
        }
        """)
        try assertBehaviorPreserved(try await plan(.extractVariable, name: "numbers"), fixture: fixture)
    }

    func testAVoidCallIsNotReturned() async throws {
        try main("""
        void run() {
            «System.out.print("x")»;
        }
        """)
        try assertBehaviorPreserved(try await plan(.extractMethod, name: "printX"), fixture: fixture)
    }

    func testAnImmutableListBecomesAConstant() async throws {
        try main("""
        void run() {
            java.util.List<String> names = «java.util.List.of("a", "b")»;
            System.out.println(names);
        }
        """)
        let changed = try assertBehaviorPreserved(try await plan(.extractConstant, name: "NAMES"), fixture: fixture)
        XCTAssertTrue(changed["p/Main.java"]!.contains("private static final java.util.List<String> NAMES"))
    }

    func testAFieldReadByASuperclassConstructorKeepsItsValue() async throws {
        try main("""
        static class Base {
            Base() {
                init();
            }

            void init() {
            }
        }

        static class Sub extends Base {
            @Override
            void init() {
                System.out.println(«"hi"»);
            }
        }

        void run() {
            new Sub();
        }
        """)
        try assertBehaviorPreserved(try await plan(.extractField, name: "greeting"), fixture: fixture)
    }
}

extension JavaExtractBehaviorTests {
    func testANewConstantDoesNotTakeTheMethodsJavadoc() async throws {
        try main("""
        void run() {
            show();
        }

        /** Prints a greeting. */
        void show() {
            System.out.println(«"hi"»);
        }
        """)
        let changed = try assertBehaviorPreserved(try await plan(.extractConstant, name: "GREETING"), fixture: fixture)
        let text = try XCTUnwrap(changed["p/Main.java"])
        XCTAssertTrue(
            text.contains("private static final String GREETING = \"hi\";\n\n/** Prints a greeting. */\nvoid show()"), text
        )
    }
}

private extension JavaExtractBehaviorTests {

    func main(_ members: String) throws {
        let marked = """
        package p;
        public class Main {
            public static void main(String[] args) {
                new Main().run();
            }

        \(members)
        }
        """
        let ns = marked as NSString
        let start = ns.range(of: "«").location
        let end = ns.range(of: "»").location - 1
        selection = NSRange(location: start, length: end - start)
        try fixture.add("p/Main.java", marked.replacingOccurrences(of: "«", with: "").replacingOccurrences(of: "»", with: ""))
    }

    func plan(_ id: RefactoringID, name: String) async throws -> WorkspaceEditPlan {
        let environment = try await fixture.build()
        let source = try XCTUnwrap(fixture.sources["p/Main.java"])
        let start = JavaNavigationText.position(utf16Offset: selection.location, in: source)
        let end = JavaNavigationText.position(utf16Offset: selection.location + selection.length, in: source)
        let range = EditorIntelligence.TextRange(start: start, end: end)
        let document = Document(
            id: DocumentID(), url: fixture.url("p/Main.java"), displayName: "Main.java",
            contentSnapshot: TextSnapshot(version: 0, text: source), selection: Selection(range: range),
            cursor: Cursor(position: end), viewport: Viewport(x: 0, y: 0, width: 100, height: 100),
            languageIdentifier: "java"
        )
        let provider = JavaRefactoringProvider(
            index: environment.index, indexPaths: JavaIndexPaths(root: fixture.root.appendingPathComponent("cache")),
            candidates: JavaTextScanCandidateSource()
        )
        await provider.setRoots([fixture.root])
        return try await provider.plan(
            id, context: RefactoringContext(document: document, cursor: document.cursor, selection: document.selection),
            parameters: ["name": name]
        )
    }
}
