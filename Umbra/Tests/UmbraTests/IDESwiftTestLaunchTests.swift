import Foundation
import SubprocessKit
import XCTest
@testable import Umbra

@MainActor
final class IDESwiftTestLaunchTests: XCTestCase {
    private let source = """
    import XCTest
    import Testing
    final class OldTests: XCTestCase {
        func testDouble() {}
    }
    @Suite struct NewSuite {
        @Test func doubles() {}
    }
    @Test func free() {}
    """

    func testFrameworkOfADeclaration() {
        XCTAssertEqual(IDESwiftTestLaunch.framework(of: source, line: 3), .xctest)
        XCTAssertEqual(IDESwiftTestLaunch.framework(of: source, line: 4), .xctest)
        XCTAssertEqual(IDESwiftTestLaunch.framework(of: source, line: 6), .swiftTesting)
        XCTAssertEqual(IDESwiftTestLaunch.framework(of: source, line: 7), .swiftTesting)
        XCTAssertEqual(IDESwiftTestLaunch.framework(of: source, line: 9), .swiftTesting)
        XCTAssertEqual(IDESwiftTestLaunch.framework(of: source, line: nil), .xctest, "a mixed file")
        XCTAssertEqual(IDESwiftTestLaunch.framework(of: "@Test func a() {}", line: nil), .swiftTesting)
        XCTAssertEqual(IDESwiftTestLaunch.framework(of: "struct S {}", line: nil), .xctest)
    }

    func testSwiftTestingFilter() throws {
        func matches(_ filter: String, _ identifier: String) throws -> Bool {
            let pattern = try XCTUnwrap(IDESwiftTestLaunch.swiftTestingFilter(from: filter))
            return identifier.range(of: pattern, options: .regularExpression) != nil
        }
        let identifier = "LibTests.NewSuite/doubles()/T.swift:11:6"
        XCTAssertTrue(try matches("LibTests.NewSuite/doubles", identifier))
        XCTAssertTrue(try matches("LibTests.NewSuite", identifier))
        XCTAssertTrue(try matches("LibTests.", identifier))
        XCTAssertFalse(try matches("LibTests.NewSuite/double", identifier))
        XCTAssertFalse(try matches("LibTests.New", identifier))
        XCTAssertFalse(try matches("OtherTests.NewSuite", identifier))
        XCTAssertTrue(try matches("LibTests.Inner/test", "LibTests.Outer/Inner/test()/T.swift:1:1"))
        XCTAssertTrue(try matches("LibTests.free", "LibTests.free()/T.swift:20:2"))
        XCTAssertNil(IDESwiftTestLaunch.swiftTestingFilter(from: ""))
    }

    func testHelperArgumentsNameTheBundlesExecutable() {
        let bundle = URL(fileURLWithPath: "/b/LibTests.xctest")
        XCTAssertEqual(IDESwiftTestLaunch.swiftTestingArguments(filter: "", bundle: bundle), [
            "--test-bundle-path", "/b/LibTests.xctest/Contents/MacOS/LibTests",
            "--testing-library", "swift-testing"
        ])
        let environment = IDESwiftTestLaunch.environment(
            platformPath: "/P", productsDirectory: URL(fileURLWithPath: "/b"))
        XCTAssertEqual(environment["DYLD_LIBRARY_PATH"], "/b:/P/Developer/usr/lib")
    }

    func testAMacroExpansionFrameIsFoldedOntoItsCaller() {
        let source = URL(fileURLWithPath: "/p/ProbeTests.swift")
        let frames = DAPDebugSession.foldingMacroExpansions([
            IDEDebugFrame(
                id: 1, name: "freestanding macro expansion #1 of expect in module ProbeTests file ProbeTests.swift line 6 column 9:7",
                file: URL(fileURLWithPath: "/nowhere/expansion"), line: 7),
            IDEDebugFrame(id: 2, name: "Probe.stops()", file: nil, line: 7)
        ], sources: [source.path])
        XCTAssertNil(frames[0].file)
        XCTAssertEqual(frames[1].line, 6)
        XCTAssertEqual(frames[1].file, source)
        XCTAssertNil(DAPDebugSession.macroExpansionSite(in: "Probe.stops()"))
    }

