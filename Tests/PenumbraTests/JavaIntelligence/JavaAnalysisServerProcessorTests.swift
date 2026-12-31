@testable import JavaIntelligence
import XCTest

/// The warm server with annotation processors: a processor that writes a source file, Lombok members of
/// classes that aren't open, and buffers that don't parse.
final class JavaAnalysisServerProcessorTests: XCTestCase {
    private let work = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("server-processors-\(UUID().uuidString)", isDirectory: true)
    private var environment: ParityTestSupport.Environment?
    private var client: JavaAnalysisServerClient?

    override func setUpWithError() throws {
        let environment = try ParityTestSupport.requireEnvironment()
        self.environment = environment
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        client = JavaAnalysisServerClient(configuration: JavaAnalysisServerConfiguration(
            jarURL: environment.jarURL, javaExecutable: environment.jdk.home.appendingPathComponent("bin/java")
        ))
    }

    override func tearDown() async throws {
        await client?.shutdown()
        try? FileManager.default.removeItem(at: work)
    }

    func testAProcessorThatWritesASourceFileIsChecked() async throws {
        let client = try XCTUnwrap(client)
        let processor = try buildProcessor()
        try await client.configure(JavaAnalysisServerModule(moduleId: "gen", sourcepath: [], processorPath: [processor]))

        let report = try await client.checkReport(
            moduleId: "gen", file: write("Use.java", ""), text: "public class Use { int v = gen.Made.value(); }\n"
        )

        XCTAssertTrue(report.analyzed)
        XCTAssertEqual(errors(report), [])
    }

    func testAProcessorReadingAMissingOutputResourceDoesNotSeeAnEmptyFile() async throws {
        let client = try XCTUnwrap(client)
        let source = write("probesrc/x/ResourceProbe.java", """
        package x;
        import java.util.Set;
        import javax.annotation.processing.*;
        import javax.lang.model.SourceVersion;
        import javax.lang.model.element.TypeElement;
        @SupportedAnnotationTypes("*")
        public class ResourceProbe extends AbstractProcessor {
            private boolean done;
            @Override public SourceVersion getSupportedSourceVersion() { return SourceVersion.latestSupported(); }
            @Override public boolean process(Set<? extends TypeElement> annotations, RoundEnvironment round) {
                if (done) return false;
                done = true;
                try {
                    var file = processingEnv.getFiler().getResource(
                            javax.tools.StandardLocation.CLASS_OUTPUT, "", "META-INF/missing.json");
                    try (var stream = file.openInputStream()) {
                        throw new IllegalStateException("a missing output resource opened as an empty file");
                    }
                } catch (java.io.IOException expected) {}
                try (var writer = processingEnv.getFiler().createSourceFile("gen.Made").openWriter()) {
                    writer.write("package gen; public class Made { public static int value() { return 1; } }");
                } catch (java.io.IOException failure) {
                    throw new java.io.UncheckedIOException(failure);
                }
                return false;
            }
        }
        """)
        let out = work.appendingPathComponent("resource-processor")
        _ = write("resource-processor/META-INF/services/javax.annotation.processing.Processor", "x.ResourceProbe\n")
        let javac = Process()
        javac.executableURL = try XCTUnwrap(environment?.jdk.javac)
        javac.arguments = ["-proc:none", "-d", out.path, source.path]
        try javac.run()
        javac.waitUntilExit()
        XCTAssertEqual(javac.terminationStatus, 0)
        try await client.configure(JavaAnalysisServerModule(moduleId: "resource", sourcepath: [], processorPath: [out]))

        let report = try await client.checkReport(
            moduleId: "resource", file: write("UseResource.java", ""),
            text: "public class UseResource { int v = gen.Made.value(); }\n"
        )

        XCTAssertTrue(report.analyzed)
        XCTAssertEqual(errors(report), [])
    }

    func testABufferThatDoesNotParseDoesNotHideTheFileBeingChecked() async throws {
        let client = try XCTUnwrap(client)
        try await client.configure(JavaAnalysisServerModule(moduleId: "plain", sourcepath: []))
        let broken = JavaAnalysisServerOverlay(file: write("Broken.java", ""), text: "class Broken { void f( }\n")

        let report = try await client.checkReport(
            moduleId: "plain", file: write("Use.java", ""), text: "public class Use { Missing m; }\n", overlays: [broken]
        )

        XCTAssertTrue(report.analyzed)
        XCTAssertEqual(errors(report).count, 1, "\(errors(report))")
    }

    func testAFileThatDoesNotParseIsNotReportedAsAnalyzed() async throws {
        let client = try XCTUnwrap(client)
        try await client.configure(JavaAnalysisServerModule(moduleId: "plain", sourcepath: []))

        let report = try await client.checkReport(
            moduleId: "plain", file: write("Use.java", ""), text: "public class Use { void f( }\n"
        )

        XCTAssertFalse(report.analyzed)
    }

