import EditorIntelligence
@testable import JavaIntelligence
import XCTest

/// Move Class and Safe Delete must leave the program compiling and behaving the same, or refuse.
final class JavaMoveAndDeleteBehaviorTests: XCTestCase {
    private lazy var fixture = JavaReferenceFixture.required()
    private var caret: (file: String, offset: Int)?

    // MARK: - Move Class

    func testMoveFromAReferenceEditsTheDeclaringFilesPackage() async throws {
        try add("p/Foo.java", """
        /*
         * A licence header that is longer than the first line of the file using the class.
         */
        package p;

        public class Foo {
            public static String name() { return "foo"; }
        }
        """)
        try add("q/Main.java", """
        package q;

        import p.Foo;

        public class Main {
            public static void main(String[] args) {
                System.out.println(€Foo.name());
            }
        }
        """)
        try assertBehaviorPreserved(try await movePlan(to: "r"), fixture: fixture, mainClass: "q.Main")
    }

    func testAFullyQualifiedUseIsRewritten() async throws {
        try add("com/acme/Foo.java", """
        package com.acme;

        public class €Foo {
            public static String name() { return "foo"; }
        }
        """)
        try add("p/Main.java", """
        package p;

        public class Main {
            public static void main(String[] args) {
                System.out.println(com.acme.Foo.name());
            }
        }
        """)
        try assertBehaviorPreserved(try await movePlan(to: "com.acme.util"), fixture: fixture)
    }

    func testUsersInTheOldPackageAndTheMovedFileGetImports() async throws {
        try add("p/Helper.java", "package p; public class Helper { public static String tag() { return \"h\"; } }")
        try add("p/Foo.java", """
        package p;

        public class €Foo {
            public static String name() { return Helper.tag(); }
        }
        """)
        try add("p/Main.java", """
        package p;

        public class Main {
            public static void main(String[] args) {
                System.out.println(Foo.name());
            }
        }
        """)
        try add("q/Other.java", """
        package q;

        import p.*;

        public class Other {
            public static String get() { return Foo.name(); }
        }
        """)
        try assertBehaviorPreserved(try await movePlan(to: "r"), fixture: fixture)
    }

    func testASecondTopLevelClassIsNotMovedWithItsFile() async throws {
        try add("p/Foo.java", """
        package p;

        public class Foo {
            public static String name() { return Helper.tag(); }
        }

        class €Helper {
            static String tag() { return "h"; }
        }
        """)
        try add("p/Main.java", """
        package p;

        public class Main {
            public static void main(String[] args) {
                System.out.println(Foo.name());
            }
        }
        """)
        try assertBehaviorPreservedOrRefused(try await movePlan(to: "r"), fixture: fixture)
    }

    func testPackagePrivateAccessIsNotBroken() async throws {
        try add("p/Helper.java", "package p; class Helper { static String tag() { return \"h\"; } }")
        try add("p/Foo.java", """
        package p;

        public class €Foo {
            public static String name() { return Helper.tag(); }
        }
        """)
        try add("p/Main.java", """
        package p;

        public class Main {
            public static void main(String[] args) {
                System.out.println(Foo.name());
            }
        }
        """)
        try assertBehaviorPreservedOrRefused(try await movePlan(to: "r"), fixture: fixture)
    }

    // MARK: - Safe Delete

    func testDeletingASecondClassKeepsTheFile() async throws {
        try add("p/Main.java", """
        package p;

        public class Main {
            public static void main(String[] args) {
                System.out.println("main");
            }
        }

        class €Unused {
        }
        """)
        try assertBehaviorPreserved(try await deletePlan(), fixture: fixture)
    }

    func testAnOverrideIsNotDeleted() async throws {
        try add("p/Base.java", """
        package p;

        public class Base {
            public String name() { return "base"; }
        }
        """)
        try add("p/Sub.java", """
        package p;

        public class Sub extends Base {
            @Override
            public String €name() { return "sub"; }
        }
        """)
        try add("p/Main.java", """
        package p;

        public class Main {
            public static void main(String[] args) {
                Base b = new Sub();
                System.out.println(b.name());
            }
        }
        """)
        try assertBehaviorPreservedOrRefused(try await deletePlan(), fixture: fixture)
    }

    func testASerializationHookIsNotDeleted() async throws {
        try add("p/Main.java", """
        package p;

        import java.io.*;

        public class Main implements Serializable {
            static final Main ONE = new Main();

            private Object €readResolve() {
                return ONE;
            }

            public static void main(String[] args) throws Exception {
                var bytes = new ByteArrayOutputStream();
                try (var out = new ObjectOutputStream(bytes)) {
                    out.writeObject(ONE);
                }
                try (var in = new ObjectInputStream(new ByteArrayInputStream(bytes.toByteArray()))) {
                    System.out.println(in.readObject() == ONE);
                }
            }
        }
        """)
        try assertBehaviorPreservedOrRefused(try await deletePlan(), fixture: fixture)
    }

    func testAFieldWithAnEffectfulInitializerIsNotDropped() async throws {
        try add("p/Main.java", """
        package p;

        public class Main {
            private static int €registered = register();

            private static int register() {
                System.out.println("registered");
                return 1;
            }

            public static void main(String[] args) {
                System.out.println("main");
            }
        }
        """)
        try assertBehaviorPreservedOrRefused(try await deletePlan(), fixture: fixture)
    }

    func testAnUnusedFieldIsStillDeleted() async throws {
        try add("p/Main.java", """
        package p;

        public class Main {
            private int €unused = 3;

            public static void main(String[] args) {
                System.out.println("main");
            }
        }
        """)
        let changed = try assertBehaviorPreserved(try await deletePlan(), fixture: fixture)
        XCTAssertFalse(changed["p/Main.java"]!.contains("unused"))
    }
}

private extension JavaMoveAndDeleteBehaviorTests {

    func add(_ name: String, _ marked: String) throws {
        try fixture.add(name, marked)
    }

    func context() async throws -> (JavaRefactoringProvider, RefactoringContext) {
        let environment = try await fixture.build()
        let location = try XCTUnwrap(fixture.caretLocation)
        let source = try XCTUnwrap(fixture.sources[location.file])
        let position = JavaNavigationText.position(utf16Offset: location.utf16Offset, in: source)
        let document = Document(
            url: fixture.url(location.file), displayName: location.file,
            contentSnapshot: TextSnapshot(version: 0, text: source),
            selection: Selection(range: EditorIntelligence.TextRange(start: position, end: position)),
            cursor: Cursor(position: position), viewport: Viewport(x: 0, y: 0, width: 100, height: 100),
            languageIdentifier: "java"
        )
        let provider = JavaRefactoringProvider(
            index: environment.index, indexPaths: JavaIndexPaths(root: fixture.root.appendingPathComponent("cache")),
            candidates: JavaTextScanCandidateSource()
        )
        await provider.setRoots([fixture.root])
        return (provider, RefactoringContext(document: document, cursor: document.cursor, selection: document.selection))
    }

    func movePlan(to package: String) async throws -> WorkspaceEditPlan {
        let (provider, context) = try await context()
        return try await provider.plan(.moveClass, context: context, parameters: ["targetPackage": package])
    }

    func deletePlan() async throws -> WorkspaceEditPlan {
        let (provider, context) = try await context()
        return try await provider.plan(.safeDelete, context: context, parameters: [:])
    }
}
