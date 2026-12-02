import SubprocessKit
import XCTest
@testable import JavaIntelligence

/// A small annotated library compiled with the real `javac`, so a test reads real class files: nullness annotations the
/// way JetBrains (CLASS retention, METHOD and TYPE_USE), JSpecify (TYPE_USE) and `javax.annotation` declare them.
enum JavaAnnotatedLibraryFixture {
    static let sources: [(String, String)] = [
        ("org/jspecify/annotations/Nullable.java", """
        package org.jspecify.annotations;
        import java.lang.annotation.*;
        @Target(ElementType.TYPE_USE) @Retention(RetentionPolicy.RUNTIME) public @interface Nullable {}
        """),
        ("org/jetbrains/annotations/Nullable.java", """
        package org.jetbrains.annotations;
        import java.lang.annotation.*;
        @Retention(RetentionPolicy.CLASS) @Target({ElementType.METHOD, ElementType.FIELD, ElementType.PARAMETER, ElementType.TYPE_USE})
        public @interface Nullable { String value() default ""; }
        """),
        ("org/jetbrains/annotations/NotNull.java", """
        package org.jetbrains.annotations;
        import java.lang.annotation.*;
        @Retention(RetentionPolicy.CLASS) @Target({ElementType.METHOD, ElementType.FIELD, ElementType.PARAMETER, ElementType.TYPE_USE})
        public @interface NotNull { String value() default ""; }
        """),
        ("javax/annotation/CheckForNull.java", """
        package javax.annotation;
        import java.lang.annotation.*;
        @Retention(RetentionPolicy.RUNTIME) public @interface CheckForNull {}
        """),
        ("p/Api.java", """
        package p;
        import java.util.List;
        public class Api {
            public @org.jspecify.annotations.Nullable String jspecify() { return null; }
            public @org.jetbrains.annotations.Nullable String jetbrains(@org.jetbrains.annotations.Nullable String argument) { return null; }
            public @org.jetbrains.annotations.NotNull String notNull() { return ""; }
            @javax.annotation.CheckForNull public String checkForNull() { return null; }
            public @org.jspecify.annotations.Nullable String[] elements() { return null; }
            public String @org.jspecify.annotations.Nullable [] arrayItself() { return null; }
            public List<@org.jspecify.annotations.Nullable String> typeArgument() { return null; }
            @Deprecated public String unrelated() { return ""; }
            public String plain() { return ""; }
        }
        """),
        ("p/Holder.java", """
        package p;
        public class Holder {
            public @org.jspecify.annotations.Nullable String jspecifyField;
            @org.jetbrains.annotations.Nullable public String jetbrainsField;
            @javax.annotation.CheckForNull public String checkField;
            public @org.jetbrains.annotations.NotNull String notNullField = "";
            public @org.jspecify.annotations.Nullable String[] elementsField;
            public String @org.jspecify.annotations.Nullable [] arrayField;
            public @org.jspecify.annotations.Nullable int[] primitiveElements;
            public String plainField;
            public int primitive;
            public Holder(@org.jetbrains.annotations.NotNull String name) {}
            public void take(@org.jetbrains.annotations.NotNull String a, @org.jetbrains.annotations.Nullable String b, String c, int d) {}
            public void takeTyped(@org.jspecify.annotations.Nullable String a, String b) {}
            public void takeArray(@org.jetbrains.annotations.NotNull String[] items) {}
        }
        """),
    ]


    /// Compiles `sources` (plus `extra`) into `directory/classes` and reads `className` back as a stub.
    static func compile(_ className: String, in directory: URL, extra: [(String, String)] = []) async throws -> JavaClassStub {
        let jdk = try ParityTestSupport.requireJDK()
        var files: [String] = []
        for (path, text) in sources + extra {
            let url = directory.appendingPathComponent("src/\(path)")
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
            files.append(url.path)
        }
        let classes = directory.appendingPathComponent("classes")
        try FileManager.default.createDirectory(at: classes, withIntermediateDirectories: true)
        var request = SubprocessRequest(executable: try XCTUnwrap(jdk.javac).path, arguments: ["-d", classes.path] + files)
        request.timeout = .seconds(120)
        let result = try await SubprocessRunner.run(request)
        XCTAssertTrue(result.exit.succeeded, result.stderr.text)
        let bytes = try Data(contentsOf: classes.appendingPathComponent(className.replacingOccurrences(of: ".", with: "/") + ".class"))
        return try ClassFileReader.read(bytes, origin: .jar(URL(fileURLWithPath: "/libs/api.jar")))
    }
}
