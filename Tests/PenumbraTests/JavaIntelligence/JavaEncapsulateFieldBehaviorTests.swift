import EditorIntelligence
@testable import JavaIntelligence
import XCTest

/// Encapsulate Field must not change what a program does: each case runs before and after with `javac`.
final class JavaEncapsulateFieldBehaviorTests: XCTestCase {
    private lazy var fixture = JavaReferenceFixture.required()

    func testAStaticSetterAssignsTheField() async throws {
        try add("p/Counter.java", """
        package p;
        public class Counter {
            public static int €count;
        }
        """)
        try main("""
        Counter.count = 5;
        System.out.println(Counter.count);
        """)
        try assertBehaviorPreserved(try await plan(), fixture: fixture)
    }

    func testCompoundAssignmentsAndIncrementsKeepTheirValue() async throws {
        try add("p/Holder.java", """
        package p;
        public class Holder {
            public int €total;
        }
        """)
        try main("""
        Holder h = new Holder();
        h.total = 10;
        h.total += 5;
        h.total *= 2 + 3;
        h.total -= 1;
        h.total++;
        --h.total;
        System.out.println(h.total);
        for (h.total = 0; h.total < 3; h.total++) {
        }
        System.out.println(h.total);
        """)
        try assertBehaviorPreserved(try await plan(), fixture: fixture)
    }

    func testNarrowTypesKeepTheirImplicitCast() async throws {
        try add("p/Holder.java", """
        package p;
        public class Holder {
            public byte €level;
        }
        """)
        try main("""
        Holder h = new Holder();
        h.level += 100;
        h.level += 100;
        h.level++;
        System.out.println(h.level);
        """)
        try assertBehaviorPreserved(try await plan(), fixture: fixture)
    }

    func testAnAssignmentUsedAsAValueIsNotBroken() async throws {
        try add("p/Holder.java", """
        package p;
        public class Holder {
            public int €total;
        }
        """)
        try main("""
        Holder h = new Holder();
        int copy = (h.total = 7);
        int before = h.total++;
        System.out.println(copy + " " + before + " " + h.total);
        """)
        try assertBehaviorPreservedOrRefused(try await plan(), fixture: fixture)
    }

    func testASideEffectingReceiverIsNotEvaluatedTwice() async throws {
        try add("p/Holder.java", """
        package p;
        public class Holder {
            public int €total;
            static int calls;
            static final Holder SHARED = new Holder();
            static Holder next() {
                calls++;
                return SHARED;
            }
        }
        """)
        try main("""
        Holder.next().total += 1;
        System.out.println(Holder.calls + " " + Holder.SHARED.total);
        """)
        try assertBehaviorPreservedOrRefused(try await plan(), fixture: fixture)
    }

    func testAnExistingGetterThatDoesMoreIsNotUsedForReads() async throws {
        try add("p/Holder.java", """
        package p;
        public class Holder {
            public java.util.List<String> €items = new java.util.ArrayList<>();

            public java.util.List<String> getItems() {
                return new java.util.ArrayList<>(items);
            }
        }
        """)
        try main("""
        Holder h = new Holder();
        h.items.add("a");
        System.out.println(h.items.size());
        """)
        try assertBehaviorPreservedOrRefused(try await plan(), fixture: fixture)
    }

    func testAnExistingSetterOfAnotherTypeIsNotCalled() async throws {
        try add("p/Holder.java", """
        package p;
        public class Holder {
            public int €count;

            public void setCount(String text) {
                count = Integer.parseInt(text);
            }
        }
        """)
        try main("""
        Holder h = new Holder();
        h.count = 4;
        System.out.println(h.count);
        """)
        try assertBehaviorPreservedOrRefused(try await plan(), fixture: fixture)
    }

