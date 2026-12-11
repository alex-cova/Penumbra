import AppKit
import EditorIntelligence
import Foundation
import SwiftIntelligence
import XCTest
@testable import Umbra

/// The iOS Simulator side of SwiftUI previews (`docs/SWIFTUI_PREVIEW_PLAN.md` §9): `simctl`'s JSON
/// and the choices made from it, the service over a scripted `simctl`, the host bundle, how the
/// session routes an iOS target, and, with `UMBRA_PREVIEW_INTEGRATION=1`, a real simulator.
@MainActor
final class IDESimulatorServiceTests: XCTestCase, @unchecked Sendable {
    private var directory: URL!

    private static let settingsKeys = [
        IDESwiftUIPreviewSettings.idleMinutesKey, IDESwiftUIPreviewSettings.startsSimulatorWithBuildKey,
        IDESwiftUIPreviewSettings.offersPhonesKey, IDESwiftUIPreviewSettings.offersTabletsKey,
        IDESwiftUIPreviewSettings.lastBootSecondsKey
    ]

    override func setUpWithError() throws {
        try MainActor.assumeIsolated {
            // Settings of the machine the tests run on must not decide what they assert.
            Self.settingsKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
            IDEWorkspace.isSessionPersistenceEnabled = false
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("umbra-simulator-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }

    override func tearDown() {
        MainActor.assumeIsolated {
            Self.settingsKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
            IDEWorkspace.isSessionPersistenceEnabled = true
            if let directory { try? FileManager.default.removeItem(at: directory) }
        }
    }

    // MARK: Fakes

    private final class HostProcess: IDESwiftUIPreviewHostProcess, @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var terminations: Int { lock.withLock { count } }
        func terminate() { lock.withLock { count += 1 } }
    }

    /// Answers each command by a closure and remembers what was asked.
    private final class ScriptedRunner: IDESwiftUIPreviewProcessRunning, @unchecked Sendable {
        typealias Answer = @Sendable (_ executable: String, _ arguments: [String]) -> (status: Int32, output: String)
        private let lock = NSLock()
        private var calls: [[String]] = []
        private var started: [[String]] = []
        let answer: Answer
        let launched = HostProcess()

        init(_ answer: @escaping Answer) { self.answer = answer }

        var commands: [[String]] { lock.withLock { calls } }
        var launches: [[String]] { lock.withLock { started } }

        func run(
            executable: String, arguments: [String], workingDirectory: URL?,
            onOutput: @escaping @Sendable (String) -> Void
        ) async -> IDESwiftUIPreviewRunResult {
            lock.withLock { calls.append(arguments) }
            let result = answer(executable, arguments)
            onOutput(result.output)
            return IDESwiftUIPreviewRunResult(status: result.status, output: result.output, cancelled: false)
        }

        func startHost(
            executable: String, arguments: [String], workingDirectory: URL?,
            onOutput: @escaping @Sendable (String) -> Void
        ) throws -> any IDESwiftUIPreviewHostProcess {
            lock.withLock { started.append(arguments) }
            return launched
        }
    }

    private actor FakeSimulator: IDESimulatorControlling {
        var requests: [IDESimulatorRequest] = []
        var minimums: [String?] { requests.map(\.minimumVersion) }
        var booted: [String] = []
        var installed: [String] = []
        var failure: Error?
        let target: IDESimulatorTarget

        init(target: IDESimulatorTarget? = nil, failure: Error? = nil) {
            self.target = target ?? IDESimulatorTarget(
                device: IDESimulatorDevice(
                    udid: "UDID-1", name: "Umbra Preview - iPhone 17", runtimeIdentifier: "rt",
                    deviceTypeIdentifier: "dt", isBooted: false
                ),
                runtime: IDESimulatorRuntime(
                    identifier: "rt", name: "iOS 27.0", version: "27.0",
                    deviceTypes: [
                        .init(identifier: "dt", name: "iPhone 17", productFamily: "iPhone"),
                        .init(identifier: "dt-ipad", name: "iPad Air", productFamily: "iPad"),
                        .init(identifier: "dt-watch", name: "Not a phone", productFamily: "Watch")
                    ]
                ),
                sdkPath: "/Xcode/iPhoneSimulator27.0.sdk"
            )
            self.failure = failure
        }

        func prepare(_ request: IDESimulatorRequest) async throws -> IDESimulatorTarget {
            requests.append(request)
            if let failure { throw failure }
            return target
        }

        func boot(_ target: IDESimulatorTarget) async throws { booted.append(target.device.udid) }
        func install(bundlePath: String, on target: IDESimulatorTarget) async throws { installed.append(bundlePath) }

        nonisolated func launch(
            bundleIdentifier: String, arguments: [String], on target: IDESimulatorTarget,
            onOutput: @escaping @Sendable (String) -> Void
        ) throws -> any IDESwiftUIPreviewHostProcess { HostProcess() }
    }

    // MARK: simctl's JSON

    private let runtimesJSON = """
    {"runtimes":[
      {"isAvailable":true,"version":"26.5","identifier":"com.apple.CoreSimulator.SimRuntime.iOS-26-5","platform":"iOS","name":"iOS 26.5",
       "supportedDeviceTypes":[
         {"name":"iPhone 16","identifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-16","productFamily":"iPhone"},
         {"name":"iPad Pro 13-inch","identifier":"com.apple.CoreSimulator.SimDeviceType.iPad-Pro-13","productFamily":"iPad"}]},
      {"isAvailable":true,"version":"27.0","identifier":"com.apple.CoreSimulator.SimRuntime.iOS-27-0","platform":"iOS","name":"iOS 27.0",
       "supportedDeviceTypes":[
         {"name":"iPad Air","identifier":"com.apple.CoreSimulator.SimDeviceType.iPad-Air","productFamily":"iPad"},
         {"name":"iPhone 17 Pro","identifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro","productFamily":"iPhone"},
         {"name":"iPhone 17","identifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-17","productFamily":"iPhone"},
         {"name":"iPhone 18 Pro","identifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro","productFamily":"iPhone"}]},
      {"isAvailable":true,"version":"11.0","identifier":"com.apple.CoreSimulator.SimRuntime.watchOS-11-0","platform":"watchOS","name":"watchOS 11.0","supportedDeviceTypes":[]},
      {"isAvailable":false,"version":"28.0","identifier":"com.apple.CoreSimulator.SimRuntime.iOS-28-0","platform":"iOS","name":"iOS 28.0","supportedDeviceTypes":[]}
    ]}
    """

    func testOnlyAvailableIOSRuntimesAreListedNewestFirst() throws {
        let runtimes = try XCTUnwrap(IDESimulatorCatalog.runtimes(fromJSON: runtimesJSON))
        XCTAssertEqual(runtimes.map(\.version), ["27.0", "26.5"])
        XCTAssertEqual(runtimes[0].deviceTypes.count, 4)
        XCTAssertNil(IDESimulatorCatalog.runtimes(fromJSON: "not json"))
    }

    func testJSONSurroundedByWarningsIsStillRead() {
        let noisy = "warning: something\n" + runtimesJSON + "\ntrailing\n"
        XCTAssertEqual(IDESimulatorCatalog.runtimes(fromJSON: noisy)?.count, 2)
    }

    func testTheRuntimeIsTheNewestOneThatMeetsTheProjectsMinimum() throws {
        let runtimes = try XCTUnwrap(IDESimulatorCatalog.runtimes(fromJSON: runtimesJSON))
        XCTAssertEqual(IDESimulatorCatalog.runtime(in: runtimes, atLeast: nil)?.version, "27.0")
        XCTAssertEqual(IDESimulatorCatalog.runtime(in: runtimes, atLeast: "18.0")?.version, "27.0")
        XCTAssertEqual(IDESimulatorCatalog.runtime(in: runtimes, atLeast: "27.0")?.version, "27.0")
        XCTAssertNil(IDESimulatorCatalog.runtime(in: runtimes, atLeast: "27.1"))
        // Numeric, not textual: 26.10 is newer than 26.5.
        XCTAssertEqual(IDESimulatorCatalog.compare("26.10", "26.5"), .orderedDescending)
    }

    func testThePhoneIsTheHighestPlainIPhone() throws {
        let runtimes = try XCTUnwrap(IDESimulatorCatalog.runtimes(fromJSON: runtimesJSON))
        // 17 is the highest plain "iPhone N"; "iPhone 18 Pro" is not plain.
        XCTAssertEqual(IDESimulatorCatalog.defaultDeviceType(in: runtimes[0])?.name, "iPhone 17")
        XCTAssertEqual(IDESimulatorCatalog.defaultDeviceType(in: runtimes[1])?.name, "iPhone 16")
        let onlyPro = IDESimulatorRuntime(
            identifier: "r", name: "iOS", version: "27.0",
            deviceTypes: [.init(identifier: "x", name: "iPhone 18 Pro", productFamily: "iPhone")]
        )
        XCTAssertEqual(IDESimulatorCatalog.defaultDeviceType(in: onlyPro)?.name, "iPhone 18 Pro")
    }

    func testDevicesCarryTheirRuntimeAndState() throws {
        let json = """
        {"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-27-0":[
          {"udid":"A","name":"Umbra Preview - iPhone 17","state":"Booted","isAvailable":true,"deviceTypeIdentifier":"dt"},
          {"udid":"B","name":"Broken","state":"Shutdown","isAvailable":false,"deviceTypeIdentifier":"dt"}]}}
        """
        let devices = try XCTUnwrap(IDESimulatorCatalog.devices(fromJSON: json))
        XCTAssertEqual(devices.count, 1)
        XCTAssertEqual(devices[0].udid, "A")
        XCTAssertTrue(devices[0].isBooted)
        XCTAssertEqual(devices[0].runtimeIdentifier, "com.apple.CoreSimulator.SimRuntime.iOS-27-0")
    }

    // MARK: The service

    private func simctlRunner(devicesJSON: String = #"{"devices":{}}"#, createOutput: String = "NEW-UDID\n") -> ScriptedRunner {
        let runtimes = runtimesJSON
        return ScriptedRunner { _, arguments in
            if arguments == ["simctl", "list", "-j", "runtimes"] { return (0, runtimes) }
            if arguments == ["simctl", "list", "-j", "devices"] { return (0, devicesJSON) }
            if arguments.first == "--sdk" { return (0, "/Xcode/iPhoneSimulator27.0.sdk\n") }
            if arguments.starts(with: ["simctl", "create"]) { return (0, createOutput) }
            return (0, "")
        }
    }

    func testAMissingDeviceIsCreatedOnTheNewestRuntime() async throws {
        let runner = simctlRunner()
        let service = IDESimulatorService(runner: runner)
        let target = try await service.prepare(IDESimulatorRequest(minimumVersion: "18.0"))
        XCTAssertEqual(target.device.udid, "NEW-UDID")
        XCTAssertEqual(target.device.name, "Umbra Preview - iPhone 17")
        XCTAssertEqual(target.runtime.version, "27.0")
        XCTAssertEqual(target.sdkPath, "/Xcode/iPhoneSimulator27.0.sdk")
        let create = try XCTUnwrap(runner.commands.first { $0.starts(with: ["simctl", "create"]) })
        XCTAssertEqual(create, [
            "simctl", "create", "Umbra Preview - iPhone 17",
            "com.apple.CoreSimulator.SimDeviceType.iPhone-17", "com.apple.CoreSimulator.SimRuntime.iOS-27-0"
        ])
    }

    func testTheDeviceItCreatedIsFoundAgainAndNeverTheUsers() async throws {
        let devices = """
        {"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-27-0":[
          {"udid":"MINE","name":"iPhone 17","state":"Booted","isAvailable":true,"deviceTypeIdentifier":"dt"},
          {"udid":"OURS","name":"Umbra Preview - iPhone 17","state":"Shutdown","isAvailable":true,"deviceTypeIdentifier":"dt"}]}}
        """
        let runner = simctlRunner(devicesJSON: devices)
        let target = try await IDESimulatorService(runner: runner).prepare(IDESimulatorRequest())
        XCTAssertEqual(target.device.udid, "OURS")
        XCTAssertFalse(runner.commands.contains { $0.starts(with: ["simctl", "create"]) })
    }

    func testNoRuntimeForTheMinimumSaysHowToGetOne() async {
        let service = IDESimulatorService(runner: simctlRunner())
        do {
            _ = try await service.prepare(IDESimulatorRequest(minimumVersion: "30.0"))
            XCTFail("expected an error")
        } catch let error as IDESimulatorError {
            XCTAssertEqual(error, .noRuntime(minimum: "30.0"))
            let text = error.localizedDescription
            XCTAssertTrue(text.contains("iOS 30.0") && text.contains("Components"), text)
        } catch {
            XCTFail("\(error)")
        }
    }

    func testABootThatFindsTheDeviceRunningIsNotAnErrorAndNotOursToStop() async throws {
        let runner = ScriptedRunner { _, arguments in
            if arguments.starts(with: ["simctl", "boot"]) {
                return (149, "An error was encountered processing the command (domain=com.apple.CoreSimulator.SimError, code=405):\nUnable to boot device in current state: Booted\n")
            }
            return (0, "")
        }
        let service = IDESimulatorService(runner: runner)
        let target = try await FakeSimulator().target
        try await service.boot(target)
        await service.shutdownIfBootedByUs(target)
        XCTAssertFalse(runner.commands.contains { $0.starts(with: ["simctl", "shutdown"]) }, "a device it did not boot stays running")
    }

    func testADeviceItBootedIsShutDownOnRequest() async throws {
        let runner = ScriptedRunner { _, _ in (0, "") }
        let service = IDESimulatorService(runner: runner)
        let target = try await FakeSimulator().target
        try await service.boot(target)
        await service.shutdownIfBootedByUs(target)
        XCTAssertTrue(runner.commands.contains(["simctl", "shutdown", "UDID-1"]))
        XCTAssertTrue(runner.commands.contains(["simctl", "bootstatus", "UDID-1"]), "it waits until the device is ready")
    }

    func testABootTurnsOnTheAccessibilityPreferenceBeforeAnAppCanLaunch() async throws {
        let runner = ScriptedRunner { _, _ in (0, "") }
        let target = try await FakeSimulator().target
        try await IDESimulatorService(runner: runner).boot(target)
        let write = ["simctl", "spawn", "UDID-1", "defaults", "write", "com.apple.Accessibility",
                     "ApplicationAccessibilityEnabled", "-bool", "true"]
        let commands = runner.commands
        let status = try XCTUnwrap(commands.firstIndex(of: ["simctl", "bootstatus", "UDID-1"]))
        let preference = try XCTUnwrap(commands.firstIndex(of: write), "SwiftUI publishes its tree only to an app launched with it on")
        XCTAssertLessThan(status, preference, "set on a device that is up, and before the host is launched on it")
        // A booted device is written again: the app that launches next reads it at launch.
        try await IDESimulatorService(runner: runner).boot(target)
        XCTAssertEqual(runner.commands.filter { $0 == write }.count, 2)
    }

    func testAFailedPreferenceWriteCostsInputNotTheBoot() async throws {
        let runner = ScriptedRunner { _, arguments in
            arguments.starts(with: ["simctl", "spawn"]) ? (1, "spawn failed\n") : (0, "")
        }
        let target = try await FakeSimulator().target
        try await IDESimulatorService(runner: runner).boot(target)
    }

    // MARK: Lifecycle (docs/SWIFTUI_PREVIEW_IOS_PLAN.md S5a)

    private func shutdowns(_ runner: ScriptedRunner) -> Int {
        runner.commands.filter { $0.starts(with: ["simctl", "shutdown"]) }.count
    }

    func testTwoSessionsOfOneProjectShareNoFileSocketOrIdentifier() {
        let project = URL(fileURLWithPath: "/cache/abcdef0123456789", isDirectory: true)
        let one = IDESwiftUIPreviewSession.workDirectory(in: project, platform: .iOSSimulator, identity: "1111aaaa")
        let two = IDESwiftUIPreviewSession.workDirectory(in: project, platform: .iOSSimulator, identity: "2222bbbb")
        XCTAssertNotEqual(one, two)
        XCTAssertEqual(one.deletingLastPathComponent(), project, "beside the project's shared scratch path")
        XCTAssertNotEqual(
            IDESwiftUIPreviewSession.workDirectory(in: project, platform: .macOS, identity: "1111aaaa"),
            IDESwiftUIPreviewSession.workDirectory(in: project, platform: .iOSSimulator, identity: "1111aaaa")
        )
        // Generations start at 0 in every session: the socket must differ for the same generation.
        XCTAssertNotEqual(
            IDESwiftUIPreviewSession.socketPath(for: project, identity: "1111aaaa", generation: 1),
            IDESwiftUIPreviewSession.socketPath(for: project, identity: "2222bbbb", generation: 1)
        )
        XCTAssertEqual(
            IDESwiftUIPreviewSession.socketPath(for: project, identity: "1111aaaa", generation: 1),
            IDESwiftUIPreviewSession.socketPath(for: project, identity: "1111aaaa", generation: 1)
        )
        // `simctl launch --terminate-running-process` ends the app with that identifier: they differ.
        let first = SwiftPreviewBuildPlan.hostBundleIdentifier(workDirectory: one.path)
        let second = SwiftPreviewBuildPlan.hostBundleIdentifier(workDirectory: two.path)
        XCTAssertNotEqual(first, second)
        XCTAssertTrue(first.hasPrefix(SwiftPreviewBuildPlan.hostBundleIdentifierPrefix))
        // A short path: a socket's sun_path holds about a hundred bytes.
        XCTAssertLessThan(IDESwiftUIPreviewSession.socketPath(for: project, identity: "1111aaaa", generation: 99).utf8.count, 100)
    }

    func testOnlyUntouchedWorkDirectoriesOfNobodyAreRemoved() throws {
        let fm = FileManager.default
        let now = Date()
        func make(_ name: String, age: TimeInterval) throws {
            let url = directory.appendingPathComponent(name)
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
            try fm.setAttributes([.modificationDate: now.addingTimeInterval(-age)], ofItemAtPath: url.path)
        }
        let day: TimeInterval = 24 * 60 * 60
        try make("work-oldold01", age: 5 * day)
        try make("work-ios-oldold01", age: 5 * day)
        try make("work", age: 5 * day) // the layout before sessions had identities
        try make("work-ios", age: 5 * day)
        try make("work-fresh001", age: 60)
        try make("work-ios-mine0001", age: 5 * day) // a session's own, however old it looks
        try make("scratch", age: 30 * day) // the shared build is never this function's
        try make("notes", age: 30 * day)

        let removed = IDESwiftUIPreviewSession.pruneWorkDirectories(
            in: directory, keeping: [directory.appendingPathComponent("work-ios-mine0001").path],
            olderThan: 2 * day, now: now
        )
        XCTAssertEqual(Set(removed), ["work-oldold01", "work-ios-oldold01", "work", "work-ios"])
        for kept in ["work-fresh001", "work-ios-mine0001", "scratch", "notes"] {
            XCTAssertTrue(fm.fileExists(atPath: directory.appendingPathComponent(kept).path), kept)
        }
    }

    func testBuildsOfOneScratchPathTakeTurnsAndOthersRunTogether() async {
        let gate = IDESwiftUIPreviewBuildGate()
        await gate.acquire("scratch-a")
        let order = OrderLog()
        let waiter = Task {
            await gate.acquire("scratch-a")
            await order.add("second")
            gate.release("scratch-a")
        }
        // Another project's build is not held up.
        await gate.acquire("scratch-b")
        gate.release("scratch-b")
        try? await Task.sleep(for: .milliseconds(80))
        let beforeRelease = await order.values
        XCTAssertEqual(beforeRelease, [], "the second build waits for the first")
        await order.add("first")
        gate.release("scratch-a")
        await waiter.value
        let all = await order.values
        XCTAssertEqual(all, ["first", "second"])
        XCTAssertFalse(gate.isHeld("scratch-a"))
    }

    private actor OrderLog {
        var values: [String] = []
        func add(_ value: String) { values.append(value) }
    }

    func testADeviceInUseIsKeptAndAnIdleOneItBootedIsShutDown() async throws {
        let runner = ScriptedRunner { _, _ in (0, "") }
        let service = IDESimulatorService(runner: runner, idleInterval: .milliseconds(120))
        let target = try await FakeSimulator().target
        try await service.boot(target)
        await service.lease(target)
        await service.lease(target) // a second window on the same device
        await service.release(target)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(shutdowns(runner), 0, "another session still uses it")
        let leases = await service.leaseCount(target)
        XCTAssertEqual(leases, 1)

        await service.release(target)
        let pending = await service.hasPendingIdleShutdown(target)
        XCTAssertTrue(pending)
        let ended = await waitUntil { self.shutdowns(runner) == 1 }
        XCTAssertTrue(ended, "no preview open for the idle time: the device Umbra booted goes down")
        XCTAssertTrue(runner.commands.contains(["simctl", "shutdown", "UDID-1"]))
    }

    func testAPreviewThatComesBackInTimeFindsTheDeviceRunning() async throws {
        let runner = ScriptedRunner { _, _ in (0, "") }
        let service = IDESimulatorService(runner: runner, idleInterval: .milliseconds(200))
        let target = try await FakeSimulator().target
        try await service.boot(target)
        await service.lease(target)
        await service.release(target)
        try await Task.sleep(for: .milliseconds(60))
        await service.lease(target) // the panel was reopened
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(shutdowns(runner), 0)
        let pending = await service.hasPendingIdleShutdown(target)
        XCTAssertFalse(pending)
    }

    func testADeviceItDidNotBootIsNotShutDownWhenIdle() async throws {
        let runner = ScriptedRunner { _, arguments in
            arguments.starts(with: ["simctl", "boot"])
                ? (149, "Unable to boot device in current state: Booted\n") : (0, "")
        }
        let service = IDESimulatorService(runner: runner, idleInterval: .milliseconds(60))
        let target = try await FakeSimulator().target
        try await service.boot(target)
        await service.lease(target)
        await service.release(target)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(shutdowns(runner), 0)
    }

    private nonisolated static let listAppsOutput = """
        2026-10-13 10:00:00.000 simctl[1] warning: something
        {
            "com.apple.mobilesafari" = { CFBundleIdentifier = "com.apple.mobilesafari"; };
            "com.umbra.preview.00000000000000aa" = { CFBundleIdentifier = "com.umbra.preview.00000000000000aa"; };
            "com.umbra.preview.00000000000000bb" = { CFBundleIdentifier = "com.umbra.preview.00000000000000bb"; };
            "com.umbra.preview.spike" = { CFBundleIdentifier = "com.umbra.preview.spike"; };
            "com.example.MyApp" = { CFBundleIdentifier = "com.example.MyApp"; };
        }
        """

    func testOnlyPreviewHostsNoWorkDirectoryAccountsForAreStale() {
        let stale = IDESimulatorService.staleHostIdentifiers(
            listAppsOutput: Self.listAppsOutput, keeping: ["com.umbra.preview.00000000000000aa"]
        )
        XCTAssertEqual(stale, ["com.umbra.preview.00000000000000bb", "com.umbra.preview.spike"])
        XCTAssertEqual(IDESimulatorService.staleHostIdentifiers(listAppsOutput: "not a plist", keeping: []), [])
    }

    func testStaleHostsAreUninstalledAndOthersLeftAlone() async throws {
        let runner = ScriptedRunner { _, arguments in
            arguments.starts(with: ["simctl", "listapps"]) ? (0, Self.listAppsOutput) : (0, "")
        }
        let service = IDESimulatorService(runner: runner)
        let target = try await FakeSimulator().target
        await service.removeStaleHosts(on: target, keeping: ["com.umbra.preview.00000000000000aa"])
        let uninstalls = runner.commands.filter { $0.starts(with: ["simctl", "uninstall"]) }
        XCTAssertEqual(uninstalls, [
            ["simctl", "uninstall", "UDID-1", "com.umbra.preview.00000000000000bb"],
            ["simctl", "uninstall", "UDID-1", "com.umbra.preview.spike"]
        ])
    }

    // MARK: S4: packages, resources, Info.plist

    private func value(after flag: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }

    func testWhichPlatformAPackageIsPreviewedOn() {
        typealias Choice = IDESwiftUIPreviewPlatformChoice
        // Both: the Mac, until a device is chosen.
        XCTAssertEqual(Choice.platform(supportsMac: true, supportsIOS: true, preference: nil), .macOS)
        XCTAssertEqual(Choice.platform(supportsMac: true, supportsIOS: true, preference: .mac), .macOS)
        XCTAssertEqual(Choice.platform(supportsMac: true, supportsIOS: true, preference: .simulator), .iOSSimulator)
        // iOS only: the simulator, whatever was chosen.
        XCTAssertEqual(Choice.platform(supportsMac: false, supportsIOS: true, preference: nil), .iOSSimulator)
        XCTAssertEqual(Choice.platform(supportsMac: false, supportsIOS: true, preference: .mac), .iOSSimulator)
        // macOS only, or neither (tvOS…): the Mac, where a failure explains itself.
        XCTAssertEqual(Choice.platform(supportsMac: true, supportsIOS: false, preference: .simulator), .macOS)
        XCTAssertEqual(Choice.platform(supportsMac: false, supportsIOS: false, preference: nil), .macOS)

        let package = IDESwiftUIPreviewPackage(root: URL(fileURLWithPath: "/p"), target: "T", platforms: ["ios": "17.0"])
        XCTAssertTrue(package.supportsIOS)
        XCTAssertFalse(package.supportsMac)
        XCTAssertTrue(IDESwiftUIPreviewPackage(root: URL(fileURLWithPath: "/p"), target: "T").supportsMac, "none declared: every platform")
    }

    func testThePlatformChoiceIsRememberedPerPackage() {
        let key = IDESwiftUIPreviewSettings.platformPreferencesKey
        UserDefaults.standard.removeObject(forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        XCTAssertNil(IDESwiftUIPreviewSettings.platformPreference(forPackageRoot: "/a"))
        IDESwiftUIPreviewSettings.setPlatformPreference(.simulator, forPackageRoot: "/a")
        IDESwiftUIPreviewSettings.setPlatformPreference(.mac, forPackageRoot: "/b")
        XCTAssertEqual(IDESwiftUIPreviewSettings.platformPreference(forPackageRoot: "/a"), .simulator)
        XCTAssertEqual(IDESwiftUIPreviewSettings.platformPreference(forPackageRoot: "/b"), .mac)
        IDESwiftUIPreviewSettings.setPlatformPreference(nil, forPackageRoot: "/a")
        XCTAssertNil(IDESwiftUIPreviewSettings.platformPreference(forPackageRoot: "/a"))
    }

    func testAPackageForIOSOnlyIsBuiltForTheSimulatorWithItsDeclaredMinimum() async throws {
        let runner = ScriptedRunner { _, _ in (1, "/p/Kit/Sources/Kit/Card.swift:2:1: error: stop here\n") }
        let simulator = FakeSimulator()
        let package = IDESwiftUIPreviewPackage(
            root: URL(fileURLWithPath: "/p/Kit"), target: "Kit", buildSystem: .swiftPM, platforms: ["ios": "17.0"]
        )
        let session = makeSession(runner: runner, simulator: simulator, package: package)
        session.refresh()
        let failed = await waitUntil { if case .failed = session.phase { return true } else { return false } }
        XCTAssertTrue(failed, "\(session.phase)")
        XCTAssertTrue(session.isSimulatorPreview)
        XCTAssertFalse(session.canChooseSimulator, "there is no Mac to go back to")
        let minimums = await simulator.minimums
        XCTAssertEqual(minimums, ["17.0"])
        let build = try XCTUnwrap(runner.commands.first)
        XCTAssertEqual(value(after: "--triple", in: build), "arm64-apple-ios27.0-simulator", "the runtime's version, like the host and the thunk")
        XCTAssertEqual(value(after: "--sdk", in: build), "/Xcode/iPhoneSimulator27.0.sdk")
        XCTAssertTrue(build.contains { $0.contains("scratch-ios") }, "its own scratch path")
    }

    func testAPackageForBothIsOnTheMacUntilADeviceIsChosen() async throws {
        let key = IDESwiftUIPreviewSettings.platformPreferencesKey
        UserDefaults.standard.removeObject(forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let package = IDESwiftUIPreviewPackage(
            root: URL(fileURLWithPath: "/p/Kit"), target: "Kit", buildSystem: .swiftPM,
            platforms: ["ios": "17.0", "macos": "14.0"]
        )
        let runner = ScriptedRunner { _, _ in (1, "error: stop here\n") }
        let simulator = FakeSimulator()
        let session = makeSession(runner: runner, simulator: simulator, package: package)
        session.refresh()
        _ = await waitUntil { if case .failed = session.phase { return true } else { return false } }
        XCTAssertFalse(session.isSimulatorPreview)
        XCTAssertTrue(session.canChooseSimulator, "the Device menu has the Mac and the simulator")
        let untouched = await simulator.minimums
        XCTAssertTrue(untouched.isEmpty)
        XCTAssertNil(runner.commands.first.flatMap { $0.firstIndex(of: "--triple") })

        // Choosing the simulator builds for it and is remembered for this package.
        session.choosePlatform(.simulator)
        let moved = await waitUntilAsync { await simulator.minimums == ["17.0"] }
        XCTAssertTrue(moved)
        XCTAssertTrue(session.isSimulatorPreview)
        XCTAssertEqual(IDESwiftUIPreviewSettings.platformPreference(forPackageRoot: "/p/Kit"), .simulator)
        XCTAssertTrue(runner.commands.contains { $0.contains("--triple") })
    }

    func testPackageResourceBundlesAreCopiedIntoTheApp() throws {
        let fm = FileManager.default
        let bin = directory.appendingPathComponent("bin").path
        let app = directory.appendingPathComponent("host/UmbraPreviewHost.app").path
        try fm.createDirectory(atPath: bin + "/Kit_Kit.bundle", withIntermediateDirectories: true)
        try "hello".write(toFile: bin + "/Kit_Kit.bundle/note.txt", atomically: true, encoding: .utf8)
        try fm.createDirectory(atPath: bin + "/Other_Other.bundle", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: bin + "/PackageFrameworks", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: bin + "/Shown.app", withIntermediateDirectories: true)
        try IDESwiftUIPreviewHostBundle.create(at: app, infoPlist: "<plist/>")

        let copied = IDESwiftUIPreviewHostBundle.copyPackageBundles(fromBin: bin, to: app)
        XCTAssertEqual(copied, ["Kit_Kit.bundle", "Other_Other.bundle"], "bundles only: not PackageFrameworks, not the app")
        XCTAssertEqual(try String(contentsOfFile: app + "/Kit_Kit.bundle/note.txt", encoding: .utf8), "hello")
        // A second copy replaces the first.
        try "newer".write(toFile: bin + "/Kit_Kit.bundle/note.txt", atomically: true, encoding: .utf8)
        IDESwiftUIPreviewHostBundle.copyPackageBundles(fromBin: bin, to: app)
        XCTAssertEqual(try String(contentsOfFile: app + "/Kit_Kit.bundle/note.txt", encoding: .utf8), "newer")
    }

    func testTheAppsInfoPlistCarriesWhatItsCodeDependsOn() throws {
        let host = ["CFBundleIdentifier": "com.umbra.preview.x", "UIDeviceFamily": [1, 2], "UILaunchScreen": [String: Any]()] as [String: Any]
        let donor: [String: Any] = [
            "CFBundleIdentifier": "com.example.App", "CFBundleExecutable": "App",
            "UIAppFonts": ["Brand-Regular.otf"], "CFBundleLocalizations": ["en", "de"], "CFBundleDevelopmentRegion": "de",
            "UIUserInterfaceStyle": "Light", "NSCameraUsageDescription": "Scan", "NSAppTransportSecurity": ["NSAllowsArbitraryLoads": true],
            "UIApplicationSceneManifest": ["x": 1], "UIDeviceFamily": [1], "MinimumOSVersion": "17.0"
        ]
        let merged = IDESwiftUIPreviewHostBundle.mergedInfo(host: host, donor: donor)
        for key in ["UIAppFonts", "CFBundleLocalizations", "CFBundleDevelopmentRegion", "UIUserInterfaceStyle",
                    "NSCameraUsageDescription", "NSAppTransportSecurity"] {
            XCTAssertNotNil(merged[key], key)
        }
        XCTAssertEqual(merged["CFBundleIdentifier"] as? String, "com.umbra.preview.x", "the host's identity")
        XCTAssertNil(merged["CFBundleExecutable"])
        XCTAssertNil(merged["UIApplicationSceneManifest"], "the host's scene delegate is what runs")
        XCTAssertEqual(merged["UIDeviceFamily"] as? [Int], [1, 2])
        XCTAssertNil(merged["MinimumOSVersion"])

        // On disk: the bundle's plist gains the keys, the donor's stays as it was.
        let app = directory.appendingPathComponent("host.app").path
        let donorApp = directory.appendingPathComponent("donor.app").path
        try FileManager.default.createDirectory(atPath: donorApp, withIntermediateDirectories: true)
        try IDESwiftUIPreviewHostBundle.create(at: app, infoPlist: "<?xml version=\"1.0\"?><plist version=\"1.0\"><dict><key>CFBundleIdentifier</key><string>com.umbra.preview.x</string></dict></plist>")
        (donor as NSDictionary).write(toFile: donorApp + "/Info.plist", atomically: true)
        let added = IDESwiftUIPreviewHostBundle.mergeInfoPlist(from: donorApp, into: app)
        XCTAssertTrue(added.contains("UIAppFonts") && added.contains("NSCameraUsageDescription"), "\(added)")
        let written = try XCTUnwrap(NSDictionary(contentsOfFile: app + "/Info.plist") as? [String: Any])
        XCTAssertEqual(written["UIAppFonts"] as? [String], ["Brand-Regular.otf"])
        XCTAssertEqual(written["CFBundleIdentifier"] as? String, "com.umbra.preview.x")
    }

    func testAMissingModuleNextToAWorkspaceIsExplained() throws {
        let fm = FileManager.default
        let project = directory.appendingPathComponent("App/App.xcodeproj").path
        try fm.createDirectory(atPath: project, withIntermediateDirectories: true)
        let output = "ContentView.swift:1:8: error: no such module 'Alamofire'"
        // A project alone: the compiler's message is the whole story.
        XCTAssertNil(IDESwiftUIPreviewWorkspaceHint.hint(projectPath: project, output: output))
        try fm.createDirectory(atPath: directory.appendingPathComponent("App/App.xcworkspace").path, withIntermediateDirectories: true)
        let hint = try XCTUnwrap(IDESwiftUIPreviewWorkspaceHint.hint(projectPath: project, output: output))
        XCTAssertTrue(hint.contains("App.xcworkspace") && hint.contains("-target"), hint)
        // Another error is not this one.
        XCTAssertNil(IDESwiftUIPreviewWorkspaceHint.hint(projectPath: project, output: "error: cannot find 'x' in scope"))
        // CocoaPods without the workspace generated yet.
        try fm.removeItem(atPath: directory.appendingPathComponent("App/App.xcworkspace").path)
        try "target 'App' do end".write(toFile: directory.appendingPathComponent("App/Podfile").path, atomically: true, encoding: .utf8)
        XCTAssertTrue(IDESwiftUIPreviewWorkspaceHint.hint(projectPath: project, output: output)?.contains("Podfile") == true)
    }

    // MARK: S5b: settings, failures, the device list

    func testTheSettingsDefaultToTenIdleMinutesAndEverythingOn() {
        XCTAssertEqual(IDESwiftUIPreviewSettings.idleMinutes, 10)
        XCTAssertEqual(IDESwiftUIPreviewSettings.idleInterval, .seconds(600))
        XCTAssertTrue(IDESwiftUIPreviewSettings.startsSimulatorWithBuild)
        XCTAssertTrue(IDESwiftUIPreviewSettings.offers(family: "iPhone"))
        XCTAssertTrue(IDESwiftUIPreviewSettings.offers(family: "iPad"))

        IDESwiftUIPreviewSettings.idleMinutes = 0
        XCTAssertNil(IDESwiftUIPreviewSettings.idleInterval, "0 keeps the host and the device until the panel closes")
        IDESwiftUIPreviewSettings.idleMinutes = 9999
        XCTAssertEqual(IDESwiftUIPreviewSettings.idleMinutes, IDESwiftUIPreviewSettings.idleMinutesRange.upperBound)

        IDESwiftUIPreviewSettings.offersPhones = false
        XCTAssertFalse(IDESwiftUIPreviewSettings.offers(family: "iPhone"), "tablets only")
        IDESwiftUIPreviewSettings.offersTablets = false
        XCTAssertTrue(IDESwiftUIPreviewSettings.offers(family: "iPhone"), "a menu with nothing in it is no choice")
        XCTAssertFalse(IDESwiftUIPreviewSettings.offers(family: "iPad"))
    }

    func testAFailedSimctlIsClassifiedByWhatItPrinted() {
        func classify(_ output: String) -> IDESimulatorError { IDESimulatorError.classify("Listing", output: output) }
        XCTAssertEqual(classify("xcrun: error: unable to find utility \"simctl\", not a developer tool or in PATH"), .xcodeMissing)
        XCTAssertEqual(classify("xcrun: error: invalid active developer path (/Library/Developer/CommandLineTools)"), .xcodeMissing)
        XCTAssertEqual(
            classify("Error Domain=NSPOSIXErrorDomain Code=28 \"No space left on device\""), .diskFull("Listing")
        )
        XCTAssertEqual(
            classify("CoreSimulatorService connection became invalid. Simulator services will no longer be available."),
            .serviceUnavailable("Listing")
        )
        // An ordinary refusal keeps its output.
        XCTAssertEqual(
            classify("Unable to boot device in current state: Booted"),
            .commandFailed("Listing", output: "Unable to boot device in current state: Booted")
        )
        // The domain name of simctl's own errors is not a service failure.
        XCTAssertFalse(IDESimulatorError.isServiceFailure("domain=com.apple.CoreSimulator.SimError, code=405"))
    }

    func testEachFailureSaysWhatToDoAndOffersWhatThePanelCan() {
        XCTAssertEqual(IDESimulatorError.noRuntime(minimum: nil).remedy, .installRuntime)
        XCTAssertEqual(IDESimulatorError.xcodeMissing.remedy, .installXcode)
        XCTAssertNil(IDESimulatorError.diskFull("x").remedy)
        let missing = IDESimulatorError.xcodeMissing.localizedDescription
        XCTAssertTrue(missing.contains("Command Line Tools") && missing.contains("xcode-select"), missing)
        let full = IDESimulatorError.diskFull("Creating the simulator device").localizedDescription
        XCTAssertTrue(full.contains("disk space") && full.contains("Settings"), full)
        XCTAssertTrue(IDESimulatorError.serviceUnavailable("Booting").localizedDescription.contains("restarts"))
    }

    func testOnlyTheCommandLineToolsMeansNoSimulatorAndNothingElseRuns() async {
        let runner = ScriptedRunner { _, _ in
            (72, "xcrun: error: unable to find utility \"simctl\", not a developer tool or in PATH\n")
        }
        do {
            _ = try await IDESimulatorService(runner: runner, serviceRetryDelay: .milliseconds(1)).prepare(IDESimulatorRequest())
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? IDESimulatorError, .xcodeMissing)
        }
        XCTAssertEqual(runner.commands.count, 1, "one question, one answer")
    }

    func testADiskThatIsFullWhenTheDeviceIsCreatedSaysSo() async {
        let runtimes = runtimesJSON
        let runner = ScriptedRunner { _, arguments in
            if arguments == ["simctl", "list", "-j", "runtimes"] { return (0, runtimes) }
            if arguments == ["simctl", "list", "-j", "devices"] { return (0, #"{"devices":{}}"#) }
            if arguments.first == "--sdk" { return (0, "/Xcode/iPhoneSimulator27.0.sdk\n") }
            if arguments.starts(with: ["simctl", "create"]) {
                return (1, "An error was encountered processing the command: Error Domain=NSPOSIXErrorDomain Code=28 \"No space left on device\"\n")
            }
            return (0, "")
        }
        do {
            _ = try await IDESimulatorService(runner: runner).prepare(IDESimulatorRequest())
            XCTFail("expected an error")
        } catch {
            guard case .diskFull(let what)? = error as? IDESimulatorError else { return XCTFail("\(error)") }
            XCTAssertEqual(what, "Creating the simulator device")
        }
    }

    func testAServiceThatRestartedAnswersTheSecondTime() async throws {
        let calls = CallCounter()
        let runtimes = runtimesJSON
        let runner = ScriptedRunner { _, arguments in
            if arguments == ["simctl", "list", "-j", "runtimes"] {
                return calls.next() == 1
                    ? (1, "CoreSimulatorService connection became invalid\n") : (0, runtimes)
            }
            if arguments == ["simctl", "list", "-j", "devices"] {
                return (0, #"{"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-27-0":[{"udid":"U","name":"Umbra Preview - iPhone 17","state":"Shutdown","isAvailable":true,"deviceTypeIdentifier":"dt"}]}}"#)
            }
            if arguments.first == "--sdk" { return (0, "/Xcode/iPhoneSimulator27.0.sdk\n") }
            return (0, "")
        }
        let target = try await IDESimulatorService(runner: runner, serviceRetryDelay: .milliseconds(5)).prepare(IDESimulatorRequest())
        XCTAssertEqual(target.device.udid, "U")
        XCTAssertEqual(calls.count, 2, "one retry")
    }

    func testAServiceThatStaysDownIsReportedAfterOneRetry() async {
        let runner = ScriptedRunner { _, _ in (1, "CoreSimulatorService connection became invalid\n") }
        do {
            _ = try await IDESimulatorService(runner: runner, serviceRetryDelay: .milliseconds(5)).prepare(IDESimulatorRequest())
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? IDESimulatorError, .serviceUnavailable("Listing the simulator runtimes"))
        }
        XCTAssertEqual(runner.commands.count, 2)
    }

    private final class CallCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var count: Int { lock.withLock { value } }
        func next() -> Int { lock.withLock { value += 1; return value } }
    }

    private final class Collected: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        var values: [String] { lock.withLock { items } }
        func add(_ item: String) { lock.withLock { items.append(item) } }
    }

    func testCreatingTheDeviceIsReportedAsItHappens() async throws {
        let seen = Collected()
        let runner = simctlRunner()
        let service = IDESimulatorService(runner: runner)
        let target = try await service.prepare(IDESimulatorRequest(), progress: { seen.add($0) })
        XCTAssertTrue(target.wasCreated)
        XCTAssertEqual(seen.values.count, 1)
        XCTAssertTrue(seen.values[0].contains("Creating the simulator device") && seen.values[0].contains("first time only"), "\(seen.values)")

        // Found again: nothing was created, nothing to report.
        let devices = """
        {"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-27-0":[
          {"udid":"OURS","name":"Umbra Preview - iPhone 17","state":"Shutdown","isAvailable":true,"deviceTypeIdentifier":"dt"}]}}
        """
        let again = Collected()
        let found = try await IDESimulatorService(runner: simctlRunner(devicesJSON: devices)).prepare(IDESimulatorRequest(), progress: { again.add($0) })
        XCTAssertFalse(found.wasCreated)
        XCTAssertEqual(again.values, [])
    }

    func testAColdBootIsTimedForTheNextOneToQuote() async throws {
        let runner = ScriptedRunner { _, arguments in
            if arguments.starts(with: ["simctl", "bootstatus"]) { Thread.sleep(forTimeInterval: 2.1) }
            return (0, "")
        }
        let target = try await FakeSimulator().target
        try await IDESimulatorService(runner: runner).boot(target)
        let measured = try XCTUnwrap(IDESwiftUIPreviewSettings.lastBootSeconds)
        XCTAssertGreaterThanOrEqual(measured, 2)
    }

    func testTheDevicesUmbraCreatedAreListedWithTheirRuntimeAndAvailability() throws {
        let json = """
        {"devices":{
          "com.apple.CoreSimulator.SimRuntime.iOS-27-0":[
            {"udid":"A","name":"Umbra Preview - iPhone 17","state":"Booted","isAvailable":true},
            {"udid":"MINE","name":"iPhone 17","state":"Shutdown","isAvailable":true}],
          "com.apple.CoreSimulator.SimRuntime.iOS-17-5":[
            {"udid":"B","name":"Umbra Preview - iPhone 15","state":"Shutdown","isAvailable":false}]}}
        """
        let devices = try XCTUnwrap(IDESimulatorCatalog.ownDevices(fromJSON: json))
        XCTAssertEqual(devices.map(\.udid), ["B", "A"], "by runtime, then name; the user's own device is not listed")
        XCTAssertEqual(devices[0].runtimeName, "iOS 17.5")
        XCTAssertFalse(devices[0].isAvailable)
        XCTAssertTrue(devices[1].isBooted)
        XCTAssertEqual(IDESimulatorCatalog.runtimeName(identifier: "com.apple.CoreSimulator.SimRuntime.iOS-27-0"), "iOS 27.0")
    }

    func testARemovedDeviceIsShutDownThenDeletedAndOneInUseIsKept() async throws {
        let devices = """
        {"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-27-0":[
          {"udid":"A","name":"Umbra Preview - iPhone 17","state":"Booted","isAvailable":true},
          {"udid":"B","name":"Umbra Preview - iPad Air","state":"Shutdown","isAvailable":true},
          {"udid":"MINE","name":"iPhone 17","state":"Shutdown","isAvailable":true}]}}
        """
        let runner = ScriptedRunner { _, arguments in
            arguments == ["simctl", "list", "-j", "devices"] ? (0, devices) : (0, "")
        }
        let service = IDESimulatorService(runner: runner)
        let inUse = IDESimulatorTarget(
            device: IDESimulatorDevice(udid: "B", name: "x", runtimeIdentifier: "rt", deviceTypeIdentifier: "dt", isBooted: false),
            runtime: try await FakeSimulator().target.runtime, sdkPath: "/sdk"
        )
        await service.lease(inUse)
        let failures = await service.removeOwnDevices(udids: ["A", "B", "MINE", "NOPE"])
        XCTAssertEqual(Set(failures.keys), ["B", "MINE", "NOPE"])
        XCTAssertTrue((failures["B"] ?? "").contains("preview is using"))
        let commands = runner.commands
        let shutdown = try XCTUnwrap(commands.firstIndex(of: ["simctl", "shutdown", "A"]))
        let delete = try XCTUnwrap(commands.firstIndex(of: ["simctl", "delete", "A"]))
        XCTAssertLessThan(shutdown, delete)
        XCTAssertFalse(commands.contains(["simctl", "delete", "MINE"]), "never the user's device")
        XCTAssertFalse(commands.contains(["simctl", "delete", "B"]))
    }

    func testTheSettingsModelListsAndRemoves() async throws {
        let devices = """
        {"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-27-0":[
          {"udid":"A","name":"Umbra Preview - iPhone 17","state":"Shutdown","isAvailable":true}]}}
        """
        let runner = ScriptedRunner { _, arguments in
            arguments == ["simctl", "list", "-j", "devices"] ? (0, devices) : (0, "")
        }
        let model = IDESimulatorDevicesModel(service: IDESimulatorService(runner: runner))
        await model.reload()
        XCTAssertEqual(model.devices.map(\.name), ["Umbra Preview - iPhone 17"])
        await model.removeAll()
        XCTAssertTrue(runner.commands.contains(["simctl", "delete", "A"]))
        XCTAssertNil(model.message)
    }

    func testTheCompilerAndTheSDKOfOneXcodeAreNotAMismatch() {
        let sdk = "/Applications/Xcode.app/Contents/Developer/Platforms/iPhoneSimulator.platform/Developer/SDKs/iPhoneSimulator27.0.sdk"
        let same = "/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swiftc"
        let other = "/Applications/Xcode-beta.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swiftc"
        XCTAssertNil(IDESwiftUIPreviewToolchainCheck.mismatch(sdkPath: sdk, compilerPath: same))
        let warning = try? XCTUnwrap(IDESwiftUIPreviewToolchainCheck.mismatch(sdkPath: sdk, compilerPath: other))
        XCTAssertTrue(warning?.contains("Xcode-beta.app") == true && warning?.contains("Xcode.app") == true, "\(String(describing: warning))")
        // A shim outside any Xcode (/usr/bin/swiftc follows xcode-select) cannot be told apart.
        XCTAssertNil(IDESwiftUIPreviewToolchainCheck.mismatch(sdkPath: sdk, compilerPath: "/usr/bin/swiftc"))
        XCTAssertTrue(IDESwiftUIPreviewToolchainCheck.looksLikeVersionMismatch(
            "error: module compiled with Swift 6.3 cannot be imported by the Swift 6.2 compiler"
        ))
        XCTAssertFalse(IDESwiftUIPreviewToolchainCheck.looksLikeVersionMismatch("error: cannot find 'x' in scope"))
    }

    func testARuntimeThatIsMissingOffersToGetOneAndNoXcodeOffersXcode() async {
        let missingRuntime = makeSession(
            runner: xcodeRunner(platform: "iphoneos"),
            simulator: FakeSimulator(failure: IDESimulatorError.noRuntime(minimum: "18.0"))
        )
        missingRuntime.refresh()
        _ = await waitUntil { if case .failed = missingRuntime.phase { return true } else { return false } }
        XCTAssertEqual(missingRuntime.remedy, .installRuntime)

        let noXcode = makeSession(runner: xcodeRunner(platform: "iphoneos"), simulator: FakeSimulator(failure: IDESimulatorError.xcodeMissing))
        noXcode.refresh()
        _ = await waitUntil { if case .failed = noXcode.phase { return true } else { return false } }
        XCTAssertEqual(noXcode.remedy, .installXcode)
    }

    func testTheRuntimeIsDownloadedByXcodebuildOnRequestAndTheBuildFollows() async {
        let runner = ScriptedRunner { executable, arguments in
            if arguments == ["-downloadPlatform", "iOS"] {
                return (0, "Downloading iOS 27.0 Simulator: 12.3%\rDownloading iOS 27.0 Simulator: 100.0%\n")
            }
            if arguments.contains("-showBuildSettings") {
                return (0, "Build settings for action build and target App:\n    PLATFORM_NAME = iphoneos\n")
            }
            return (1, "/p/App/App/ContentView.swift:2:1: error: stop here\n")
        }
        let session = makeSession(runner: runner, simulator: FakeSimulator())
        session.downloadSimulatorRuntime()
        let resumed = await waitUntil { session.log.joined().contains("The iOS Simulator runtime is installed.") }
        XCTAssertTrue(resumed, session.log.joined())
        XCTAssertEqual(runner.commands.first, ["-downloadPlatform", "iOS"])
        // After the download the preview is built (here: the scripted build fails, which is the end of it).
        let reached = await waitUntil { runner.commands.contains { $0.contains("-showBuildSettings") } }
        XCTAssertTrue(reached, "the build follows the download: \(runner.commands)")
    }

    func testTheSimulatorStartsAfterTheBuildWhenSettingsSaySo() async {
        IDESwiftUIPreviewSettings.startsSimulatorWithBuild = false
        let runner = xcodeRunner(platform: "iphoneos", minimum: "18.0")
        let simulator = FakeSimulator()
        let session = makeSession(runner: runner, simulator: simulator)
        session.refresh()
        let failed = await waitUntil { if case .failed = session.phase { return true } else { return false } }
        XCTAssertTrue(failed, "\(session.phase)")
        try? await Task.sleep(for: .milliseconds(150))
        let booted = await simulator.booted
        XCTAssertEqual(booted, [], "the build failed before the device was wanted")
    }

    func testTheDeviceMenuOffersOnlyTheFamiliesSettingsKeep() async {
        IDESwiftUIPreviewSettings.offersTablets = false
        let session = makeSession(runner: xcodeRunner(platform: "iphoneos", minimum: "18.0"), simulator: FakeSimulator())
        session.refresh()
        _ = await waitUntil { !session.simulatorDeviceTypes.isEmpty }
        XCTAssertEqual(session.simulatorDeviceTypes.map(\.productFamily), ["iPhone"])
    }

    // MARK: Devices a crash left booted

    private func ledgerFile() -> URL { directory.appendingPathComponent("booted-devices.json") }

    private func writeLedger(_ entries: [(udid: String, pid: Int32)]) throws {
        let json = "[" + entries.map { "{\"udid\":\"\($0.udid)\",\"pid\":\($0.pid)}" }.joined(separator: ",") + "]"
        try json.write(to: ledgerFile(), atomically: true, encoding: .utf8)
    }

    private func bootedDevicesJSON(udid: String, state: String = "Booted") -> String {
        """
        {"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-27-0":[
          {"udid":"\(udid)","name":"Umbra Preview - iPhone 17","state":"\(state)","isAvailable":true,"deviceTypeIdentifier":"dt"}]}}
        """
    }

    func testTheBootsAreRecordedWithTheProcessAndForgottenOnShutdown() async throws {
        let runner = ScriptedRunner { _, _ in (0, "") }
        let service = IDESimulatorService(runner: runner, ledgerURL: ledgerFile(), processIdentifier: 777)
        let target = try await FakeSimulator().target
        try await service.boot(target)
        let recorded = try String(contentsOf: ledgerFile(), encoding: .utf8)
        XCTAssertTrue(recorded.contains("UDID-1") && recorded.contains("777"), recorded)
        await service.shutdownIfBootedByUs(target)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ledgerFile().path), "nothing left to remember")
    }

    func testADeviceAnEarlierRunLeftBootedIsTakenOverAndShutDownWhenIdle() async throws {
        try writeLedger([(udid: "UDID-1", pid: 424242)])
        let runner = simctlRunner(devicesJSON: bootedDevicesJSON(udid: "UDID-1"))
        let service = IDESimulatorService(
            runner: runner, idleInterval: .milliseconds(100), ledgerURL: ledgerFile(),
            processIdentifier: 1, processIsAlive: { _ in false }
        )
        _ = try await service.prepare(IDESimulatorRequest())
        let owned = await service.devicesBootedByUs()
        XCTAssertEqual(owned, ["UDID-1"], "its process is gone: the device is this one's to stop")
        let ended = await waitUntil { self.shutdowns(runner) == 1 }
        XCTAssertTrue(ended, "no preview uses it: it goes down after the idle time")
        XCTAssertFalse(FileManager.default.fileExists(atPath: ledgerFile().path))
    }

    func testAnOrphanThatASessionStartsUsingIsKept() async throws {
        try writeLedger([(udid: "UDID-1", pid: 424242)])
        let runner = simctlRunner(devicesJSON: bootedDevicesJSON(udid: "UDID-1"))
        let service = IDESimulatorService(
            runner: runner, idleInterval: .milliseconds(150), ledgerURL: ledgerFile(),
            processIdentifier: 1, processIsAlive: { _ in false }
        )
        let target = try await service.prepare(IDESimulatorRequest())
        await service.lease(target)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(shutdowns(runner), 0)
    }

    func testADeviceOfAProcessThatStillRunsIsLeftAlone() async throws {
        try writeLedger([(udid: "UDID-1", pid: 424242)])
        let runner = simctlRunner(devicesJSON: bootedDevicesJSON(udid: "UDID-1"))
        let service = IDESimulatorService(
            runner: runner, idleInterval: .milliseconds(60), ledgerURL: ledgerFile(),
            processIdentifier: 1, processIsAlive: { $0 == 424242 }
        )
        _ = try await service.prepare(IDESimulatorRequest())
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(shutdowns(runner), 0, "another Umbra owns it")
        let owned = await service.devicesBootedByUs()
        XCTAssertEqual(owned, [])
    }

    func testAnOrphanThatIsNoLongerBootedIsForgotten() async throws {
        try writeLedger([(udid: "UDID-1", pid: 424242)])
        let runner = simctlRunner(devicesJSON: bootedDevicesJSON(udid: "UDID-1", state: "Shutdown"))
        let service = IDESimulatorService(
            runner: runner, idleInterval: .milliseconds(60), ledgerURL: ledgerFile(),
            processIdentifier: 1, processIsAlive: { _ in false }
        )
        _ = try await service.prepare(IDESimulatorRequest())
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(shutdowns(runner), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ledgerFile().path))
    }

