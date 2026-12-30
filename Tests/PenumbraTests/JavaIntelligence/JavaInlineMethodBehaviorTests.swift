import EditorIntelligence
@testable import JavaIntelligence
import XCTest

/// Inline Method must not change what a program does: each case runs before and after with `javac`, or
/// the refactoring refuses.
final class JavaInlineMethodBehaviorTests: XCTestCase {
    private lazy var fixture = JavaReferenceFixture.required()

    func testASimpleExpressionIsStillInlined() async throws {
        try main("""
        void run() {
            int x = €add(1, 2);
            System.out.println(x * add(x, x));
        }

        private int add(int a, int b) {
            return a + b;
        }
        """)
        let changed = try assertBehaviorPreserved(try await plan(), fixture: fixture)
        XCTAssertFalse(changed["p/Main.java"]!.contains("add"))
    }

    func testVoidStatementsAreStillInlined() async throws {
        try main("""
        void run() {
            €greet("bo");
            greet("al");
        }

        private void greet(String name) {
            System.out.println("hi " + name);
        }
        """)
        let changed = try assertBehaviorPreserved(try await plan(), fixture: fixture)
        XCTAssertFalse(changed["p/Main.java"]!.contains("greet"))
    }

    func testStatementsBeforeTheReturnAreNotDropped() async throws {
        try main("""
        int hits;

        void run() {
            int x = next();
            System.out.println(x + " " + hits);
        }

        private int €next() {
            hits++;
            return 7;
        }
        """)
        try assertBehaviorPreservedOrRefused(try await plan(), fixture: fixture)
    }

    func testEveryStatementStaysUnderTheCondition() async throws {
        try main("""
        int a = 1, b = 1;

        void run() {
            boolean reset = a > 5;
            if (reset) reset();
            System.out.println(a + " " + b);
        }

        private void €reset() {
            a = 0;
            b = 0;
        }
        """)
        try assertBehaviorPreservedOrRefused(try await plan(), fixture: fixture)
    }

    func testAnEarlyReturnDoesNotSkipTheCallersCode() async throws {
        try main("""
        void run() {
            log(null);
            System.out.println("cleanup");
        }

        private void €log(String s) {
            if (s == null) return;
            System.out.println(s);
        }
        """)
        try assertBehaviorPreservedOrRefused(try await plan(), fixture: fixture)
    }

    func testASideEffectingArgumentUsedTwiceRunsOnce() async throws {
        try main("""
        int n;

        void run() {
            System.out.println(sq(next()) + " " + n);
        }

        int next() {
            return ++n;
        }

        private int €sq(int v) {
            return v * v;
        }
        """)
        try assertBehaviorPreservedOrRefused(try await plan(), fixture: fixture)
    }

    func testAnUnusedSideEffectingArgumentStillRuns() async throws {
        try main("""
        int n;

        void run() {
            System.out.println(zero(next()) + " " + n);
        }

        int next() {
            return ++n;
        }

        private int €zero(int v) {
            return 0;
        }
        """)
        try assertBehaviorPreservedOrRefused(try await plan(), fixture: fixture)
    }

    func testArgumentsKeepTheirEvaluationOrder() async throws {
        try main("""
        int n;

        void run() {
            System.out.println(backwards(next(), next()));
        }

        int next() {
            return ++n;
        }

        private int €backwards(int a, int b) {
            return b * 10 + a;
        }
        """)
        try assertBehaviorPreservedOrRefused(try await plan(), fixture: fixture)
    }

    func testAnAssignedParameterDoesNotChangeTheCallersVariable() async throws {
        try main("""
        void run() {
            int total = 1;
            bump(total);
            System.out.println(total);
        }

        private void €bump(int n) {
            n++;
            System.out.println(n);
        }
        """)
        try assertBehaviorPreservedOrRefused(try await plan(), fixture: fixture)
    }

    func testACallOnAnotherObjectIsNotRewrittenToThis() async throws {
        try main("""
        int value = 1;

        void run() {
            Main other = new Main();
            other.value = 42;
            System.out.println(other.peek() + " " + peek());
        }

        private int €peek() {
            return value;
        }
        """)
        try assertBehaviorPreservedOrRefused(try await plan(), fixture: fixture)
    }

    func testTheReturnTypeStillSelectsTheSameOverload() async throws {
        try main("""
        void run() {
            System.out.println(half(3));
            System.out.println("" + half(5));
        }

        private double €half(int v) {
            return v / 2;
        }
        """)
        try assertBehaviorPreservedOrRefused(try await plan(), fixture: fixture)
    }

    func testALocalAtTheCallSiteDoesNotCaptureAField() async throws {
        try main("""
        int limit = 10;

        void run() {
            int limit = 100;
            System.out.println(next() + limit);
        }

        private int €next() {
            return limit + 1;
        }
        """)
        try assertBehaviorPreservedOrRefused(try await plan(), fixture: fixture)
    }

    func testABodyLocalDoesNotCollideWithTheCallersLocal() async throws {
        try main("""
        void run() {
            int i = 5;
            count();
            System.out.println(i);
        }

        private void €count() {
            for (int i = 0; i < 2; i++) {
                System.out.print(i);
            }
        }
        """)
        try assertBehaviorPreservedOrRefused(try await plan(), fixture: fixture)
    }

    func testAMethodUsedAsAReferenceIsNotRemoved() async throws {
        try main("""
        void run() {
            System.out.println(java.util.stream.IntStream.of(1, 2).map(this::twice).sum() + twice(1));
        }

        private int €twice(int v) {
            return v * 2;
        }
        """)
        try assertBehaviorPreservedOrRefused(try await plan(), fixture: fixture)
    }

    func testRecursionThroughThisIsRefused() async throws {
        try main("""
        void run() {
            System.out.println(fact(4));
        }

        private int €fact(int n) {
            return n <= 1 ? 1 : n * this.fact(n - 1);
        }
        """)
        try assertBehaviorPreservedOrRefused(try await plan(), fixture: fixture)
    }

    func testASynchronizedMethodIsNotInlined() async throws {
        try main("""
        void run() {
            touch();
        }

        private synchronized void €touch() {
            System.out.println(Thread.holdsLock(this));
        }
        """)
        try assertBehaviorPreservedOrRefused(try await plan(), fixture: fixture)
    }
}

private extension JavaInlineMethodBehaviorTests {

    /// `members` become the body of `p.Main`, whose `main` calls `run()`.
    func main(_ members: String) throws {
        try fixture.add("p/Main.java", """
        package p;
        public class Main {
            public static void main(String[] args) {
                new Main().run();
            }

        \(members)
        }
        """)
    }

    func plan() async throws -> WorkspaceEditPlan {
        let environment = try await fixture.build()
        let caret = try XCTUnwrap(fixture.caretLocation)
        let source = try XCTUnwrap(fixture.sources[caret.file])
        let position = TextPosition(line: 0, column: caret.utf16Offset, utf16Offset: caret.utf16Offset)
        let selection = Selection(range: TextRange(start: position, end: position))
        let document = Document(
            id: DocumentID(), url: fixture.url(caret.file), displayName: caret.file,
            contentSnapshot: TextSnapshot(version: 0, text: source), selection: selection,
            cursor: Cursor(position: position), viewport: Viewport(x: 0, y: 0, width: 100, height: 100),
            languageIdentifier: "java"
        )
        return await JavaInlineMethod.plan(
            source: source,
            context: RefactoringContext(document: document, cursor: Cursor(position: position), selection: selection),
            url: fixture.url(caret.file), index: environment.index, cacheRoot: fixture.root
        )
    }
}
