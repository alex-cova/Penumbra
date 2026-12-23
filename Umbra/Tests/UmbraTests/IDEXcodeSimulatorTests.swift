import Foundation
import JavaIntelligence
import SubprocessKit
import SwiftIntelligence
import XCTest
@testable import Umbra

/// Running an iOS app of an Xcode project in the Simulator. The last tests need Xcode and a
/// simulator runtime (`UMBRA_XCODE_SIMULATOR=1`); they use the device the preview uses.
@MainActor
final class IDEXcodeSimulatorTests: XCTestCase {
    private func settings(_ values: String) -> Data {
        Data("""
        warning: something [1:2]
        [{"action":"build","target":"App","buildSettings":{\(values)}}]
        """.utf8)
    }

    func testAnIOSOnlyTargetRunsInTheSimulator() {
        let ios = settings(#""SUPPORTED_PLATFORMS":"iphoneos iphonesimulator","IPHONEOS_DEPLOYMENT_TARGET":"26.0""#)
        XCTAssertEqual(XcodeTestCommand.platform(from: ios, target: "App"), .iOSSimulator(minimum: "26.0"))
        let both = settings(#""SUPPORTED_PLATFORMS":"iphoneos iphonesimulator macosx""#)
        XCTAssertEqual(XcodeTestCommand.platform(from: both, target: "App"), .mac)
        XCTAssertEqual(XcodeTestCommand.platform(from: Data(), target: "App"), .mac)
    }

    func testReadsTheProcessAndPrefixesTheEnvironment() {
        XCTAssertEqual(IDEXcodeRunProvider.processID(fromLaunch: "com.example.App: 4211\n"), 4211)
        XCTAssertNil(IDEXcodeRunProvider.processID(fromLaunch: "An error was encountered"))
        XCTAssertEqual(IDEXcodeRunProvider.simulatorEnvironment(["A": "1"]), ["SIMCTL_CHILD_A": "1"])
    }

    func testRunAndTestAnIOSApp() async throws {
        guard ProcessInfo.processInfo.environment["UMBRA_XCODE_SIMULATOR"] == "1" else {
            throw XCTSkip("Set UMBRA_XCODE_SIMULATOR=1 to build and run in the Simulator")
        }
        IDEWorkspace.isSessionPersistenceEnabled = false
        defer { IDEWorkspace.isSessionPersistenceEnabled = true }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("umbra-ios-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = try makeApp(in: directory)

        let store = ProjectTrustStore(storeURL: directory.appendingPathComponent("trust.json"))
        store.setTrusted(true, for: root)
        let xcode = IDEXcodeProjectSystem(status: IDEProjectStatus(), trustStore: store)
        xcode.projectDidChange(root: root)
        let workspace = IDEWorkspace()
        let suite = "umbra-ios-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let provider = IDEXcodeRunProvider(xcode: xcode, workspace: workspace, defaults: defaults)
        provider.showsSimulatorWindow = false
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: IDEXcodeRunProvider.cacheFolder(for: root))
            xcode.stop()
            workspace.teardown()
        }
        func wait(_ seconds: Double, _ done: () -> Bool) async throws {
            let end = ContinuousClock.now + .seconds(seconds)
            while !done(), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(200)) }
        }
        try await wait(30) { xcode.model != nil }
        let target = try XCTUnwrap(provider.programNames.first)

        provider.runProgram(named: target, mode: .run)
        try await wait(600) { workspace.runs.sessions.first?.log.plainText.contains("Hello from iOS") == true }
        let session = try XCTUnwrap(workspace.runs.sessions.first, "nothing was started")
        XCTAssertTrue(session.log.plainText.contains("Hello from iOS"), session.log.plainText)
        session.stop()
        try await wait(60) { !session.isActive }
        XCTAssertFalse(session.isActive)

        // The tests, on the same simulator.
        provider.runTests(title: "all", filters: ["PhoneAppTests"])
        try await wait(30) { workspace.testResults.isRunning }
        try await wait(600) { !workspace.testResults.isRunning }
        XCTAssertEqual(workspace.testResults.failedCount, 0, workspace.testResults.summaryMessage ?? "")
        XCTAssertGreaterThan(workspace.testResults.passedCount, 0, workspace.testResults.summaryMessage ?? "")

        // Debug: the app is launched stopped, attached to, and reaches a breakpoint in `init`.
        let source = root.appendingPathComponent("PhoneApp/PhoneAppApp.swift")
        try await wait(30) { !xcode.isRunningTasks }
        workspace.debugger.toggleBreakpoint(atLine: 6, file: source)
        provider.runProgram(named: target, mode: .debug)
        var stopped: URL?
        try await wait(600) {
            switch workspace.debugger.dap.state {
            case .stopped(let file, _, _): stopped = file; return true
            case .failed: return true
            default: return false
            }
        }
        XCTAssertEqual(stopped?.lastPathComponent, "PhoneAppApp.swift", "\(workspace.debugger.dap.state)")
        workspace.debugger.dap.stop()
        workspace.debugger.removeAllBreakpoints()
        // Stop terminates the app it started.
        try await Task.sleep(for: .seconds(3))
        // Leave the device as it was found.
        let device = try await provider.simulatorDevice(minimum: "26.0") { _ in }
        let bundle = IDENewProjectOptions(name: "PhoneApp", parentDirectory: directory).bundleIdentifier
        var uninstall = SubprocessRequest(
            executable: "/usr/bin/xcrun", arguments: ["simctl", "uninstall", device.device.udid, bundle])
        uninstall.timeout = .seconds(60)
        _ = try await SubprocessRunner.run(uninstall)
        IDESimulatorService.shared.shutdownBootedByUsBlocking()
    }

    /// The macOS app template, retargeted to iOS, with an app that says hello.
    private func makeApp(in directory: URL) throws -> URL {
        let template = try XCTUnwrap(IDEProjectTemplates.template(id: "swift.xcode.macos-app"))
        let root = try IDEProjectWriter.create(
            template, options: IDENewProjectOptions(name: "PhoneApp", parentDirectory: directory))
        let project = root.appendingPathComponent("PhoneApp.xcodeproj/project.xcproj")
        var text = try String(contentsOf: project, encoding: .utf8)
        text = text.replacingOccurrences(of: "macosx", with: "iphoneos")
        text = text.replacingOccurrences(
            of: #"MACOSX_DEPLOYMENT_TARGET(["']?\s*:\s*)["'][0-9.]+["']"#, with: "IPHONEOS_DEPLOYMENT_TARGET$1\"26.0\"",
            options: .regularExpression)
        try text.write(to: project, atomically: true, encoding: .utf8)
        try """
        import SwiftUI

        @main
        struct PhoneAppApp: App {
            init() {
                print("Hello from iOS")
                fflush(stdout)
            }
            var body: some Scene { WindowGroup { ContentView() } }
        }
        """.write(to: root.appendingPathComponent("PhoneApp/PhoneAppApp.swift"), atomically: true, encoding: .utf8)
        return root
    }
}