    /// `xctest` never runs a `@Test`; the helper does, and the breakpoint in it is hit.
    func testLLDBStopsInsideASwiftTestingTest() async throws {
        guard ProcessInfo.processInfo.environment["UMBRA_LLDB_DAP"] == "1" else {
            throw XCTSkip("Set UMBRA_LLDB_DAP=1 to run the lldb-dap session")
        }
        let userPath = ProcessInfo.processInfo.environment["UMBRA_LLDB_DAP_PATH"]
        guard let adapter = await LLDBDAPAdapter.discover(userPath: userPath),
              let helper = await IDESwiftTestLaunch.resolveTestingHelper(swift: nil),
              let platform = await IDESwiftTestLaunch.resolvePlatformPath() else {
            throw XCTSkip("lldb-dap or swiftpm-testing-helper was not found")
        }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("umbra-dap-testing-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let tests = root.appendingPathComponent("Tests/ProbeTests", isDirectory: true)
        try FileManager.default.createDirectory(at: tests, withIntermediateDirectories: true)
        try """
        // swift-tools-version: 6.0
        import PackageDescription
        let package = Package(name: "probe", targets: [.testTarget(name: "ProbeTests")])
        """.write(to: root.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
        let source = tests.appendingPathComponent("ProbeTests.swift")
        try """
        import Testing

        @Suite struct Probe {
            @Test func stops() {
                let value = Int.random(in: 42...42)
                let doubled = value * 2
                #expect(doubled == 84)
            }
        }
        """.write(to: source, atomically: true, encoding: .utf8)

        func swiftBuild(_ extra: [String]) async throws -> String {
            var request = SubprocessRequest(executable: "/usr/bin/xcrun",
                                            arguments: ["swift", "build", "--build-tests"] + extra)
            request.workingDirectory = root
            request.timeout = .seconds(400)
            let result = try await SubprocessRunner.run(request)
            XCTAssertTrue(result.exit.succeeded, result.stdout.text + result.stderr.text)
            return result.stdout.text
        }
        _ = try await swiftBuild([])
        let shown = try await swiftBuild(["--show-bin-path"])
        let directory = try XCTUnwrap(IDESwiftRunProvider.binDirectory(in: shown))
        let bundle = try XCTUnwrap(IDESwiftRunProvider.testBundle(in: directory, filter: "ProbeTests.Probe/stops"))

        func stop(atLine line: Int) async throws -> DAPDebugSession {
            let session = DAPDebugSession()
            await session.launch(
                adapterPath: adapter, program: URL(fileURLWithPath: helper), workingDirectory: root,
                lineBreakpoints: [source.path: [DAPLineBreakpoint(integerLiteral: line)]],
                arguments: IDESwiftTestLaunch.swiftTestingArguments(filter: "ProbeTests.Probe/stops", bundle: bundle),
                environment: IDESwiftTestLaunch.environment(
                    platformPath: platform, productsDirectory: URL(fileURLWithPath: directory))
            )
            for _ in 0..<300 {
                if session.isStopped { break }
                if case .failed = session.state { break }
                if case .terminated = session.state { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            guard case .stopped(let file, line, _) = session.state else {
                XCTFail("no stop at line \(line): \(session.failureSummary)")
                return session
            }
            XCTAssertEqual(file?.lastPathComponent, "ProbeTests.swift", session.failureSummary)
            return session
        }

        let ordinary = try await stop(atLine: 6)
        XCTAssertTrue(ordinary.variables.contains { $0.name == "value" && $0.value.contains("42") },
                      ordinary.failureSummary)
        ordinary.stop()
        // The `#expect` line stops inside the macro's expansion; it is reported as that line.
        let macro = try await stop(atLine: 7)
        macro.stop()
    }
}
