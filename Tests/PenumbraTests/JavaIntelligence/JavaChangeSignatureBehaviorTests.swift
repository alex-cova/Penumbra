import EditorIntelligence
@testable import JavaIntelligence
import XCTest

/// Change Signature must keep what the program does: each case runs before and after with `javac`, or the
/// change is refused.
final class JavaChangeSignatureBehaviorTests: XCTestCase {
    private lazy var fixture = JavaReferenceFixture.required()

    func testReorderingFollowsIntoLambdas() async throws {
        try main("""
        interface Join {
            String €apply(String a, String b);
        }

        static void run() {
            Join join = (first, second) -> first + second;
            System.out.println(join.apply("x", "y"));
        }
        """)
        try assertBehaviorPreservedOrRefused(try await change("apply", [parameter(1, "String", "b"), parameter(0, "String", "a")]), fixture: fixture)
    }

    func testReorderingFollowsIntoLambdasPassedToAMethod() async throws {
        try main("""
        interface Join {
            String €apply(String a, String b);
        }

        static String use(Join join) {
            return join.apply("x", "y");
        }

        static void run() {
            System.out.println(use((first, second) -> first + second));
        }
        """)
        try assertBehaviorPreservedOrRefused(try await change("apply", [parameter(1, "String", "b"), parameter(0, "String", "a")]), fixture: fixture)
    }

    func testReorderingWithAMethodReferenceIsRefusedOrKept() async throws {
        try main("""
        interface Join {
            String €apply(String a, String b);
        }

        static String concat(String x, String y) {
            return x + y;
        }

        static void run() {
            Join join = Main::concat;
            System.out.println(join.apply("x", "y"));
        }
        """)
        try assertBehaviorPreservedOrRefused(try await change("apply", [parameter(1, "String", "b"), parameter(0, "String", "a")]), fixture: fixture)
    }

    func testReorderingFollowsIntoAnonymousClasses() async throws {
        try main("""
        abstract static class Join {
            abstract String €apply(String a, String b);
        }

        static void run() {
            Join join = new Join() {
                @Override
                String apply(String first, String second) {
                    return first + second;
                }
            };
            System.out.println(join.apply("x", "y"));
        }
        """)
        try assertBehaviorPreservedOrRefused(try await change("apply", [parameter(1, "String", "b"), parameter(0, "String", "a")]), fixture: fixture)
    }

    func testARenamedParameterDoesNotCaptureAField() async throws {
        try main("""
        static int limit = 1;

        static int €clamp(int value, int max) {
            return Math.min(value, max + limit);
        }

        static void run() {
            System.out.println(clamp(10, 2));
        }
        """)
        let parameters = [parameter(0, "int", "value"), parameter(1, "int", "limit")]
        try assertBehaviorPreservedOrRefused(try await change("clamp", parameters), fixture: fixture)
    }

    func testAChangedSignatureDoesNotTakeOverAnotherOverload() async throws {
        try main("""
        static void €show(String text, int times) {
            System.out.println("changed");
        }

        static void show(Object value) {
            System.out.println("object");
        }

        static void run() {
            show("x", 1);
            show("y");
        }
        """)
        try assertBehaviorPreservedOrRefused(try await change("show", [parameter(0, "String", "text")]), fixture: fixture)
    }

    func testADelegateNeverCallsItself() async throws {
        try main("""
        static void €show(int value) {
            System.out.println(value);
        }

        static void run() {
            show(1);
        }
        """)
        let plan = try await fixture.changeSignature(of: "show", to: [parameter(0, "long", "value")], delegate: true)
        try assertBehaviorPreservedOrRefused(plan, fixture: fixture)
    }

    func testAPlainReorderStillWorks() async throws {
        try main("""
        static void €show(String name, int times) {
            System.out.println(name + times);
        }

        static void run() {
            show("x", 1);
        }
        """)
        try assertBehaviorPreserved(try await change("show", [parameter(1, "int", "times"), parameter(0, "String", "name")]), fixture: fixture)
    }

    // MARK: - Changes that must stay allowed

    func testAnAddedParameterReachesLambdasAndOverrides() async throws {
        try main("""
        interface Join {
            String €apply(String a, String b);
        }

        static void run() {
            Join lambda = (String first, String second) -> first + second;
            Join anonymous = new Join() {
                @Override
                public String apply(String x, String y) {
                    return y + x;
                }
            };
            System.out.println(lambda.apply("x", "y") + anonymous.apply("a", "b"));
        }
        """)
        let parameters = [parameter(1, "String", "b"), parameter(0, "String", "a"), parameter(nil, "int", "count", value: "0")]
        try assertBehaviorPreserved(try await change("apply", parameters), fixture: fixture)
    }

    func testARemovedParameterLeavesLambdasThatIgnoreIt() async throws {
        try main("""
        interface Op {
            int €apply(int a, int unused);
        }

        static void run() {
            Op op = (value, ignored) -> value * 2;
            System.out.println(op.apply(3, 4));
        }
        """)
        try assertBehaviorPreserved(try await change("apply", [parameter(0, "int", "a")]), fixture: fixture)
    }

    func testAnEnumConstantOverrideIsReordered() async throws {
        try main("""
        enum Op {
            MINUS {
                @Override
                int apply(int left, int right) {
                    return left - right;
                }
            };

            abstract int €apply(int a, int b);
        }

        static void run() {
            System.out.println(Op.MINUS.apply(10, 3));
        }
        """)
        try assertBehaviorPreserved(try await change("apply", [parameter(1, "int", "b"), parameter(0, "int", "a")]), fixture: fixture)
    }

    func testAParameterTakesAFieldsNameWhenTheFieldIsReachedThroughThis() async throws {
        try main("""
        static class Box {
            private final int size;

            €Box(int initial) {
                this.size = initial;
            }

            int size() {
                return size;
            }
        }

        static void run() {
            System.out.println(new Box(5).size());
        }
        """)
        try assertBehaviorPreserved(try await change("Box", [parameter(0, "int", "size")]), fixture: fixture)
    }
}

private extension JavaChangeSignatureBehaviorTests {
    func main(_ members: String) throws {
        try fixture.addMain(members)
    }

    func change(_ name: String, _ parameters: [JavaSignatureParameter]) async throws -> WorkspaceEditPlan {
        try await fixture.changeSignature(of: name, to: parameters)
    }

    /// The parameter that was at position `old`, or a new one passed `value` at call sites.
    func parameter(_ old: Int?, _ type: String, _ name: String, value: String = "") -> JavaSignatureParameter {
        JavaSignatureParameter(oldIndex: old, type: type, name: name, callSiteValue: value)
    }
}
