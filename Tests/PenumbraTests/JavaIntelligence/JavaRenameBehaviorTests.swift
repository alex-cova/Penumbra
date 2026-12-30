import EditorIntelligence
@testable import JavaIntelligence
import XCTest

/// Renaming a local or a field must never change which variable a name refers to: each case runs before and
/// after with `javac`, or the rename refuses. The `€` marks the name being renamed.
final class JavaRenameBehaviorTests: XCTestCase {
    private lazy var fixture = JavaReferenceFixture.required()

    func testALocalRenamedToAFieldsNameDoesNotCaptureIt() async throws {
        try main("""
        static int count = 10;

        static void run() {
            int €n = 1;
            count = n + count;
            System.out.println(count);
        }
        """)
        try assertBehaviorPreservedOrRefused(try await rename(to: "count"), fixture: fixture)
    }

    func testALocalRenamedToAnotherLocalIsRefused() async throws {
        try main("""
        static void run() {
            int a = 1;
            int €b = 2;
            System.out.println(a + b);
        }
        """)
        let plan = try await rename(to: "a")
        XCTAssertNotNil(plan.blockingError)
    }

    func testALocalRenamedToANameALambdaDeclaresIsRefused() async throws {
        try main("""
        interface Op {
            int apply(int x);
        }

        static void run() {
            int €base = 1;
            Op op = x -> x + base;
            System.out.println(op.apply(2));
        }
        """)
        let plan = try await rename(to: "x")
        XCTAssertNotNil(plan.blockingError)
    }

    func testAPlainLocalIsStillRenamed() async throws {
        try main("""
        static void run() {
            int €total = 2;
            System.out.println(total * total);
        }
        """)
        try assertBehaviorPreserved(try await rename(to: "size"), fixture: fixture)
    }

    func testAFieldRenameKeepsUsesALocalWouldShadow() async throws {
        try main("""
        private int €total = 5;

        void add(int sum) {
            total += sum;
            System.out.println(total);
        }

        static void run() {
            new Main().add(3);
        }
        """)
        try assertBehaviorPreserved(try await rename(to: "sum"), fixture: fixture)
    }

    func testAStaticFieldRenameKeepsUsesAParameterWouldShadow() async throws {
        try main("""
        static int €count = 5;

        static void show(int total) {
            System.out.println(count + total);
        }

        static void run() {
            show(2);
        }
        """)
        try assertBehaviorPreserved(try await rename(to: "total"), fixture: fixture)
    }

    func testAFieldRenameDoesNotTakeOverAStaticImport() async throws {
        try fixture.add("p/Limits.java", "package p; public class Limits { public static final int MAX = 100; }")
        try fixture.add("p/Main.java", """
        package p;

        import static p.Limits.MAX;

        public class Main {
            static int €limit = 5;

            public static void main(String[] args) {
                System.out.println(MAX + limit);
            }
        }
        """)
        try assertBehaviorPreservedOrRefused(try await rename(to: "MAX"), fixture: fixture)
    }

    // MARK: - Renames that must stay allowed

    func testALocalTakesANameUsedOnlyInAnotherMethod() async throws {
        try main("""
        static int count = 3;

        static void show() {
            System.out.println(count);
        }

        static void run() {
            int €n = 2;
            System.out.println(n);
            show();
        }
        """)
        try assertBehaviorPreserved(try await rename(to: "count"), fixture: fixture)
    }

    func testAFieldTakesANameANestedClassUsesForItsOwnField() async throws {
        try main("""
        static int €size = 4;

        static class Box {
            int width = 2;

            int area() {
                return width * width;
            }
        }

        static void run() {
            System.out.println(size + new Box().area());
        }
        """)
        try assertBehaviorPreserved(try await rename(to: "width"), fixture: fixture)
    }

    func testAnOuterFieldIsQualifiedInsideAnAnonymousClass() async throws {
        try main("""
        private int €total = 7;

        Runnable task() {
            return new Runnable() {
                int sum = 100;

                @Override
                public void run() {
                    System.out.println(total + sum);
                }
            };
        }

        static void run() {
            new Main().task().run();
        }
        """)
        try assertBehaviorPreserved(try await rename(to: "sum"), fixture: fixture)
    }

    func testAFieldIsQualifiedInsideALambdaThatDeclaresTheName() async throws {
        try main("""
        interface Op {
            int apply(int x);
        }

        static int €offset = 10;

        static void run() {
            Op op = value -> value + offset;
            System.out.println(op.apply(1));
        }
        """)
        try assertBehaviorPreserved(try await rename(to: "value"), fixture: fixture)
    }

    func testAnEnumConstantRenameFollowsSwitchLabels() async throws {
        try main("""
        enum Color {
            €RED, GREEN
        }

        static void run() {
            int ROSE = 1;
            Color color = Color.RED;
            switch (color) {
                case RED -> System.out.println("red " + ROSE);
                default -> System.out.println("other");
            }
        }
        """)
        try assertBehaviorPreserved(try await rename(to: "ROSE"), fixture: fixture)
    }

    func testARecordComponentRenameFollowsItsAccessor() async throws {
        try main("""
        record Point(int €x, int y) {
            Point {
                if (x < 0) {
                    throw new IllegalArgumentException();
                }
            }

            int sum() {
                return x + y;
            }
        }

        static void run() {
            Point point = new Point(2, 3);
            System.out.println(point.x() + point.sum());
        }
        """)
        try assertBehaviorPreserved(try await rename(to: "left"), fixture: fixture)
    }
}

private extension JavaRenameBehaviorTests {
    func main(_ members: String) throws {
        try fixture.addMain(members)
    }

    func rename(to newName: String) async throws -> RenamePlan {
        try await fixture.rename(to: newName)
    }
}