    func testStaleAppsAreUninstalledJustBeforeTheIdleShutdown() async throws {
        let runner = ScriptedRunner { _, arguments in
            arguments.starts(with: ["simctl", "listapps"]) ? (0, Self.listAppsOutput) : (0, "")
        }
        let service = IDESimulatorService(
            runner: runner, idleInterval: .milliseconds(80),
            liveHostIdentifiers: { ["com.umbra.preview.00000000000000aa"] }
        )
        let target = try await FakeSimulator().target
        try await service.boot(target)
        await service.lease(target)
        await service.release(target)
        let ended = await waitUntil { self.shutdowns(runner) == 1 }
        XCTAssertTrue(ended)
        let commands = runner.commands
        let uninstall = try XCTUnwrap(commands.firstIndex(of: ["simctl", "uninstall", "UDID-1", "com.umbra.preview.00000000000000bb"]))
        let shutdown = try XCTUnwrap(commands.firstIndex(of: ["simctl", "shutdown", "UDID-1"]))
        XCTAssertLessThan(uninstall, shutdown, "a shut-down device cannot be asked for its apps")
        XCTAssertFalse(commands.contains(["simctl", "uninstall", "UDID-1", "com.umbra.preview.00000000000000aa"]))
    }

    // MARK: What is on screen

