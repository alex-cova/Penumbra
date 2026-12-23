import Foundation
import SubprocessKit
import SwiftIntelligence

/// Run and Debug of an iOS application in the Simulator, and the destination its tests run on. The
/// device is Umbra's own (`IDESimulatorService`), shut down when idle like the preview's.
extension IDEXcodeRunProvider {
    // MARK: Platform

    /// Which platform `target` is configured for. Asked of the target, not of a scheme: with a scheme
    /// `xcodebuild` picks a destination first, which can answer for the Mac. Read-only.
    func platform(of target: String) async -> XcodeTestCommand.Platform {
        guard let model = xcode.model, let root = xcode.rootURL,
              let xcodebuild = IDEXcodeProjectSystem.resolveXcodebuild(environment: xcode.launchEnvironment) else { return .mac }
        var request = SubprocessRequest(
            executable: xcodebuild,
            arguments: XcodeTestCommand.targetSettingsArguments(project: model.project(of: target), target: target))
        request.workingDirectory = root
        request.environment = xcode.launchEnvironment ?? ProcessInfo.processInfo.environment
        request.timeout = .seconds(120)
        guard let result = try? await SubprocessRunner.run(request) else { return .mac }
        return XcodeTestCommand.platform(from: Data(result.stdout.text.utf8), target: target)
    }

    /// A booted device for iOS `minimum` or later, as an `xcodebuild` destination.
    func simulatorDevice(minimum: String?, progress: @escaping @Sendable (String) -> Void) async throws -> IDESimulatorTarget {
        let target = try await simulator.prepare(IDESimulatorRequest(minimumVersion: minimum), progress: progress)
        try await simulator.boot(target)
        return target
    }

    static func destination(for device: IDESimulatorTarget) -> String {
        "platform=iOS Simulator,id=\(device.device.udid)"
    }

    /// Brings Simulator.app forward on `device`: `simctl` alone runs the app with no window.
    private func showSimulator(_ device: IDESimulatorTarget) {
        guard showsSimulatorWindow else { return }
        var request = SubprocessRequest(
            executable: "/usr/bin/open", arguments: ["-a", "Simulator", "--args", "-CurrentDeviceUDID", device.device.udid])
        request.timeout = .seconds(20)
        Task { [request] in _ = try? await SubprocessRunner.run(request) }
    }

    /// The program's variables reach an app in the Simulator under this prefix.
    static func simulatorEnvironment(_ variables: [String: String]) -> [String: String] {
        Dictionary(uniqueKeysWithValues: variables.map { ("SIMCTL_CHILD_" + $0.key, $0.value) })
    }

    // MARK: Run

    /// `simctl launch --console-pty` as the Run tab's process: its output is the app's, and Stop's
    /// signal reaches the app.
    func startSimulatorApp(_ target: String, product: XcodeTestCommand.Product, device: IDESimulatorTarget) {
        guard let workspace, let root = xcode.rootURL, let key = launchKey(target) else { return }
        guard let app = product.product, let bundle = product.bundleIdentifier else {
            workspace.reportRunProblem("\(target) built no app to install.")
            return
        }
        let configurationID = configurationIDs[key] ?? UUID()
        configurationIDs[key] = configurationID
        let settings = launchSettings(for: target)
        let environment = (xcode.launchEnvironment ?? ProcessInfo.processInfo.environment)
            .merging(Self.simulatorEnvironment(settings.environmentVariables)) { _, new in new }
        let udid = device.device.udid
        let arguments = ["simctl", "launch", "--console-pty", "--terminate-running-process", udid, bundle]
            + settings.programArguments
        let simulator = simulator
        _ = workspace.runs.start(IDERunRequest(
            id: configurationID, title: target, providerID: id, payload: ProgramPayload(target: target),
            allowsMultipleInstances: false,
            prepare: { [weak self] session in
                session.appendNote("Installing on \(device.device.name)…")
                Task {
                    await simulator.lease(device)
                    session.onFinished = { _ in Task { await simulator.release(device) } }
                    do {
                        try await simulator.install(bundlePath: app.path, on: device)
                    } catch {
                        session.fail(error.localizedDescription)
                        return
                    }
                    self?.showSimulator(device)
                    session.start(IDEProcessLaunch(
                        executable: URL(fileURLWithPath: "/usr/bin/xcrun"), arguments: arguments,
                        workingDirectory: root, environment: environment,
                        displayCommand: "simctl launch \(bundle)"
                    ))
                }
            }
        ))
        workspace.showRunTab()
    }

    // MARK: Debug

    /// Installs, launches the app stopped, and attaches `lldb-dap` to it.
    func debugSimulatorApp(_ target: String, product: XcodeTestCommand.Product, device: IDESimulatorTarget, userPath: String?) {
        guard let workspace else { return }
        guard let app = product.product, let bundle = product.bundleIdentifier else {
            workspace.debugger.dap.noteFailure("\(target) built no app to install.")
            return
        }
        let settings = launchSettings(for: target)
        let lines = workspace.debugger.enabledLineBreakpointsByPath()
        let udid = device.device.udid
        let simulator = simulator
        Task { [weak self] in
            guard let adapter = await LLDBDAPAdapter.discover(userPath: userPath) else {
                workspace.debugger.dap.noteFailure("lldb-dap was not found.")
                return
            }
            await simulator.lease(device)
            do {
                try await simulator.install(bundlePath: app.path, on: device)
            } catch {
                await simulator.release(device)
                workspace.debugger.dap.noteFailure(error.localizedDescription)
                return
            }
            var request = SubprocessRequest(
                executable: "/usr/bin/xcrun",
                arguments: ["simctl", "launch", "--wait-for-debugger", "--terminate-running-process", udid, bundle]
                    + settings.programArguments)
            request.environment = ProcessInfo.processInfo.environment
                .merging(Self.simulatorEnvironment(settings.environmentVariables)) { _, new in new }
            request.timeout = .seconds(60)
            let output = try? await SubprocessRunner.run(request).stdout.text
            guard let processID = output.flatMap(Self.processID(fromLaunch:)) else {
                await simulator.release(device)
                workspace.debugger.dap.noteFailure("The Simulator did not start \(target).")
                return
            }
            self?.showSimulator(device)
            await workspace.debugger.dap.attach(
                adapterPath: adapter, processID: processID, name: target, lineBreakpoints: lines,
                onDetach: {
                    // We started the app, so ending the session ends it.
                    Task {
                        var terminate = SubprocessRequest(
                            executable: "/usr/bin/xcrun", arguments: ["simctl", "terminate", udid, bundle])
                        terminate.timeout = .seconds(30)
                        _ = try? await SubprocessRunner.run(terminate)
                        await simulator.release(device)
                    }
                })
        }
    }

    /// The pid from `simctl launch`'s `com.example.App: 1234`.
    nonisolated static func processID(fromLaunch output: String) -> Int32? {
        output.split(whereSeparator: \.isNewline).last
            .flatMap { $0.split(separator: ":").last }
            .flatMap { Int32($0.trimmingCharacters(in: .whitespaces)) }
    }
}
