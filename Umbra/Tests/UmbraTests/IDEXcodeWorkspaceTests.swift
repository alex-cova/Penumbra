import Foundation
import JavaIntelligence
import XCTest
@testable import Umbra

/// Workspaces and schemes of an Xcode folder. The last test runs a real `xcodebuild`
/// (`UMBRA_XCODEBUILD=1`).
@MainActor
final class IDEXcodeWorkspaceTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("umbra-xcworkspace-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testFileReferencesResolveAgainstTheirGroupAndTheWorkspaceFolder() {
        let data = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <Workspace version="1.0">
           <FileRef location="group:App/App.xcodeproj"></FileRef>
           <Group location="group:Libraries" name="Libraries">
              <FileRef location="group:Kit/Kit.xcodeproj"></FileRef>
              <FileRef location="container:Pods/Pods.xcodeproj"></FileRef>
           </Group>
           <FileRef location="absolute:/elsewhere/Other.xcodeproj"></FileRef>
        </Workspace>
        """.utf8)
        let found = IDEXcodeWorkspace.references(in: data, base: URL(fileURLWithPath: "/w")).map(\.path)
        XCTAssertEqual(found, [
            "/w/App/App.xcodeproj", "/w/Libraries/Kit/Kit.xcodeproj", "/w/Pods/Pods.xcodeproj",
            "/elsewhere/Other.xcodeproj"
        ])
    }

    private static func reference(_ target: String) -> String {
        "<BuildableReference BuildableIdentifier=\"primary\" BlueprintName=\"\(target)\"></BuildableReference>"
    }

    private var sampleScheme: Data {
        Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <Scheme version="1.7">
          <BuildAction><BuildActionEntries><BuildActionEntry>\(Self.reference("App"))</BuildActionEntry></BuildActionEntries></BuildAction>
          <TestAction><Testables>
            <TestableReference skipped="NO">\(Self.reference("AppTests"))</TestableReference>
            <TestableReference skipped="YES">\(Self.reference("SlowTests"))</TestableReference>
          </Testables></TestAction>
          <LaunchAction><BuildableProductRunnable>\(Self.reference("App"))</BuildableProductRunnable></LaunchAction>
          <ProfileAction><BuildableProductRunnable>\(Self.reference("Other"))</BuildableProductRunnable></ProfileAction>
        </Scheme>
        """.utf8)
    }

    func testASchemeSaysWhatItBuildsRunsAndTests() {
        let scheme = IDEXcodeScheme.parse(sampleScheme, name: "Development")
        XCTAssertEqual(scheme, IDEXcodeScheme(name: "Development", builds: ["App"], runs: "App", tests: ["AppTests"]))
    }

    func testTheSchemeThatRunsATargetIsChosenOverOneNamedLikeAnother() {
        let files = [IDEXcodeScheme.parse(sampleScheme, name: "Development")]
        let listed = ["Alpha", "Development", "Tool"]
        XCTAssertEqual(IDEXcodeScheme.forProgram("App", picked: nil, listed: listed, files: files), "Development")
        XCTAssertEqual(IDEXcodeScheme.forProgram("Tool", picked: nil, listed: listed, files: files), "Tool")
        XCTAssertEqual(IDEXcodeScheme.forProgram("App", picked: "Alpha", listed: listed, files: files), "Alpha",
                       "a scheme with no file is taken at its word")
        XCTAssertEqual(IDEXcodeScheme.forProgram("Tool", picked: "Development", listed: listed, files: files), "Tool",
                       "a pick that does not build the target gives way")
        XCTAssertEqual(IDEXcodeScheme.forProgram("App", picked: "Deleted", listed: listed, files: files), "Development")
        XCTAssertEqual(IDEXcodeScheme.forTests(of: ["AppTests"], picked: nil, listed: listed, files: files), "Development")
    }

    func testAWorkspaceBringsTheProjectsInItsSubfoldersAndTheirSchemes() throws {
        let root = try makeWorkspace()
        let model = try IDEXcodeProjectModel.load(root: root)
        XCTAssertEqual(model.workspaceURL?.lastPathComponent, "All.xcworkspace")
        XCTAssertEqual(model.name, "All")
        XCTAssertEqual(model.projectURL.lastPathComponent, "RunApp.xcodeproj")
        XCTAssertEqual(IDEXcodeProjectModel.findProject(in: root)?.lastPathComponent, "RunApp.xcodeproj")
        XCTAssertFalse(model.targets.isEmpty)
        XCTAssertEqual(model.schemes.map(\.name), ["Development"])
        XCTAssertTrue(model.definitionFiles.contains(root.appendingPathComponent("All.xcworkspace/contents.xcworkspacedata")))
    }

    func testBuildOfAWorkspaceCoversEverySavedSchemeUnlessOneIsPicked() async throws {
        let root = try makeWorkspace()
        let schemes = root.appendingPathComponent("All.xcworkspace/xcshareddata/xcschemes")
        try sampleScheme.write(to: schemes.appendingPathComponent("Tested.xcscheme"))
        let store = ProjectTrustStore(storeURL: directory.appendingPathComponent("trust.json"))
        let xcode = IDEXcodeProjectSystem(status: IDEProjectStatus(), trustStore: store)
        let suite = "umbra-xcworkspace-build-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            xcode.stop()
        }
        xcode.defaults = defaults
        xcode.projectDidChange(root: root)
        let loaded = ContinuousClock.now + .seconds(20)
        while xcode.model == nil, ContinuousClock.now < loaded { try await Task.sleep(for: .milliseconds(50)) }

        func built(_ task: String) -> [String] {
            xcode.invocations(forTask: task).map { "\($0.arguments[3]) \($0.arguments.last ?? "")" }
        }
        XCTAssertEqual(built("build"), ["Development build", "Tested build-for-testing"])
        XCTAssertEqual(built("clean"), ["Development clean", "Tested clean"])
        defaults.set([root.standardizedFileURL.path: "Tested"], forKey: IDEXcodeRunProvider.schemesKey)
        XCTAssertEqual(built("build"), ["Tested build-for-testing"])
    }

    /// A workspace with the project in a subfolder, built and run by a real `xcodebuild`.
    func testRunBuildsThroughAWorkspaceAndRemembersTheScheme() async throws {
        guard ProcessInfo.processInfo.environment["UMBRA_XCODEBUILD"] == "1" else {
            throw XCTSkip("Set UMBRA_XCODEBUILD=1 to build with xcodebuild")
        }
        IDEWorkspace.isSessionPersistenceEnabled = false
        defer { IDEWorkspace.isSessionPersistenceEnabled = true }
        let root = try makeWorkspace()
        let store = ProjectTrustStore(storeURL: directory.appendingPathComponent("trust.json"))
        store.setTrusted(true, for: root)
        let xcode = IDEXcodeProjectSystem(status: IDEProjectStatus(), trustStore: store)
        xcode.projectDidChange(root: root)
        let workspace = IDEWorkspace()
        let suite = "umbra-xcworkspace-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: IDEXcodeRunProvider.cacheFolder(for: root))
            xcode.stop()
            workspace.teardown()
        }
        let deadline = ContinuousClock.now + .seconds(20)
        while xcode.model == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        let provider = IDEXcodeRunProvider(xcode: xcode, workspace: workspace, defaults: defaults)
        let listed = await provider.schemes()
        XCTAssertTrue(listed.contains("Development"), "\(listed)")
        let target = try XCTUnwrap(provider.programNames.first)
        let scheme = await provider.programScheme(for: target)
        XCTAssertEqual(scheme, "Development")

        provider.selectedScheme = "Development"
        XCTAssertEqual(
            IDEXcodeRunProvider(xcode: xcode, workspace: workspace, defaults: defaults).selectedScheme, "Development")

        provider.runProgram(named: target, mode: .run)
        let end = ContinuousClock.now + .seconds(240)
        while workspace.runs.sessions.first.map({ !$0.isActive }) != true, ContinuousClock.now < end {
            try await Task.sleep(for: .milliseconds(100))
        }
        let session = try XCTUnwrap(workspace.runs.sessions.first, "the build started no program")
        XCTAssertTrue(session.log.plainText.contains("Hello"), session.log.plainText)
    }

    /// The command line template moved into `Apps/`, a workspace over it and one shared scheme.
    private func makeWorkspace() throws -> URL {
        let root = directory.appendingPathComponent("repo", isDirectory: true)
        let apps = root.appendingPathComponent("Apps", isDirectory: true)
        try FileManager.default.createDirectory(at: apps, withIntermediateDirectories: true)
        let template = try XCTUnwrap(IDEProjectTemplates.template(id: "swift.xcode.command-line-tool"))
        let app = try IDEProjectWriter.create(
            template, options: IDENewProjectOptions(name: "RunApp", parentDirectory: apps))
        let workspace = root.appendingPathComponent("All.xcworkspace", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        try """
        <?xml version="1.0" encoding="UTF-8"?>
        <Workspace version="1.0"><FileRef location="group:Apps/RunApp/RunApp.xcodeproj"></FileRef></Workspace>
        """.write(to: IDEXcodeWorkspace.definitionFile(workspace), atomically: true, encoding: .utf8)

        // Xcode 27's project format identifies a target by its name.
        let project = app.appendingPathComponent("RunApp.xcodeproj")
        let name = try XCTUnwrap(IDEXcodeProjectModel.load(projectURL: project).targets.first {
            $0.kind == .commandLineTool
        }?.name)
        let reference = """
        <BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="\(name)" BuildableName="\(name)" \
        BlueprintName="\(name)" ReferencedContainer="container:Apps/RunApp/RunApp.xcodeproj"></BuildableReference>
        """
        let schemes = workspace.appendingPathComponent("xcshareddata/xcschemes", isDirectory: true)
        try FileManager.default.createDirectory(at: schemes, withIntermediateDirectories: true)
        try """
        <?xml version="1.0" encoding="UTF-8"?>
        <Scheme version="1.7">
          <BuildAction><BuildActionEntries><BuildActionEntry buildForRunning="YES">\(reference)</BuildActionEntry></BuildActionEntries></BuildAction>
          <LaunchAction buildConfiguration="Debug"><BuildableProductRunnable>\(reference)</BuildableProductRunnable></LaunchAction>
        </Scheme>
        """.write(to: schemes.appendingPathComponent("Development.xcscheme"), atomically: true, encoding: .utf8)
        return root
    }
}