    func testElementsOfAnIOSPreviewAreReadFromTheHostReply() {
        let reply = event([
            "event": "elements",
            "items": [
                ["label": "b", "x": 120.0, "y": 300.0, "width": 160.0, "height": 44.0],
                ["label": "Other", "x": 216.0, "y": 877.0, "width": 94.0, "height": 54.0],
                ["x": 1.0] // no label: not an element a person could name
            ] as [[String: Any]]
        ])
        let elements = IDESwiftUIPreviewSession.elements(in: reply)
        XCTAssertEqual(elements.map(\.label), ["b", "Other"])
        XCTAssertEqual(elements[0].center, CGPoint(x: 200, y: 322))
        XCTAssertEqual(IDESwiftUIPreviewSession.elements(in: event(["event": "ack"])), [])
    }

    func testAnIdleSessionHasNoElementsToList() async {
        let session = makeSession(runner: ScriptedRunner { _, _ in (0, "") }, simulator: FakeSimulator())
        let elements = await session.accessibilityElements()
        XCTAssertEqual(elements, [])
    }

    func testAHostThatClosesItsEndOfTheSocketIsReportedAndOneWeCloseIsNot() async throws {
        let path = NSTemporaryDirectory() + "umbra-t-\(UUID().uuidString.prefix(6)).sock"
        defer { unlink(path) }
        func listener() -> Int32 {
            let server = socket(AF_UNIX, SOCK_STREAM, 0)
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8.prefix($0.count - 1))) }
            _ = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(server, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
            }
            listen(server, 1)
            return server
        }

        // The host goes away.
        var server = listener()
        let reported = ClosedFlag()
        let connection = try await IDESwiftUIPreviewHostConnection.connect(path: path, attempts: 20)
        connection.onHostClosed = { reported.set() }
        let accepted = accept(server, nil, nil)
        close(accepted)
        let seen = await waitUntil { reported.isSet }
        XCTAssertTrue(seen, "an exited host is noticed without a request")
        close(server)
        unlink(path)

        // We close it.
        server = listener()
        let quiet = ClosedFlag()
        let ours = try await IDESwiftUIPreviewHostConnection.connect(path: path, attempts: 20)
        ours.onHostClosed = { quiet.set() }
        let peer = accept(server, nil, nil)
        ours.close()
        close(peer)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(quiet.isSet, "ending the host ourselves is not a crash")
        close(server)
    }

    private final class ClosedFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }

    // MARK: Input replies

    private func event(_ fields: [String: Any]) -> IDESwiftUIPreviewHostEvent {
        IDESwiftUIPreviewHostEvent(fields: fields)
    }

    func testOnlyATapThatNoRouteHandledGetsAHint() {
        let up = IDESwiftUIPreviewHostCommand.mouse(type: "up", x: 1, y: 2)
        XCTAssertEqual(IDESwiftUIPreviewSession.inputHint(for: up, route: "none"), IDESwiftUIPreviewSession.noRouteHint)
        for route in ["accessibility", "control", "text", "slider", "stepper", "menu", "drag", nil] {
            XCTAssertNil(IDESwiftUIPreviewSession.inputHint(for: up, route: route), "\(route ?? "nil")")
        }
        // A press or a drag at a scroll limit is not a tap: no hint.
        XCTAssertNil(IDESwiftUIPreviewSession.inputHint(for: .mouse(type: "dragged", x: 1, y: 2), route: "none"))
        XCTAssertNil(IDESwiftUIPreviewSession.inputHint(for: .mouse(type: "down", x: 1, y: 2), route: "none"))
        XCTAssertNil(IDESwiftUIPreviewSession.inputHint(for: .scroll(x: 1, y: 2, dx: 0, dy: 5), route: "none"))
        XCTAssertNil(IDESwiftUIPreviewSession.inputHint(for: .key(kind: "text", value: "a"), route: "none"))
    }

    func testASwipeOfferCarriesTheRowAndTheActionNames() throws {
        let offer = try XCTUnwrap(IDESwiftUIPreviewSession.swipeOffer(in: event([
            "event": "ack", "route": "actions", "actions": ["Delete", "Archive"], "x": 220.0, "y": 640.0
        ])))
        XCTAssertEqual(offer.names, ["Delete", "Archive"])
        XCTAssertEqual(offer.point, CGPoint(x: 220, y: 640))
        XCTAssertNil(IDESwiftUIPreviewSession.swipeOffer(in: event(["event": "ack", "route": "scroll"])))
        XCTAssertNil(IDESwiftUIPreviewSession.swipeOffer(in: event([
            "event": "ack", "route": "actions", "actions": [String](), "x": 1.0, "y": 2.0
        ])), "an offer with nothing in it is not a menu")
    }

    func testTheCustomActionCommandNamesTheRowAndTheAction() {
        let json = IDESwiftUIPreviewHostCommand.customAction(x: 220, y: 640, name: "Delete").json
        XCTAssertEqual(json["cmd"] as? String, "customAction")
        XCTAssertEqual(json["name"] as? String, "Delete")
        XCTAssertEqual(json["x"] as? Double, 220)
        XCTAssertEqual(json["y"] as? Double, 640)
    }

    func testABootThatFailsReportsTheReason() async throws {
        let runner = ScriptedRunner { _, arguments in
            arguments.starts(with: ["simctl", "boot"]) ? (1, "Unable to boot: Operation not permitted\n") : (0, "")
        }
        let target = try await FakeSimulator().target
        do {
            try await IDESimulatorService(runner: runner).boot(target)
            XCTFail("expected an error")
        } catch {
            let text = error.localizedDescription
            XCTAssertTrue(text.contains("Booting Umbra Preview - iPhone 17 failed") && text.contains("Operation not permitted"), text)
        }
    }

    func testARequestedDeviceTypeIsUsedWhenTheRuntimeHasItAndAPinnedRuntimeStays() async throws {
        // Asked for on the newest runtime: that type.
        let first = simctlRunner()
        let wanted = try await IDESimulatorService(runner: first).prepare(IDESimulatorRequest(
            deviceTypeIdentifier: "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro"
        ))
        XCTAssertEqual(wanted.device.name, "Umbra Preview - iPhone 17 Pro")
        XCTAssertEqual(wanted.runtime.version, "27.0")

        // A pinned runtime is kept even though a newer one exists, and a type it lacks falls back to its phone.
        let second = simctlRunner()
        let pinned = try await IDESimulatorService(runner: second).prepare(IDESimulatorRequest(
            runtimeIdentifier: "com.apple.CoreSimulator.SimRuntime.iOS-26-5",
            deviceTypeIdentifier: "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro"
        ))
        XCTAssertEqual(pinned.runtime.version, "26.5")
        XCTAssertEqual(pinned.device.name, "Umbra Preview - iPhone 16")
    }

    func testOnlyTwoOfItsDevicesStayBooted() async throws {
        let runner = ScriptedRunner { _, _ in (0, "") }
        let service = IDESimulatorService(runner: runner)
        let base = try await FakeSimulator().target
        func target(_ udid: String) -> IDESimulatorTarget {
            var copy = base
            copy.device.udid = udid
            return copy
        }
        try await service.boot(target("A"))
        try await service.boot(target("B"))
        XCTAssertFalse(runner.commands.contains { $0.starts(with: ["simctl", "shutdown"]) })
        try await service.boot(target("C"))
        XCTAssertTrue(runner.commands.contains(["simctl", "shutdown", "A"]), "the oldest goes")
        XCTAssertFalse(runner.commands.contains(["simctl", "shutdown", "B"]))
        XCTAssertFalse(runner.commands.contains(["simctl", "shutdown", "C"]), "never the one just booted")
    }

    func testLaunchPassesTheSocketAndTerminateStopsTheAppToo() async throws {
        let runner = ScriptedRunner { _, _ in (0, "") }
        let service = IDESimulatorService(runner: runner)
        let target = try await FakeSimulator().target
        let process = try service.launch(
            bundleIdentifier: "com.umbra.preview.abc", arguments: ["--socket", "/tmp/s.sock"], on: target, onOutput: { _ in }
        )
        XCTAssertEqual(runner.launches, [[
            "simctl", "launch", "--console", "--terminate-running-process", "UDID-1", "com.umbra.preview.abc",
            "--socket", "/tmp/s.sock"
        ]])
        process.terminate()
        XCTAssertEqual(runner.launched.terminations, 1, "the launcher is stopped")
        let ended = await waitUntil { runner.commands.contains(["simctl", "terminate", "UDID-1", "com.umbra.preview.abc"]) }
        XCTAssertTrue(ended, "and so is the app, which the launcher's end does not do")
    }

    // MARK: The host bundle

    func testTheBundleHoldsTheInfoPlistAndTheResourcesOfTheApp() throws {
        let fm = FileManager.default
        let bin = directory.appendingPathComponent("Debug-iphonesimulator").path
        let app = bin + "/Shown.app"
        try fm.createDirectory(atPath: app + "/en.lproj", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: app + "/_CodeSignature", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: app + "/Frameworks", withIntermediateDirectories: true)
        try Data("car".utf8).write(to: URL(fileURLWithPath: app + "/Assets.car"))
        try Data("strings".utf8).write(to: URL(fileURLWithPath: app + "/en.lproj/Localizable.strings"))
        try Data("exe".utf8).write(to: URL(fileURLWithPath: app + "/Shown"))
        let donorInfo: NSDictionary = ["CFBundleExecutable": "Shown", "CFBundleIdentifier": "com.example.shown"]
        donorInfo.write(toFile: app + "/Info.plist", atomically: true)

        XCTAssertEqual(IDESwiftUIPreviewHostBundle.donor(in: bin, target: "Shown"), app)
        // One `.app` is the donor even when it is named otherwise; two of them are not guessed between.
        XCTAssertEqual(IDESwiftUIPreviewHostBundle.donor(in: bin, target: "Other"), app)
        try fm.createDirectory(atPath: bin + "/Extra.app", withIntermediateDirectories: true)
        XCTAssertNil(IDESwiftUIPreviewHostBundle.donor(in: bin, target: "Other"))
        XCTAssertEqual(IDESwiftUIPreviewHostBundle.donor(in: bin, target: "Shown"), app)

        let bundle = directory.appendingPathComponent("host/UmbraPreviewHost.app").path
        try IDESwiftUIPreviewHostBundle.create(at: bundle, infoPlist: "<plist>host</plist>")
        try Data("linked".utf8).write(to: URL(fileURLWithPath: bundle + "/UmbraPreviewHost"))
        let copied = IDESwiftUIPreviewHostBundle.copyResources(from: app, to: bundle)

        XCTAssertEqual(Set(copied), ["Assets.car", "en.lproj"])
        XCTAssertEqual(try String(contentsOfFile: bundle + "/Info.plist", encoding: .utf8), "<plist>host</plist>", "the host's own Info.plist")
        XCTAssertEqual(try String(contentsOfFile: bundle + "/UmbraPreviewHost", encoding: .utf8), "linked", "not the app's executable")
        XCTAssertFalse(fm.fileExists(atPath: bundle + "/Shown"))
        XCTAssertFalse(fm.fileExists(atPath: bundle + "/_CodeSignature"))
        XCTAssertFalse(fm.fileExists(atPath: bundle + "/Frameworks"))

        // A second bundle replaces the first completely: no old executable, no old signature.
        try IDESwiftUIPreviewHostBundle.create(at: bundle, infoPlist: "<plist>two</plist>")
        XCTAssertFalse(fm.fileExists(atPath: bundle + "/UmbraPreviewHost"))
        XCTAssertFalse(fm.fileExists(atPath: bundle + "/Assets.car"))
    }

    // MARK: Routing in the session

    private let url = URL(fileURLWithPath: "/p/App/App/ContentView.swift")
    private let source = "import SwiftUI\n#Preview { Text(\"a\") }\n"

    private func makeSession(
        runner: any IDESwiftUIPreviewProcessRunning, simulator: any IDESimulatorControlling,
        package: IDESwiftUIPreviewPackage? = nil
    ) -> IDESwiftUIPreviewSession {
        let context = IDESwiftUIPreviewContext(
            activeFile: { [url, source] in (url, source) },
            package: { _ in
                package ?? IDESwiftUIPreviewPackage(
                    root: URL(fileURLWithPath: "/p/App"), target: "App", buildSystem: .xcode(project: "/p/App/App.xcodeproj")
                )
            },
            ensureTrusted: { _ in true },
            toolchain: { IDESwiftUIPreviewToolchain(swift: "/usr/bin/swift", swiftc: "/usr/bin/swiftc") },
            publishDiagnostics: { _ in },
            bufferText: { _ in nil }
        )
        return IDESwiftUIPreviewSession(
            context: context, runner: runner, simulator: simulator, cacheRoot: directory.appendingPathComponent("cache")
        )
    }

    private func waitUntil(seconds: Double = 8, _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    private func xcodeRunner(platform: String, minimum: String? = "18.0") -> ScriptedRunner {
        ScriptedRunner { _, arguments in
            if arguments.contains("-showBuildSettings") {
                return (0, "Build settings for action build and target App:\n    PLATFORM_NAME = \(platform)\n"
                    + (minimum.map { "    IPHONEOS_DEPLOYMENT_TARGET = \($0)\n" } ?? ""))
            }
            // The build itself fails, so the test sees exactly what was asked of it and nothing after.
            return (1, "/p/App/App/ContentView.swift:2:1: error: stop here\n")
        }
    }

    func testAnIOSTargetIsBuiltForTheSimulatorWhileItsDeviceBoots() async throws {
        let runner = xcodeRunner(platform: "iphoneos", minimum: "18.0")
        let simulator = FakeSimulator()
        let session = makeSession(runner: runner, simulator: simulator)
        session.refresh()
        let failed = await waitUntil { if case .failed = session.phase { return true } else { return false } }
        XCTAssertTrue(failed, "\(session.phase)")

        let commands = runner.commands
        XCTAssertTrue(commands[0].contains("-showBuildSettings"))
        let build = try XCTUnwrap(commands.dropFirst().first)
        let sdk = try XCTUnwrap(build.firstIndex(of: "-sdk"))
        XCTAssertEqual(build[sdk + 1], "iphonesimulator")
        XCTAssertTrue(build.contains { $0.hasPrefix("SYMROOT=") && $0.contains("scratch-ios") }, "its own scratch path")
        let minimums = await simulator.minimums
        XCTAssertEqual(minimums, ["18.0"], "the project's deployment target picks the runtime")
        let booted = await waitUntilAsync { await simulator.booted == ["UDID-1"] }
        XCTAssertTrue(booted, "the device was booted without waiting for the build")
    }

    func testAMacOSTargetNeverTouchesTheSimulator() async throws {
        let runner = xcodeRunner(platform: "macosx", minimum: nil)
        let simulator = FakeSimulator()
        let session = makeSession(runner: runner, simulator: simulator)
        session.refresh()
        let failed = await waitUntil { if case .failed = session.phase { return true } else { return false } }
        XCTAssertTrue(failed, "\(session.phase)")
        let build = try XCTUnwrap(runner.commands.dropFirst().first)
        XCTAssertEqual(build[try XCTUnwrap(build.firstIndex(of: "-sdk")) + 1], "macosx")
        let minimums = await simulator.minimums
        XCTAssertTrue(minimums.isEmpty)
    }

    func testAnIOSTargetWithoutARuntimeFailsBeforeBuildingAnything() async {
        let runner = xcodeRunner(platform: "iphoneos")
        let simulator = FakeSimulator(failure: IDESimulatorError.noRuntime(minimum: "18.0"))
        let session = makeSession(runner: runner, simulator: simulator)
        session.refresh()
        let failed = await waitUntil { if case .failed = session.phase { return true } else { return false } }
        XCTAssertTrue(failed, "\(session.phase)")
        guard case .failed(let message) = session.phase else { return }
        XCTAssertTrue(message.contains("Components"), message)
        XCTAssertEqual(runner.commands.count, 1, "only the settings were read")
    }

    func testTheChosenDeviceIsKeptForTheBuildAndTheBezelFollowsIt() async throws {
        let runner = xcodeRunner(platform: "iphoneos")
        let simulator = FakeSimulator()
        let session = makeSession(runner: runner, simulator: simulator)
        XCTAssertFalse(session.isSimulatorPreview)
        // Chosen before anything is built: remembered, and asked for.
        session.setSimulatorDeviceType("dt-ipad")
        session.refresh()
        let failed = await waitUntil { if case .failed = session.phase { return true } else { return false } }
        XCTAssertTrue(failed, "\(session.phase)")
        let requests = await simulator.requests
        XCTAssertEqual(requests.first?.deviceTypeIdentifier, "dt-ipad")

        XCTAssertTrue(session.isSimulatorPreview)
        XCTAssertEqual(session.simulatorDeviceTypes.map(\.name), ["iPhone 17", "iPad Air"], "phones and tablets only")
        // The device the fake gave is the iPhone 17: its bezel is the preset's, and sizes do not apply.
        XCTAssertEqual(session.simulatorDeviceTypeID, "dt")
        XCTAssertEqual(session.frameDevice?.name, "iPhone 17")
        XCTAssertFalse(session.fillsCanvas)
        XCTAssertFalse(session.dropsPreviewFrame)
        session.setSizePreset(.device(IDESwiftUIPreviewDevice.all[0]))
        XCTAssertFalse(session.dropsPreviewFrame, "the simulator's window is the device's, there is no size to impose")
    }

    func testAMacOSBuildAfterAnIOSOneIsNotASimulatorPreview() async throws {
        let ios = xcodeRunner(platform: "iphoneos")
        let session = makeSession(runner: ios, simulator: FakeSimulator())
        session.refresh()
        _ = await waitUntil { if case .failed = session.phase { return true } else { return false } }
        XCTAssertTrue(session.isSimulatorPreview)
        // The same window now previews a macOS target (another project, another file).
        let mac = makeSession(runner: xcodeRunner(platform: "macosx"), simulator: FakeSimulator())
        mac.refresh()
        _ = await waitUntil { if case .failed = mac.phase { return true } else { return false } }
        XCTAssertFalse(mac.isSimulatorPreview)
        XCTAssertNil(mac.frameDevice)
    }

    private func waitUntilAsync(seconds: Double = 5, _ condition: @escaping @Sendable () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return await condition()
    }

    // MARK: A real simulator

    /// An iOS app from the macOS app template (its SDK and deployment target swapped in the
    /// project file), previewed on a real simulator device: a frame the size of a phone, then a
    /// reload of an edited file into the running app.
    func testAnIOSAppIsPreviewedOnTheSimulatorAndReloaded() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["UMBRA_PREVIEW_INTEGRATION"] == "1",
                          "set UMBRA_PREVIEW_INTEGRATION=1 to run the preview pipeline test")
        let runtimes = await IDESimulatorService().runtimesForTests()
        try XCTSkipIf(runtimes.isEmpty, "no iOS Simulator runtime is installed")

        let fixture = try makeIOSFixture { greeting in
            """
            import SwiftUI

            struct ContentView: View {
                var body: some View {
                    NavigationStack {
                        List { Text("\(greeting)"); Color(.systemGroupedBackground).frame(height: 40) }
                            .navigationTitle("Shown")
                            .navigationBarTitleDisplayMode(.large)
                    }
                }
            }

            #Preview { ContentView() }
            """
        }
        let (root, project, file) = (fixture.root, fixture.project, fixture.file)
        let source = fixture.source
        var current = source("First")
        try current.write(to: file, atomically: true, encoding: .utf8)

        let swift = try XCTUnwrap(IDESwiftPMProjectSystem.resolveSwift(environment: nil))
        let context = IDESwiftUIPreviewContext(
            activeFile: { (file, current) },
            package: { _ in IDESwiftUIPreviewPackage(root: root, target: "Shown", buildSystem: .xcode(project: project.path)) },
            ensureTrusted: { _ in true },
            toolchain: { .beside(swift: swift) },
            publishDiagnostics: { _ in },
            bufferText: { _ in nil }
        )
        let session = IDESwiftUIPreviewSession(context: context, cacheRoot: directory.appendingPathComponent("cache"))
        session.setViewport(CGSize(width: 320, height: 200))
        session.refresh()
        // The first run may create and boot a device.
        let built = await waitUntil(seconds: 420) { session.phase == .ready && session.frame != nil }
        XCTAssertTrue(built, "phase \(session.phase)\n\(session.log.suffix(30).joined(separator: "\n"))")
        // Uses the `Color(.systemGroupedBackground)` of iOS: it would not compile on macOS.
        XCTAssertGreaterThan(session.frameSize.height, session.frameSize.width, "a phone's screen is taller than wide")
        XCTAssertGreaterThanOrEqual(session.frameSize.width, 320)
        let first = try XCTUnwrap(session.frame?.tiffRepresentation)
        saveSnapshot(session.frame, named: "ios-first")

        current = source("Second, a longer greeting")
        try current.write(to: file, atomically: true, encoding: .utf8)
        session.lastReloadReset()
        let reloadStarted = Date()
        session.refresh()
        let hot = await waitUntil(seconds: 120) {
            session.lastReload == .hotReload && session.phase == .ready && session.frame?.tiffRepresentation != first
        }
        print("S2 timings: hot reload on the simulator \(String(format: "%.2f", Date().timeIntervalSince(reloadStarted))) s")
        XCTAssertTrue(hot, "phase \(session.phase) last \(String(describing: session.lastReload))\n\(session.log.suffix(15).joined(separator: "\n"))")
        saveSnapshot(session.frame, named: "ios-reloaded")
        session.stop()
    }

    /// An iOS app from the macOS app template, its SDK and deployment target swapped in the project
    /// file, and `ContentView.swift` written from `source(greeting)`.
    private func makeIOSFixture(
        source: @escaping (String) -> String
    ) throws -> (root: URL, project: URL, file: URL, source: (String) -> String) {
        let template = try XCTUnwrap(IDEProjectTemplates.template(id: "swift.xcode.macos-app"))
        let root = try IDEProjectWriter.create(template, options: IDENewProjectOptions(name: "Shown", parentDirectory: directory))
        let project = try XCTUnwrap(IDEXcodeProjectModel.findProject(in: root))
        let definition = project.appendingPathComponent("project.xcproj")
        var text = try String(contentsOf: definition, encoding: .utf8)
        text = text.replacingOccurrences(of: "\"SDKROOT\": \"macosx\"", with: "\"SDKROOT\": \"iphoneos\"")
        text = text.replacingOccurrences(of: "\"MACOSX_DEPLOYMENT_TARGET\": \"15.0\"", with: "\"IPHONEOS_DEPLOYMENT_TARGET\": \"18.0\"")
        try text.write(to: definition, atomically: true, encoding: .utf8)
        return (root, project, root.appendingPathComponent("Shown/ContentView.swift"), source)
    }

    private func makeSimulatorSession(root: URL, project: URL, file: URL, current: @escaping @MainActor () -> String) throws -> IDESwiftUIPreviewSession {
        let swift = try XCTUnwrap(IDESwiftPMProjectSystem.resolveSwift(environment: nil))
        let context = IDESwiftUIPreviewContext(
            activeFile: { (file, current()) },
            package: { _ in IDESwiftUIPreviewPackage(root: root, target: "Shown", buildSystem: .xcode(project: project.path)) },
            ensureTrusted: { _ in true },
            toolchain: { .beside(swift: swift) },
            publishDiagnostics: { _ in },
            bufferText: { _ in nil }
        )
        return IDESwiftUIPreviewSession(context: context, cacheRoot: directory.appendingPathComponent("cache"))
    }

    /// What a frame shows, measured: how bright it is, how much of it is ink (what differs from the
    /// background in its corner) and where that ink is horizontally (0 left, 1 right).
    private func measure(_ image: NSImage?) throws -> (luminance: Double, ink: Int, centroidX: Double) {
        let tiff = try XCTUnwrap(image?.tiffRepresentation)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: tiff))
        func luminance(_ x: Int, _ y: Int) -> Double {
            guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { return 0 }
            return 0.299 * Double(color.redComponent) + 0.587 * Double(color.greenComponent) + 0.114 * Double(color.blueComponent)
        }
        let background = luminance(2, bitmap.pixelsHigh - 2)
        var total = 0.0, count = 0, ink = 0, inkX = 0.0
        for y in stride(from: 0, to: bitmap.pixelsHigh, by: 4) {
            for x in stride(from: 0, to: bitmap.pixelsWide, by: 4) {
                let value = luminance(x, y)
                total += value
                count += 1
                if abs(value - background) > 0.25 {
                    ink += 1
                    inkX += Double(x) / Double(bitmap.pixelsWide)
                }
            }
        }
        return (total / Double(max(count, 1)), ink, ink > 0 ? inkX / Double(ink) : 0.5)
    }

    /// Dark mode, text size, language with its layout direction, and the device are all things the
    /// frame shows, on a real simulator: each is measured, not just compared for being different.
    func testTheEnvironmentAndTheDeviceChangeWhatTheSimulatorDraws() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["UMBRA_PREVIEW_INTEGRATION"] == "1",
                          "set UMBRA_PREVIEW_INTEGRATION=1 to run the preview pipeline test")
        let runtimes = await IDESimulatorService().runtimesForTests()
        try XCTSkipIf(runtimes.isEmpty, "no iOS Simulator runtime is installed")

        let fixture = try makeIOSFixture { word in
            """
            import SwiftUI

            struct ContentView: View {
                var body: some View {
                    VStack(alignment: .leading) {
                        Text("\(word)").font(.title)
                        Spacer()
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(24)
                    .background { Color(.systemBackground).ignoresSafeArea() }
                }
            }

            #Preview { ContentView() }
            """
        }
        let text = fixture.source("Hello")
        try text.write(to: fixture.file, atomically: true, encoding: .utf8)
        let session = try makeSimulatorSession(root: fixture.root, project: fixture.project, file: fixture.file, current: { text })
        session.setViewport(CGSize(width: 320, height: 200))
        session.refresh()
        let started = Date()
        let built = await waitUntil(seconds: 420) { session.phase == .ready && session.frame != nil }
        XCTAssertTrue(built, "phase \(session.phase)\n\(session.log.suffix(30).joined(separator: "\n"))")
        XCTAssertTrue(session.isSimulatorPreview)
        let build = Date().timeIntervalSince(started)

        func change(_ name: String, _ action: () -> Void) async throws -> (luminance: Double, ink: Int, centroidX: Double) {
            let before = session.frame?.tiffRepresentation
            action()
            let changed = await waitUntil(seconds: 60) { session.phase == .ready && session.frame?.tiffRepresentation != before }
            XCTAssertTrue(changed, "\(name): the frame did not change; phase \(session.phase)")
            saveSnapshot(session.frame, named: "env-" + name)
            return try measure(session.frame)
        }

        let light = try measure(session.frame)
        saveSnapshot(session.frame, named: "env-light")
        XCTAssertGreaterThan(light.luminance, 0.8, "a white page")
        XCTAssertLessThan(light.centroidX, 0.5, "left to right: the text is at the leading edge, on the left")

        let dark = try await change("dark") { session.setColorScheme(.dark) }
        XCTAssertLessThan(dark.luminance, 0.2, "dark mode: a black page")

        let large = try await change("text-size") { session.setTextSize(.accessibility3) }
        XCTAssertGreaterThan(large.ink, Int(Double(dark.ink) * 1.8), "accessibility text is much bigger: \(dark.ink) → \(large.ink)")

        let arabic = try await change("rtl") {
            session.setLanguage(.init(identifier: "ar", title: "Arabic"))
        }
        XCTAssertTrue(session.isRightToLeft)
        XCTAssertGreaterThan(arabic.centroidX, 0.5, "right to left: the text moves to the leading edge, on the right")

        // The device: another type, on the same runtime, without building again.
        let current = try XCTUnwrap(session.simulatorDeviceTypeID)
        let currentWidth = session.frameSize.width
        XCTAssertFalse(session.simulatorDeviceTypes.isEmpty)
        let other = try XCTUnwrap(session.simulatorDeviceTypes.first { type in
            type.identifier != current && type.productFamily == "iPhone"
                && IDESwiftUIPreviewDevice.all.first { $0.name == type.name }.map { CGFloat($0.width) != currentWidth } == true
        }, "a phone of another width")
        let known = try XCTUnwrap(IDESwiftUIPreviewDevice.all.first { $0.name == other.name })
        let moveStarted = Date()
        session.setSimulatorDeviceType(other.identifier)
        let moved = await waitUntil(seconds: 180) { session.phase == .ready && session.frameSize.width == CGFloat(known.width) }
        XCTAssertTrue(moved, "width \(session.frameSize.width), wanted \(known.width) (\(other.name)); phase \(session.phase)\n\(session.log.suffix(10).joined(separator: "\n"))")
        XCTAssertEqual(session.frameSize.height, CGFloat(known.height))
        let move = Date().timeIntervalSince(moveStarted)
        XCTAssertNotNil(session.frameDevice, "a bezel for the phone that is shown")
        // Still the environment that was chosen: the new host was given it.
        let still = try measure(session.frame)
        XCTAssertLessThan(still.luminance, 0.2, "still dark")
        XCTAssertGreaterThan(still.centroidX, 0.5, "still right to left")
        print("S2 timings: first build \(String(format: "%.1f", build)) s, move to \(other.name) \(String(format: "%.1f", move)) s")
        session.stop()
    }

    /// A host app that is closed (a crash, Simulator's own close) is noticed at once, and Refresh
    /// starts it again from what was built, with no build.
    func testAHostThatDiesIsStartedAgainWithoutABuild() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["UMBRA_PREVIEW_INTEGRATION"] == "1",
                          "set UMBRA_PREVIEW_INTEGRATION=1 to run the preview pipeline test")
        let runtimes = await IDESimulatorService().runtimesForTests()
        try XCTSkipIf(runtimes.isEmpty, "no iOS Simulator runtime is installed")
        let fixture = try makeIOSFixture { word in
            "import SwiftUI\nstruct ContentView: View { var body: some View { Text(\"\(word)\") } }\n#Preview { ContentView() }\n"
        }
        let text = fixture.source("Alive")
        try text.write(to: fixture.file, atomically: true, encoding: .utf8)
        let session = try makeSimulatorSession(root: fixture.root, project: fixture.project, file: fixture.file, current: { text })
        session.setViewport(CGSize(width: 320, height: 200))
        session.refresh()
        let built = await waitUntil(seconds: 420) { session.phase == .ready && session.frame != nil }
        XCTAssertTrue(built, "phase \(session.phase)")

        // Close every preview host app of the Umbra devices, as Simulator's own close would.
        let runner = IDESwiftUIPreviewSubprocessRunner()
        let devices = await runner.run(executable: "/usr/bin/xcrun", arguments: ["simctl", "list", "-j", "devices"], workingDirectory: nil, onOutput: { _ in })
        let udids = IDESimulatorCatalog.devices(fromJSON: devices.output)?
            .filter { $0.name.hasPrefix("Umbra Preview") && $0.isBooted }.map(\.udid) ?? []
        XCTAssertFalse(udids.isEmpty, "a booted Umbra device")
        let apps = await runner.run(executable: "/usr/bin/xcrun", arguments: ["simctl", "listapps", udids[0]], workingDirectory: nil, onOutput: { _ in })
        let hosts = IDESimulatorService.staleHostIdentifiers(listAppsOutput: apps.output, keeping: [])
        for identifier in hosts {
            _ = await runner.run(executable: "/usr/bin/xcrun", arguments: ["simctl", "terminate", udids[0], identifier], workingDirectory: nil, onOutput: { _ in })
        }
        let noticed = await waitUntil(seconds: 10) { if case .failed = session.phase { return true } else { return false } }
        XCTAssertTrue(noticed, "the stopped host is noticed without a request; phase \(session.phase)")

        let started = Date()
        session.lastReloadReset()
        session.refresh()
        let back = await waitUntil(seconds: 120) { session.phase == .ready && session.frame != nil }
        let took = Date().timeIntervalSince(started)
        XCTAssertTrue(back, "phase \(session.phase)\n\(session.log.suffix(15).joined(separator: "\n"))")
        XCTAssertLessThan(took, 60, "a start, not a build")
        XCTAssertFalse(session.log.suffix(15).joined().contains("Building the package"), "no build was needed")
        print("S5a: host started again in \(String(format: "%.1f", took)) s")
        session.stop()
    }

    /// The bug that motivated per-session identities: two windows, one project root. Each has its
    /// own files, socket and app, so neither ends the other's.
    func testTwoSessionsOfOneProjectKeepTheirOwnHosts() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["UMBRA_PREVIEW_INTEGRATION"] == "1",
                          "set UMBRA_PREVIEW_INTEGRATION=1 to run the preview pipeline test")
        let runtimes = await IDESimulatorService().runtimesForTests()
        try XCTSkipIf(runtimes.isEmpty, "no iOS Simulator runtime is installed")
        let fixture = try makeIOSFixture { word in
            "import SwiftUI\nstruct ContentView: View { var body: some View { Text(\"\(word)\") } }\n#Preview { ContentView() }\n"
        }
        var text = fixture.source("First")
        try text.write(to: fixture.file, atomically: true, encoding: .utf8)
        func makeSession(identity: String) throws -> IDESwiftUIPreviewSession {
            let swift = try XCTUnwrap(IDESwiftPMProjectSystem.resolveSwift(environment: nil))
            let (root, project, file) = (fixture.root, fixture.project, fixture.file)
            let context = IDESwiftUIPreviewContext(
                activeFile: { (file, text) },
                package: { _ in IDESwiftUIPreviewPackage(root: root, target: "Shown", buildSystem: .xcode(project: project.path)) },
                ensureTrusted: { _ in true },
                toolchain: { .beside(swift: swift) },
                publishDiagnostics: { _ in },
                bufferText: { _ in nil }
            )
            return IDESwiftUIPreviewSession(context: context, cacheRoot: directory.appendingPathComponent("cache"), identity: identity)
        }
        let one = try makeSession(identity: "aaaa0001")
        let two = try makeSession(identity: "bbbb0002")
        one.setViewport(CGSize(width: 320, height: 200))
        two.setViewport(CGSize(width: 320, height: 200))
        one.refresh()
        let firstUp = await waitUntil(seconds: 420) { one.phase == .ready && one.frame != nil }
        XCTAssertTrue(firstUp, "first: \(one.phase)")
        two.refresh()
        let secondUp = await waitUntil(seconds: 420) { two.phase == .ready && two.frame != nil }
        XCTAssertTrue(secondUp, "second: \(two.phase)\n\(two.log.suffix(15).joined(separator: "\n"))")
        XCTAssertEqual(one.phase, .ready, "the second session did not end the first one's app")

        // The first still answers: an edit reloads into its own app.
        text = fixture.source("Changed by the first window")
        try text.write(to: fixture.file, atomically: true, encoding: .utf8)
        let before = one.frame?.tiffRepresentation
        one.refresh()
        let reloaded = await waitUntil(seconds: 120) { one.phase == .ready && one.frame?.tiffRepresentation != before }
        XCTAssertTrue(reloaded, "first after the second started: \(one.phase)\n\(one.log.suffix(20).joined(separator: "\n"))")
        XCTAssertEqual(two.phase, .ready)
        one.stop()
        two.stop()
    }

    /// A SwiftPM package that declares only iOS, with a resource: built with `--sdk`/`--triple`,
    /// shown on the simulator, and `Bundle.module` finds its bundle (without it in the app the
    /// accessor traps: measured in the S4 spike).
    func testAnIOSOnlyPackageWithResourcesIsPreviewedOnTheSimulator() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["UMBRA_PREVIEW_INTEGRATION"] == "1",
                          "set UMBRA_PREVIEW_INTEGRATION=1 to run the preview pipeline test")
        let runtimes = await IDESimulatorService().runtimesForTests()
        try XCTSkipIf(runtimes.isEmpty, "no iOS Simulator runtime is installed")

        let fm = FileManager.default
        let root = directory.appendingPathComponent("Kit", isDirectory: true)
        let sources = root.appendingPathComponent("Sources/Kit", isDirectory: true)
        try fm.createDirectory(at: sources.appendingPathComponent("Resources"), withIntermediateDirectories: true)
        try """
        // swift-tools-version: 6.0
        import PackageDescription
        let package = Package(
            name: "Kit",
            platforms: [.iOS(.v17)],
            products: [.library(name: "Kit", targets: ["Kit"])],
            targets: [.target(name: "Kit", resources: [.process("Resources")])]
        )
        """.write(to: root.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
        try "hello".write(to: sources.appendingPathComponent("Resources/note.txt"), atomically: true, encoding: .utf8)
        let stateFile = directory.appendingPathComponent("resource.txt")
        let file = sources.appendingPathComponent("Card.swift")
        let text = #"""
        import SwiftUI

        public struct Card: View {
            public init() {}
            public var body: some View {
                VStack {
                    Text("Card")
                    Color(.systemGroupedBackground).frame(height: 40)
                }
                .navigationBarTitleDisplayMode(.inline)
                .onAppear {
                    let found = Bundle.module.url(forResource: "note", withExtension: "txt") != nil
                    try? (found ? "found" : "missing").write(toFile: "\#(stateFile.path)", atomically: true, encoding: .utf8)
                }
            }
        }

        #Preview { NavigationStack { Card() } }
        """#
        try text.write(to: file, atomically: true, encoding: .utf8)

        let swift = try XCTUnwrap(IDESwiftPMProjectSystem.resolveSwift(environment: nil))
        let context = IDESwiftUIPreviewContext(
            activeFile: { (file, text) },
            package: { _ in IDESwiftUIPreviewPackage(root: root, target: "Kit", buildSystem: .swiftPM, platforms: ["ios": "17.0"]) },
            ensureTrusted: { _ in true },
            toolchain: { .beside(swift: swift) },
            publishDiagnostics: { _ in },
            bufferText: { _ in nil }
        )
        let session = IDESwiftUIPreviewSession(context: context, cacheRoot: directory.appendingPathComponent("cache"))
        session.setViewport(CGSize(width: 320, height: 200))
        session.refresh()
        let built = await waitUntil(seconds: 420) { session.phase == .ready && session.frame != nil }
        XCTAssertTrue(built, "phase \(session.phase)\n\(session.log.suffix(30).joined(separator: "\n"))")
        XCTAssertTrue(session.isSimulatorPreview, "a package for iOS only has no Mac to be shown on")
        XCTAssertGreaterThan(session.frameSize.height, session.frameSize.width)
        XCTAssertTrue(session.log.joined().contains("Resource bundles in the app: Kit_Kit.bundle"), session.log.suffix(20).joined(separator: "\n"))
        let found = await waitUntil(seconds: 15) { (try? String(contentsOf: stateFile, encoding: .utf8)) == "found" }
        XCTAssertTrue(found, "Bundle.module in the app: \((try? String(contentsOf: stateFile, encoding: .utf8)) ?? "never ran")")
        saveSnapshot(session.frame, named: "package-ios")
        session.stop()
    }

    /// Input on a real simulator (`docs/SWIFTUI_PREVIEW_IOS_PLAN.md` §3, exit): a button, a switch, a
    /// sheet, a `NavigationLink`, a list of 50 rows and a text field, driven the way the panel drives
    /// them. The app writes its state (and where its controls are) to a file the test reads, so the
    /// assertions are about what the app did, not about pixels.
    func testTapsScrollsAndTypingReachTheAppOnARealSimulator() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["UMBRA_PREVIEW_INTEGRATION"] == "1",
                          "set UMBRA_PREVIEW_INTEGRATION=1 to run the preview pipeline test")
        let runtimes = await IDESimulatorService().runtimesForTests()
        try XCTSkipIf(runtimes.isEmpty, "no iOS Simulator runtime is installed")

        let stateFile = directory.appendingPathComponent("state.txt")
        let fixture = try makeIOSFixture { _ in
            #"""
            import SwiftUI
            import Foundation

            struct ContentView: View {
                @State private var taps = 0
                @State private var on = false
                @State private var sheet = false
                @State private var path: [Int] = []
                @State private var name = ""
                @State private var row = 0
                @State private var lastRow = 0
                @State private var slider = 50.0
                @State private var stepper = 0
                @State private var swiped = 0
                @State private var refreshes = 0
                @State private var picked = "a"
                @State private var tab = 0
                @State private var frames: [String: CGRect] = [:]

                private var summary: String {
                    var lines = ["taps=\(taps)", "on=\(on)", "sheet=\(sheet)", "pushed=\(path.count)",
                                 "name=\(name)", "row=\(row)", "lastRow=\(lastRow)",
                                 "slider=\(Int(slider))", "stepper=\(stepper)", "swiped=\(swiped)",
                                 "refreshes=\(refreshes)", "picked=\(picked)", "tab=\(tab)"]
                    for (key, f) in frames.sorted(by: { $0.key < $1.key }) {
                        lines.append("frame.\(key)=\(Int(f.minX)),\(Int(f.minY)),\(Int(f.width)),\(Int(f.height))")
                    }
                    return lines.joined(separator: "\n")
                }

                private func mark(_ id: String) -> some ViewModifier { Mark(id: id, frames: $frames) }

                var body: some View {
                    TabView(selection: $tab) {
                        NavigationStack(path: $path) {
                        List {
                            Button("Tap me") { taps += 1 }.modifier(mark("tap"))
                            Toggle("Switch", isOn: $on).modifier(mark("switch"))
                            Button("Show sheet") { sheet = true }.modifier(mark("sheet"))
                            NavigationLink("Push", value: 1).modifier(mark("push"))
                            TextField("Name", text: $name).modifier(mark("field"))
                            Slider(value: $slider, in: 0...100).modifier(mark("slider"))
                            Stepper("Count \(stepper)", value: $stepper).modifier(mark("stepper"))
                            Text("Swipe me").swipeActions { Button("Delete") { swiped += 1 } }.modifier(mark("swipe"))
                            Picker("Pick", selection: $picked) {
                                Text("a").tag("a"); Text("b").tag("b"); Text("c").tag("c")
                            }.pickerStyle(.menu).modifier(mark("picker"))
                            ForEach(0..<50, id: \.self) { i in
                                Button("Row \(i)") { row = i + 1 }
                                    .onAppear { lastRow = max(lastRow, i) }
                                    .modifier(mark("row\(i)"))
                            }
                        }
                        .navigationTitle("Input")
                        .refreshable { refreshes += 1 }
                        .navigationDestination(for: Int.self) { _ in Text("Detail") }
                        .sheet(isPresented: $sheet) {
                            Button("Close") { sheet = false }.padding(40).modifier(mark("close"))
                        }
                        }
                        .tabItem { Label("Home", systemImage: "house") }.tag(0)
                        Text("Second").tabItem { Label("Other", systemImage: "star") }.tag(1)
                    }
                    .onAppear { save() }
                    .onChange(of: summary) { save() }
                }

                private func save() {
                    try? summary.write(toFile: "\#(stateFile.path)", atomically: true, encoding: .utf8)
                }
            }

            struct Mark: ViewModifier {
                let id: String
                @Binding var frames: [String: CGRect]
                func body(content: Content) -> some View {
                    content.onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frames[id] = $0 }
                }
            }

            #Preview { ContentView() }
            """#
        }
        let text = fixture.source("")
        try text.write(to: fixture.file, atomically: true, encoding: .utf8)
        let session = try makeSimulatorSession(root: fixture.root, project: fixture.project, file: fixture.file, current: { text })
        session.setViewport(CGSize(width: 320, height: 200))
        session.refresh()
        let built = await waitUntil(seconds: 420) { session.phase == .ready && session.frame != nil }
        XCTAssertTrue(built, "phase \(session.phase)\n\(session.log.suffix(30).joined(separator: "\n"))")

        func state() -> [String: String] {
            guard let text = try? String(contentsOf: stateFile, encoding: .utf8) else { return [:] }
            var result: [String: String] = [:]
            for line in text.split(separator: "\n") {
                let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
                if parts.count == 2 { result[parts[0]] = parts[1] }
            }
            return result
        }
        func frame(_ id: String) -> CGRect? {
            let numbers = state()["frame." + id]?.split(separator: ",").compactMap { Double($0) }
            guard let n = numbers, n.count == 4 else { return nil }
            return CGRect(x: n[0], y: n[1], width: n[2], height: n[3])
        }
        func center(_ id: String, dx: Double = 0.5) -> CGPoint? {
            frame(id).map { CGPoint(x: $0.minX + $0.width * dx, y: $0.midY) }
        }
        func eventually(_ what: String, _ condition: @MainActor () -> Bool) async {
            let ok = await waitUntil(seconds: 15, condition)
            XCTAssertTrue(ok, "\(what): \(state())")
        }

        await eventually("the app reports where its controls are") { frame("tap") != nil && frame("row0") != nil }

        // A button, a switch (by its label: the row's text side), a field.
        session.click(at: try XCTUnwrap(center("tap")))
        await eventually("a tap on a button runs its action") { state()["taps"] == "1" }
        session.click(at: try XCTUnwrap(center("switch", dx: 0.5)))
        await eventually("a tap on a toggle's row flips it") { state()["on"] == "true" }

        // A sheet: it is drawn, and a button inside it is reachable.
        let beforeSheet = session.frame?.tiffRepresentation
        session.click(at: try XCTUnwrap(center("sheet")))
        await eventually("the sheet is presented") { state()["sheet"] == "true" }
        await eventually("the frame shows it") { session.frame?.tiffRepresentation != beforeSheet }
        saveSnapshot(session.frame, named: "input-sheet")
        await eventually("the sheet's button is placed") { frame("close") != nil }
        session.click(at: try XCTUnwrap(center("close")))
        await eventually("a button inside the sheet dismisses it") { state()["sheet"] == "false" }

        // Text: focus by tap, type, delete.
        session.click(at: try XCTUnwrap(center("field")))
        try await Task.sleep(for: .milliseconds(600))
        session.type("hello")
        await eventually("typing reaches the focused field") { state()["name"] == "hello" }
        session.perform(command: "deleteBackward:")
        await eventually("an editing command reaches it too") { state()["name"] == "hell" }

        // A slider follows a drag, a stepper steps by the half that is pressed.
        let sliderFrame = try XCTUnwrap(frame("slider"))
        session.drag(
            from: CGPoint(x: sliderFrame.minX + sliderFrame.width * 0.1, y: sliderFrame.midY),
            to: CGPoint(x: sliderFrame.minX + sliderFrame.width * 0.8, y: sliderFrame.midY)
        )
        await eventually("a drag along a slider moves it") { (Int(state()["slider"] ?? "0") ?? 0) > 65 }
        let stepperFrame = try XCTUnwrap(frame("stepper"))
        session.click(at: CGPoint(x: stepperFrame.maxX - 35, y: stepperFrame.midY))
        await eventually("the trailing half of a stepper adds") { state()["stepper"] == "1" }
        session.click(at: CGPoint(x: stepperFrame.maxX - 99, y: stepperFrame.midY))
        await eventually("the leading half subtracts") { state()["stepper"] == "0" }

        // A tab by its label, from the accessibility tree; and back to the first.
        let tabItems = await session.accessibilityElements()
        let other = try XCTUnwrap(tabItems.last { $0.label == "Other" }, "the tab bar's item: \(tabItems.map(\.label))")
        session.click(at: other.center)
        await eventually("a tap on a tab item selects it") { state()["tab"] == "1" }
        let afterTab = await session.accessibilityElements()
        let home = try XCTUnwrap(afterTab.last { $0.label == "Home" })
        session.click(at: home.center)
        await eventually("and back") { state()["tab"] == "0" }

        // A menu: the tap opens it in the frame, the next one chooses an item where it is drawn.
        session.click(at: try XCTUnwrap(center("picker")))
        try await Task.sleep(for: .milliseconds(700))
        saveSnapshot(session.frame, named: "input-menu-open")
        let menuItems = await session.accessibilityElements()
        let itemB = try XCTUnwrap(menuItems.first { $0.label == "b" }, "an open menu's item: \(menuItems.map(\.label))")
        session.click(at: itemB.center)
        await eventually("a tap on a menu item chooses it") { state()["picked"] == "b" }

        // A sideways drag on a row with swipe actions offers them; choosing one runs it.
        var offered: (point: CGPoint, names: [String])?
        session.swipeActionsHandler = { point, names in offered = (point, names) }
        let swipeFrame = try XCTUnwrap(frame("swipe"))
        session.drag(
            from: CGPoint(x: swipeFrame.maxX - 60, y: swipeFrame.midY),
            to: CGPoint(x: swipeFrame.maxX - 220, y: swipeFrame.midY)
        )
        await eventually("a swipe offers the row's actions") { offered?.names == ["Delete"] }
        session.perform(customAction: "Delete", at: try XCTUnwrap(offered).point)
        await eventually("the chosen action runs") { state()["swiped"] == "1" }

        // Pulling a list down at its top refreshes it.
        session.drag(from: CGPoint(x: 100, y: 320), to: CGPoint(x: 100, y: 620))
        await eventually("pull to refresh") { state()["refreshes"] == "1" }

        // Scrolling: by the wheel, and by dragging; lazy rows appear and can then be tapped.
        let lastBefore = Int(state()["lastRow"] ?? "0") ?? 0
        let anchor = CGPoint(x: session.frameSize.width / 2, y: session.frameSize.height / 2)
        session.scroll(at: anchor, dx: 0, dy: 800)
        await eventually("a scroll brings later rows in") { (Int(state()["lastRow"] ?? "0") ?? 0) > lastBefore + 8 }
        let visible = try XCTUnwrap((0..<50).first { i in
            frame("row\(i)").map { $0.midY > 160 && $0.midY < Double(session.frameSize.height) - 120 } ?? false
        }, "a row on screen after the scroll")
        let before = try XCTUnwrap(frame("row\(visible)")).minY
        session.drag(from: CGPoint(x: anchor.x, y: anchor.y + 150), to: CGPoint(x: anchor.x, y: anchor.y - 100))
        await eventually("a drag moves the list with the pointer") {
            frame("row\(visible)").map { $0.minY < before - 150 } ?? false
        }
        let tapped = try XCTUnwrap((0..<50).first { i in
            frame("row\(i)").map { $0.midY > 160 && $0.midY < Double(session.frameSize.height) - 120 } ?? false
        })
        session.click(at: try XCTUnwrap(center("row\(tapped)")))
        await eventually("a row that scrolled into view can be tapped") { state()["row"] == "\(tapped + 1)" }
        saveSnapshot(session.frame, named: "input-scrolled")

        // A NavigationLink last: the list is no longer under the pointer afterwards.
        session.scroll(at: anchor, dx: 0, dy: -4000)
        await eventually("back at the top") { (frame("push")?.midY ?? 9999) < 400 }
        session.click(at: try XCTUnwrap(center("push")))
        await eventually("a NavigationLink pushes") { state()["pushed"] == "1" }
        saveSnapshot(session.frame, named: "input-pushed")
        // The back button is found by what it says, then tapped where it is.
        try await Task.sleep(for: .milliseconds(700))
        let backItems = await session.accessibilityElements()
        let back = try XCTUnwrap(backItems.first { $0.label == "Input" }, "the back button: \(backItems.map(\.label))")
        session.click(at: back.center)
        await eventually("the back button pops the stack") { state()["pushed"] == "0" }
        session.stop()
    }

    /// A project of the developer's own, on a real simulator:
    /// `UMBRA_PREVIEW_IOS_PROJECT=<.xcodeproj> UMBRA_PREVIEW_IOS_FILE=<a swift file> UMBRA_PREVIEW_IOS_TARGET=<target>`
    /// (with `UMBRA_PREVIEW_SNAPSHOTS=<dir>` to keep the frame). The project is copied first, so
    /// nothing of it is touched.
    func testAnExistingIOSProjectIsPreviewed() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let projectPath = environment["UMBRA_PREVIEW_IOS_PROJECT"], let filePath = environment["UMBRA_PREVIEW_IOS_FILE"],
              let target = environment["UMBRA_PREVIEW_IOS_TARGET"] else {
            throw XCTSkip("set UMBRA_PREVIEW_IOS_PROJECT, _FILE and _TARGET to preview a project of your own")
        }
        let project = URL(fileURLWithPath: projectPath)
        // Copy the folder that holds the project, so build products and the preview's edits stay out of it.
        let source = project.deletingLastPathComponent()
        let copy = directory.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.copyItem(at: source, to: copy)
        let relative = String(filePath.dropFirst(source.path.count))
        let file = copy.appendingPathComponent(relative)
        let text = try String(contentsOf: file, encoding: .utf8)
        let projectCopy = copy.appendingPathComponent(project.lastPathComponent)

        let swift = try XCTUnwrap(IDESwiftPMProjectSystem.resolveSwift(environment: nil))
        let context = IDESwiftUIPreviewContext(
            activeFile: { (file, text) },
            package: { _ in IDESwiftUIPreviewPackage(root: copy, target: target, buildSystem: .xcode(project: projectCopy.path)) },
            ensureTrusted: { _ in true },
            toolchain: { .beside(swift: swift) },
            publishDiagnostics: { _ in },
            bufferText: { _ in nil }
        )
        let session = IDESwiftUIPreviewSession(context: context, cacheRoot: directory.appendingPathComponent("cache"))
        session.setViewport(CGSize(width: 320, height: 200))
        session.refresh()
        let built = await waitUntil(seconds: 600) {
            if case .failed = session.phase { return true }
            return session.phase == .ready && session.frame != nil
        }
        saveSnapshot(session.frame, named: "ios-project")
        XCTAssertTrue(built && session.phase == .ready, "phase \(session.phase)\n\(session.log.suffix(40).joined(separator: "\n"))")
        // `UMBRA_PREVIEW_HOLD=<seconds>` keeps the app running, to compare it with
        // `xcrun simctl io <device> screenshot` (what the simulator itself shows).
        if let hold = environment["UMBRA_PREVIEW_HOLD"].flatMap(Double.init) { try await Task.sleep(for: .seconds(hold)) }
        session.stop()
    }

    /// `UMBRA_PREVIEW_SNAPSHOTS=<dir>` keeps the frames as PNGs, as `UMBRA_VIEW_SNAPSHOTS` does for views.
    private func saveSnapshot(_ image: NSImage?, named name: String) {
        guard let folder = ProcessInfo.processInfo.environment["UMBRA_PREVIEW_SNAPSHOTS"], let image,
              let tiff = image.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])
        else { return }
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try? png.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
    }
}

extension IDESimulatorService {
    /// The iOS runtimes this Mac has, for tests that skip without one.
    fileprivate func runtimesForTests() async -> [IDESimulatorRuntime] {
        let result = await IDESwiftUIPreviewSubprocessRunner().run(
            executable: "/usr/bin/xcrun", arguments: ["simctl", "list", "-j", "runtimes"], workingDirectory: nil, onOutput: { _ in }
        )
        return IDESimulatorCatalog.runtimes(fromJSON: result.output) ?? []
    }
}