    func testAnnotationTextIsNotRewritten() async throws {
        try add("p/Name.java", """
        package p;
        @java.lang.annotation.Retention(java.lang.annotation.RetentionPolicy.RUNTIME)
        public @interface Name {
            String value();
        }
        """)
        try add("p/Holder.java", """
        package p;
        public class Holder {
            @Name("public_id_static_final") public String €id = "x";
        }
        """)
        try add("p/Main.java", """
        package p;
        public class Main {
            public static void main(String[] args) throws Exception {
                Holder h = new Holder();
                System.out.println(Holder.class.getDeclaredField("id").getAnnotation(Name.class).value() + " " + h.id);
            }
        }
        """)
        try assertBehaviorPreserved(try await plan(), fixture: fixture)
    }

    func testAUsageInAnotherFileAtAnOffsetInsideTheDeclaringClassIsRewritten() async throws {
        try add("p/Holder.java", """
        package p;
        public class Holder {
            public int €value = 3;
            // Padding, so this class's byte range covers the offsets of the usages in Client.java.
            static final String PADDING_ONE = "................................................................";
            static final String PADDING_TWO = "................................................................";
        }
        """)
        try add("p/Client.java", """
        package p;
        class Client {
            static int read(Holder h) {
                return h.value;
            }
        }
        """)
        try main("""
        System.out.println(Client.read(new Holder()));
        """)
        try assertBehaviorPreserved(try await plan(), fixture: fixture)
    }

    func testSubclassAndSiblingClassAccessIsRewritten() async throws {
        try add("p/Base.java", """
        package p;
        public class Base {
            protected int €size = 1;
        }

        class Other {
            int peek(Base base) {
                return base.size;
            }
        }
        """)
        try add("p/Sub.java", """
        package p;
        public class Sub extends Base {
            int grow() {
                size++;
                size += 2;
                return size;
            }
        }
        """)
        try main("""
        Sub s = new Sub();
        System.out.println(s.grow() + " " + new Other().peek(s));
        """)
        try assertBehaviorPreserved(try await plan(), fixture: fixture)
    }

    func testAStaticImportOfTheFieldIsNotLeftDangling() async throws {
        try add("p/Counter.java", """
        package p;
        public class Counter {
            public static int €count = 1;
        }
        """)
        try add("p/Main.java", """
        package p;

        import static p.Counter.count;

        public class Main {
            public static void main(String[] args) {
                count += 2;
                System.out.println(count);
            }
        }
        """)
        try assertBehaviorPreservedOrRefused(try await plan(), fixture: fixture)
    }

    func testOtherFieldsOfTheSameDeclarationStayAccessible() async throws {
        try add("p/Holder.java", """
        package p;
        public class Holder {
            public int €a = 1, b = 2;
        }
        """)
        try main("""
        Holder h = new Holder();
        System.out.println(h.a + h.b);
        """)
        try assertBehaviorPreservedOrRefused(try await plan(), fixture: fixture)
    }

    func testAnAssignmentInAnExpressionLambdaIsNotBroken() async throws {
        try add("p/Holder.java", """
        package p;
        public class Holder {
            public int €value;
        }
        """)
        try main("""
        Holder h = new Holder();
        java.util.function.IntSupplier set = () -> h.value = 9;
        System.out.println(set.getAsInt() + " " + h.value);
        """)
        try assertBehaviorPreservedOrRefused(try await plan(), fixture: fixture)
    }
}

private extension JavaEncapsulateFieldBehaviorTests {

    func add(_ name: String, _ marked: String) throws {
        try fixture.add(name, marked)
    }

    func main(_ body: String) throws {
        try fixture.add("p/Main.java", """
        package p;
        public class Main {
            public static void main(String[] args) {
        \(body)
            }
        }
        """)
    }

    func plan() async throws -> WorkspaceEditPlan {
        let environment = try await fixture.build()
        let caret = try XCTUnwrap(fixture.caretLocation)
        let source = try XCTUnwrap(fixture.sources[caret.file])
        let context = await JavaEncapsulateField.fieldContext(
            source: source, url: fixture.url(caret.file), caretUTF16: caret.utf16Offset,
            index: environment.index, environment: environment
        )
        return await JavaEncapsulateField.encapsulatePlan(
            field: try XCTUnwrap(context), roots: [fixture.root], candidates: JavaTextScanCandidateSource(),
            environment: environment
        )
    }
}
