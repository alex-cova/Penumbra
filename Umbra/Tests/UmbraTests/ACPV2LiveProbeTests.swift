import AgentKit
import Foundation
import XCTest
@testable import Umbra

/// P2.4: which ACP protocol version each installed agent answers when asked for 2. Opt-in:
/// `UMBRA_LIVE_ACP_V2=1`. It starts each agent the way Umbra would, sends one `initialize` that asks for
/// protocol 2 and closes it: no session, no sign-in, no prompt, so nothing is billed and nothing lands in
/// the provider's history. Logs version and capability names only. With `UMBRA_ACP_V2_FIXTURE_DIR=<folder>`
/// each answer is also written there as `v2-initialize-<preset>.json` (paths in it replaced by `~`).
@MainActor
final class ACPV2LiveProbeTests: XCTestCase, @unchecked Sendable {
    func testEveryInstalledAgentAnswersWhichVersion() async throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["UMBRA_LIVE_ACP_V2"] == "1", "Starts the installed ACP agents; set UMBRA_LIVE_ACP_V2=1 to run")
        let environment = AgentCommandEnvironment.make(javaHome: nil, loginPath: await IDELoginShellPath.shared.entries())
        let store = IDEACPAdapterStore(root: IDEACPAdapterStore.defaultRoot)
        let fixtureDir = env["UMBRA_ACP_V2_FIXTURE_DIR"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
        var probed = 0
        for preset in IDEACPRegistry.presets {
            let definition = IDEACPDefinition(
                name: preset.name, command: preset.recordedLauncher.command, args: preset.recordedLauncher.args,
                presetID: preset.id, launchMode: .auto)
            let active = definition.adapterEntry.flatMap { store.activeInstall($0.id) }
            guard case .launch(let launch) = IDEACPLaunchResolver.resolve(
                definition: definition, entry: definition.adapterEntry, active: active, pathValue: environment["PATH"] ?? "")
            else { print("V2-PROBE \(preset.id) unavailable"); continue }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("acp-v2-probe-\(UUID())")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let transport = IDEACPTransport(
                definition: definition, launch: launch, workingDirectory: folder, environment: environment, leases: .shared)
            let outcome = await ACPVersionProbe.run(transport: transport, timeout: .seconds(30))
            await transport.close()
            await transport.waitForExit()
            probed += 1
            switch outcome {
            case .accepted(let version, let response), .answeredLower(let version, let response),
                 .claimedWithoutShape(let version, let response):
                let agent = response["info"] ?? response["agentInfo"]
                let names = ACPVersionProbe.capabilityNames(in: response).joined(separator: ",")
                let label: String
                switch outcome {
                case .accepted: label = "accepted"
                case .claimedWithoutShape: label = "claimed-v\(version)-in-v1-shape"
                default: label = "answered-lower"
                }
                print("V2-PROBE \(preset.id) \(label) version=\(version) agent=\(agent?["name"]?.stringValue ?? "?")/\(agent?["version"]?.stringValue ?? "?") capabilities=\(names)")
                if let fixtureDir, let text = try? response.serialized() {
                    try FileManager.default.createDirectory(at: fixtureDir, withIntermediateDirectories: true)
                    let scrubbed = text.replacingOccurrences(of: NSHomeDirectory(), with: "~")
                    try scrubbed.write(
                        to: fixtureDir.appendingPathComponent("v2-initialize-\(preset.id).json"), atomically: true, encoding: .utf8)
                }
            case .rejected(let requested, let supported, _):
                print("V2-PROBE \(preset.id) rejected requested=\(requested.map(String.init) ?? "?") supported=\(supported)")
            case .failed(let reason):
                print("V2-PROBE \(preset.id) failed \(IDEACPSecretScrubber.scrub(String(reason.prefix(160))))")
            }
        }
        print("V2-PROBE probed=\(probed)")
    }
}
