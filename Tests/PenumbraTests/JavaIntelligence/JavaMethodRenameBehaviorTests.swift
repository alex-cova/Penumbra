import EditorIntelligence
@testable import JavaIntelligence
import XCTest

/// Renaming a method must never change which method a call runs: each case runs before and after with
/// `javac`, or the rename refuses. The `€` marks the name being renamed.
final class JavaMethodRenameBehaviorTests: XCTestCase {
    private lazy var fixture = JavaReferenceFixture.required()

    func testAMethodRenameDoesNotStartOverridingInASubclass() async throws {
        try main("""
        static class Base {
            String €name() {
                return "base";
            }

            String show() {
                return name();
            }
        }

        static class Sub extends Base {
            String title() {
                return "sub";
            }
        }

        static void run() {
            System.out.println(new Sub().show());
        }
        """)
        try assertBehaviorPreservedOrRefused(try await rename(to: "title"), fixture: fixture)
    }

    func testAMethodRenameDoesNotStealAnOverload() async throws {
        try main("""
        static void €log(int x) {
            System.out.println("int");
        }

        static void print(long x) {
            System.out.println("long");
        }

        static void run() {
            print(5);
            log(5);
        }
        """)
        try assertBehaviorPreservedOrRefused(try await rename(to: "print"), fixture: fixture)
    }

    func testAMethodRenameDoesNotHideAnOuterMethod() async throws {
        try main("""
        static String title() {
            return "outer";
        }

        static class Inner {
            String €name() {
                return "inner";
            }

            String show() {
                return title();
            }
        }

        static void run() {
            System.out.println(new Inner().show());
        }
        """)
        try assertBehaviorPreservedOrRefused(try await rename(to: "title"), fixture: fixture)
    }

    func testAMethodRenameDoesNotTakeOverAStaticImport() async throws {
        try fixture.add("p/Logs.java", """
        package p;

        public class Logs {
            public static void €log(int x) {
                System.out.println("logs");
            }
        }
        """)
        try fixture.add("q/Prints.java", """
        package q;

        public class Prints {
            public static void print(long x) {
                System.out.println("prints");
            }
        }
        """)
        try fixture.add("p/Main.java", """
        package p;

        import static p.Logs.log;
        import static q.Prints.print;

        public class Main {
            public static void main(String[] args) {
                log(1);
                print(2);
            }
        }
        """)
        try assertBehaviorPreservedOrRefused(try await rename(to: "print"), fixture: fixture)
    }

    func testAnOverrideInAnAnonymousClassFollowsTheRename() async throws {
        try main("""
        abstract static class Greeter {
            abstract String €greet();
        }

        static void run() {
            Greeter g = new Greeter() {
                @Override
                String greet() {
                    return "hi";
                }
            };
            System.out.println(g.greet());
        }
        """)
        try assertBehaviorPreserved(try await rename(to: "hello"), fixture: fixture)
    }

    func testAnOverrideInAnEnumConstantFollowsTheRename() async throws {
        try main("""
        enum Op {
            TWICE {
                @Override
                int apply(int a) {
                    return a * 2;
                }
            };

            abstract int €apply(int a);
        }

        static void run() {
            System.out.println(Op.TWICE.apply(4));
        }
        """)
        try assertBehaviorPreserved(try await rename(to: "run"), fixture: fixture)
    }

    // MARK: - Renames that must stay allowed

    func testAMethodTakesANameAnUnrelatedOverloadHas() async throws {
        try main("""
        static void €log(int x) {
            System.out.println("int");
        }

        static void print(String text) {
            System.out.println(text);
        }

        static class Sub {
            void print(int a, int b) {
                System.out.println(a + b);
            }
        }

        static void run() {
            print("text");
            log(5);
            new Sub().print(1, 2);
        }
        """)
        try assertBehaviorPreserved(try await rename(to: "print"), fixture: fixture)
    }

    func testAnInterfaceMethodRenameFollowsImplementations() async throws {
        try main("""
        interface Shape {
            int €area();
        }

        static class Square implements Shape {
            @Override
            public int area() {
                return 4;
            }
        }

        static void run() {
            Shape anonymous = new Shape() {
                @Override
                public int area() {
                    return 9;
                }
            };
            System.out.println(new Square().area() + anonymous.area());
        }
        """)
        try assertBehaviorPreserved(try await rename(to: "size"), fixture: fixture)
    }
}

private extension JavaMethodRenameBehaviorTests {
    func main(_ members: String) throws {
        try fixture.addMain(members)
    }

    func rename(to newName: String) async throws -> RenamePlan {
        try await fixture.rename(to: newName)
    }
}
