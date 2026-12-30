import EditorIntelligence
@testable import JavaIntelligence
import XCTest

/// Inline Variable must not change what a program does: each case runs before and after with `javac`, or
/// the refactoring refuses.
final class JavaInlineVariableBehaviorTests: XCTestCase {
    private lazy var fixture = JavaReferenceFixture.required()

    func testALiteralIsStillInlinedEverywhere() async throws {
        try main("""
        void run() {
            int €size = 3;
            System.out.println(size + size * 2);
        }
        """)
        let changed = try assertBehaviorPreserved(try await plan(), fixture: fixture)
        XCTAssertFalse(changed["p/Main.java"]!.contains("size"))
    }

    func testPrecedenceSurvivesParenthesesAroundTheOperands() async throws {
        try main("""
        void run() {
            int a = 4, b = 5;
            int €n = (a + 1) * (b + 1);
            System.out.println(1000 / n);
        }
        """)
        try assertBehaviorPreserved(try await plan(), fixture: fixture)
    }

    func testAWidenedValueKeepsItsDeclaredType() async throws {
        try main("""
        void run() {
            double €d = 1;
            System.out.println(d / 2);
            System.out.println(d);
        }
        """)
        try assertBehaviorPreserved(try await plan(), fixture: fixture)
    }

    func testAnInputAssignedLaterIsNotRead() async throws {
        try main("""
        void run() {
            int x = 1;
            int €v = x;
            x = 9;
            System.out.println(v + " " + x);
        }
        """)
        try assertBehaviorPreservedOrRefused(try await plan(), fixture: fixture)
    }

    func testAFieldChangedByACallIsNotReadLater() async throws {
        try main("""
        int count;

        void run() {
            int €before = count;
            bump();
            System.out.println(before + " " + count);
        }

        void bump() {
            count++;
        }
        """)
        try assertBehaviorPreservedOrRefused(try await plan(), fixture: fixture)
    }

    func testAComputationWithEffectsIsNotRepeated() async throws {
        try main("""
        int next;

        void run() {
            int €id = next();
            System.out.println(id);
            System.out.println(id);
        }

        int next() {
            return ++next;
        }
        """)
        try assertBehaviorPreservedOrRefused(try await plan(), fixture: fixture)
    }

    func testAnEffectIsNotDroppedWithAnUnreadVariable() async throws {
        try main("""
        int next;

        void run() {
            int €id = next();
            System.out.println(next);
        }

        int next() {
            return ++next;
        }
        """)
        try assertBehaviorPreservedOrRefused(try await plan(), fixture: fixture)
    }

    func testAnEffectIsNotReorderedPastAnotherCall() async throws {
        try main("""
        void run() {
            int €v = first();
            System.out.println(second() + v);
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
        try assertBehaviorPreservedOrRefused(try await plan(), fixture: fixture)
    }

    func testAnEffectIsNotMovedIntoALoop() async throws {
        try main("""
        int next;

        void run() {
            int €v = next();
            for (int i = 0; i < 3; i++) {
                System.out.println(v);
            }
        }

        int next() {
            return ++next;
        }
        """)
        try assertBehaviorPreservedOrRefused(try await plan(), fixture: fixture)
    }

    func testAnObjectIsNotCreatedTwice() async throws {
        try main("""
        void run() {
            java.util.List<String> €names = new java.util.ArrayList<>();
            names.add("a");
            System.out.println(names.size());
        }
        """)
        try assertBehaviorPreservedOrRefused(try await plan(), fixture: fixture)
    }

    func testASingleUseInTheNextStatementIsStillInlined() async throws {
        try main("""
        void run() {
            String €name = greeting();
            System.out.println(name);
        }

        String greeting() {
            return "hi";
        }
        """)
        let changed = try assertBehaviorPreserved(try await plan(), fixture: fixture)
        XCTAssertTrue(changed["p/Main.java"]!.contains("System.out.println(greeting());"))
    }

    func testALambdaKeepsItsType() async throws {
        try main("""
        void run() {
            Runnable €task = () -> System.out.println("run");
            task.run();
        }
        """)
        try assertBehaviorPreservedOrRefused(try await plan(), fixture: fixture)
    }

    func testAnArrayLiteralStaysValidJava() async throws {
        try main("""
        void run() {
            int[] €values = {4, 5};
            System.out.println(values[1]);
        }
        """)
        try assertBehaviorPreservedOrRefused(try await plan(), fixture: fixture)
    }

    func testAShadowingLocalDoesNotCaptureTheField() async throws {
        try main("""
        int limit = 7;

        void run() {
            int €copy = limit;
            int limit = 100;
            System.out.println(copy + limit);
        }
        """)
        try assertBehaviorPreservedOrRefused(try await plan(), fixture: fixture)
    }
}

private extension JavaInlineVariableBehaviorTests {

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
        return await JavaInlineVariable.plan(
            source: source,
            context: RefactoringContext(document: document, cursor: Cursor(position: position), selection: selection),
            url: fixture.url(caret.file), index: environment.index
        )
    }
}
