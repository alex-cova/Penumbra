import JavaIntelligence
@testable import Umbra
import XCTest

/// A run configuration stored in the repository (`.umbra/runConfigurations`) carries VM options and environment
/// the repository chose, which can run any program. It runs only in a folder trusted to run it.
@MainActor
final class IDERunConfigurationTrustTests: XCTestCase, @unchecked Sendable {
    private let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("run-trust-\(UUID().uuidString)", isDirectory: true)
    private var workspace: IDEWorkspace?
    private var jdk: JDKInstallation?

    private var project: URL { base.appendingPathComponent("project") }
    private var marker: URL { base.appendingPathComponent("ran") }

    override func setUp() async throws {
        guard let found = JDKLocator().discoverAll().first(where: { $0.featureVersion >= 11 }) else {
            throw XCTSkip("no JDK (11+) on this machine")
        }
        jdk = found
        IDEWorkspace.isSessionPersistenceEnabled = false
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let workspace = IDEWorkspace()
        workspace.runConfigurationStore = JavaRunConfigurationCatalog(
            store: JavaRunConfigurationStore(storeURL: base.appendingPathComponent("store.json"))
        )
        workspace.project.setRoot(project)
        self.workspace = workspace
    }

    override func tearDown() async throws {
        workspace?.teardown()
        workspace = nil
        IDEWorkspace.isSessionPersistenceEnabled = true
        try? FileManager.default.removeItem(at: base)
    }

    func testAProjectFileConfigurationIsNotRunWhenTheProjectIsNotTrusted() async throws {
        let workspace = try XCTUnwrap(workspace)
        workspace.alertPresenter = ScriptedAlertPresenter([.decline])

        let session = try XCTUnwrap(workspace.javaRun.startRunSession(try configuration(storedInProject: true)))
        await finish(session)

        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), session.log.plainText)
        XCTAssertTrue(session.log.plainText.contains("isn't trusted"), session.log.plainText)
    }

    func testAProjectFileConfigurationRunsOnceTheProjectIsTrusted() async throws {
        let workspace = try XCTUnwrap(workspace)
        workspace.alertPresenter = ScriptedAlertPresenter([.confirm])

        let session = try XCTUnwrap(workspace.javaRun.startRunSession(try configuration(storedInProject: true)))
        await finish(session)

        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path), session.log.plainText)
    }

    func testALocalConfigurationRunsWithoutAsking() async throws {
        let workspace = try XCTUnwrap(workspace)
        let alerts = ScriptedAlertPresenter([])
        workspace.alertPresenter = alerts

        let session = try XCTUnwrap(workspace.javaRun.startRunSession(try configuration(storedInProject: false)))
        await finish(session)

        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path), session.log.plainText)
        XCTAssertTrue(alerts.asked.isEmpty)
    }

    /// A configuration kept on this Mac must not carry a project's configuration past the question.
    func testABeforeLaunchStepFromTheProjectNeedsTrustToo() async throws {
        let workspace = try XCTUnwrap(workspace)
        workspace.alertPresenter = ScriptedAlertPresenter([.decline])
        let shared = try configuration(storedInProject: true)
        workspace.runConfigurationStore.save(shared, forProject: project)
        workspace.run.refreshLastRunConfiguration()
        var local = try configuration(storedInProject: false)
        local.vmArguments = "-Dmarker=\(base.appendingPathComponent("local").path)"
        local.beforeLaunch = [.runConfiguration(shared.id)]

        let session = try XCTUnwrap(workspace.javaRun.startRunSession(local))
        await finish(session)

        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), session.log.plainText)
        XCTAssertTrue(session.log.plainText.contains("isn't trusted"), session.log.plainText)
    }

    /// A single-file program that writes ``marker``, where the VM options say.
    private func configuration(storedInProject: Bool) throws -> JavaRunConfiguration {
        let file = project.appendingPathComponent("Marker.java")
        try """
        public class Marker {
            public static void main(String[] args) throws Exception {
                java.nio.file.Files.writeString(java.nio.file.Path.of(System.getProperty("marker")), "ran");
            }
        }
        """.write(to: file, atomically: true, encoding: .utf8)
        var configuration = JavaRunConfiguration(
            name: "Marker", target: .singleFile(path: file.path), vmArguments: "-Dmarker=\(marker.path)",
            storeAsProjectFile: storedInProject
        )
        configuration.jdkHome = try XCTUnwrap(jdk).home.path
        return configuration
    }

    private func finish(_ session: IDERunSession) async {
        let deadline = Date().addingTimeInterval(60)
        while session.isActive, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }
}
