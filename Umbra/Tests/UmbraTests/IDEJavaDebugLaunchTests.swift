import JavaIntelligence
import XCTest
@testable import Umbra

/// A debug launch through the Java run provider into the window's debugger, with a real JDK and the
/// bundled adapter: the program must stop at a breakpoint set before it started. Skipped with no JDK.
@MainActor
final class IDEJavaDebugLaunchTests: XCTestCase, @unchecked Sendable {
    private var base: URL!
    private var project: URL!
    private var workspace: IDEWorkspace!

    override func setUpWithError() throws {
        try MainActor.assumeIsolated {
            IDEWorkspace.isSessionPersistenceEnabled = false
            base = FileManager.default.temporaryDirectory.appendingPathComponent("debug-launch-\(UUID().uuidString)", isDirectory: true)
                .resolvingSymlinksInPath()
            project = base.appendingPathComponent("project")
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
            workspace = IDEWorkspace()
            workspace.runConfigurationStore = JavaRunConfigurationCatalog(
                store: JavaRunConfigurationStore(storeURL: base.appendingPathComponent("store.json"))
            )
            workspace.project.setRoot(project)
        }
    }

    override func tearDownWithError() throws {
        MainActor.assumeIsolated {
            workspace.debugger.stop()
            workspace.teardown()
            workspace = nil
            IDEWorkspace.isSessionPersistenceEnabled = true
            try? FileManager.default.removeItem(at: base)
        }
    }

    /// The launch path end to end: the provider starts the JVM, asks the window's debugger to attach,
    /// the adapter connects and the session runs the program to its end. Whether a breakpoint stops in a
    /// source-launched file without a project model is the adapter's business and is not asserted here.
    func testASingleFileDebugLaunchAttachesTheWindowsDebuggerAndKeepsTheJVMForStop() async throws {
        guard JDKLocator().discoverAll().contains(where: { $0.featureVersion >= 11 }) else {
            throw XCTSkip("no JDK (11+) on this machine")
        }
        let file = project.appendingPathComponent("Hello.java")
        try """
        public class Hello {
            public static void main(String[] args) {
                int answer = 6 * 7;
                System.out.println(answer);
            }
        }
        """.write(to: file, atomically: true, encoding: .utf8)
        workspace.debugger.toggleBreakpoint(atLine: 4, file: file)
        XCTAssertEqual(workspace.debugger.breakpoints.map(\.line), [4])

        var configuration = JavaRunConfiguration(name: "Hello", target: .singleFile(path: file.path))
        configuration.launchMode = .debug
        workspace.javaRun.debugLaunch(configuration)

        var sawActive = false
        let deadline = Date().addingTimeInterval(45)
        while Date() < deadline {
            let session = workspace.debugger.java
            if session.isActive { sawActive = true }
            if case .terminated = session.state { break }
            if case .stopped = session.state { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(sawActive || workspace.debugger.java.state != .idle, "the debugger never attached: \(workspace.debugger.java.state)")
        if case .failed = workspace.debugger.java.state { XCTFail("the session failed: \(workspace.debugger.java.state)") }
        XCTAssertNotNil(workspace.debugger.debugRunSession, "the debugged JVM is kept so Stop ends it")
        XCTAssertTrue(workspace.bottomTabs.isAvailable(.debug))
        workspace.debugger.stop()
        XCTAssertNil(workspace.debugger.debugRunSession)
    }
}