    /// Needs a Lombok jar (`PENUMBRA_LOMBOK_JAR`, 1.18.34 or later); it isn't bundled with the repository.
    func testLombokMembersOfAClassThatIsNotOpenResolve() async throws {
        guard let lombok = ProcessInfo.processInfo.environment["PENUMBRA_LOMBOK_JAR"],
              FileManager.default.fileExists(atPath: lombok) else {
            throw XCTSkip("set PENUMBRA_LOMBOK_JAR to a Lombok jar")
        }
        let client = try XCTUnwrap(client)
        let jar = URL(fileURLWithPath: lombok)
        let sources = work.appendingPathComponent("src")
        _ = write("src/p/Person.java", """
        package p;
        import lombok.Builder;
        import lombok.Data;
        @Data
        @Builder
        public class Person {
            private String name;
        }
        """)
        try await client.configure(JavaAnalysisServerModule(
            moduleId: "lombok", classpath: [jar], sourcepath: [sources], processorPath: [jar]
        ))

        let report = try await client.checkReport(
            moduleId: "lombok", file: sources.appendingPathComponent("p/User.java"),
            text: "package p;\npublic class User { String f(Person p) { return p.getName() + Person.builder().name(\"x\").build(); } }\n"
        )

        XCTAssertTrue(report.analyzed)
        XCTAssertEqual(errors(report), [])
    }

    func testLombokSupertypeLoadedFromTheSourcepathGetsProcessed() async throws {
        guard let lombok = ProcessInfo.processInfo.environment["PENUMBRA_LOMBOK_JAR"],
              FileManager.default.fileExists(atPath: lombok) else {
            throw XCTSkip("set PENUMBRA_LOMBOK_JAR to a Lombok jar")
        }
        let client = try XCTUnwrap(client)
        let jar = URL(fileURLWithPath: lombok)
        let sources = work.appendingPathComponent("src2")
        _ = write("src2/p/Base.java", """
        package p;
        import lombok.Data;
        @Data
        public class Base {
            private String baseName;
        }
        """)
        _ = write("src2/p/Child.java", """
        package p;
        import lombok.Data;
        @Data
        public class Child extends Base {
            private String childName;
        }
        """)
        try await client.configure(JavaAnalysisServerModule(
            moduleId: "lombok-super", classpath: [jar], sourcepath: [sources], processorPath: [jar]
        ))
        let report = try await client.checkReport(
            moduleId: "lombok-super", file: sources.appendingPathComponent("p/User.java"),
            text: "package p;\npublic class User { String f() { return new Child().getBaseName() + new Child().getChildName(); } }\n"
        )
        XCTAssertTrue(report.analyzed)
        XCTAssertEqual(errors(report), [])
    }

    // MARK: - Helpers
    // MARK: - Helpers

    private func errors(_ report: JavaAnalysisCheck) -> [String] {
        report.diagnostics.filter { $0.severity == .error }.map(\.message)
    }

    private func write(_ name: String, _ text: String) -> URL {
        let url = work.appendingPathComponent(name)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// A processor that writes `gen.Made` in its first round, compiled with the test JDK.
    private func buildProcessor() throws -> URL {
        let source = write("procsrc/x/Gen.java", """
        package x;
        import java.util.Set;
        import javax.annotation.processing.*;
        import javax.lang.model.SourceVersion;
        import javax.lang.model.element.TypeElement;
        @SupportedAnnotationTypes("*")
        public class Gen extends AbstractProcessor {
            private boolean done;
            @Override public SourceVersion getSupportedSourceVersion() { return SourceVersion.latestSupported(); }
            @Override public boolean process(Set<? extends TypeElement> annotations, RoundEnvironment round) {
                if (done) return false;
                done = true;
                try (var writer = processingEnv.getFiler().createSourceFile("gen.Made").openWriter()) {
                    writer.write("package gen; public class Made { public static int value() { return 1; } }");
                } catch (java.io.IOException failure) {
                    throw new java.io.UncheckedIOException(failure);
                }
                return false;
            }
        }
        """)
        let out = work.appendingPathComponent("processor")
        _ = write("processor/META-INF/services/javax.annotation.processing.Processor", "x.Gen\n")
        let javac = Process()
        javac.executableURL = try XCTUnwrap(environment?.jdk.javac)
        javac.arguments = ["-proc:none", "-d", out.path, source.path]
        try javac.run()
        javac.waitUntilExit()
        XCTAssertEqual(javac.terminationStatus, 0)
        return out
    }
}
