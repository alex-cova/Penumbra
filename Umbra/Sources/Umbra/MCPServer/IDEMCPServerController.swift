import Foundation
import MCP
import UmbraMCPSupport

/// App-wide lifecycle coordinator for Umbra's embedded IDE MCP Server.
/// Off by default; persisted in `UserDefaults`, listens on `127.0.0.1` only when enabled,
/// and publishes its port + Bearer token to `mcp-server.json` (`0600`) for `umbra-mcp`.
@MainActor @Observable
final class IDEMCPServerController {
    static let shared = IDEMCPServerController()

    private enum Keys {
        static let enabled = "com.umbra.editor.mcpServerEnabled"
        static let port = "com.umbra.editor.mcpServerPort"
        static let allowEdits = "com.umbra.editor.mcpServerAllowEdits"
        static let allowBuilds = "com.umbra.editor.mcpServerAllowBuilds"
    }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let provider: any IDEMCPWorkspaceProvider
    @ObservationIgnored private let discoveryURLProvider: () -> URL
    @ObservationIgnored private let taskManager = TaskManager()
    @ObservationIgnored private var httpServer: IDEMCPHTTPServer?
    @ObservationIgnored private var lifecycleTask: Task<Void, Never>?

    var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            defaults.set(isEnabled, forKey: Keys.enabled)
            syncServerState()
        }
    }

    /// `0` means automatic ephemeral port; `1024...65535` binds a fixed loopback port.
    var configuredPort: Int {
        didSet {
            let clamped = Self.clampPort(configuredPort)
            if clamped != configuredPort {
                configuredPort = clamped
                return
            }
            guard configuredPort != oldValue else { return }
            defaults.set(configuredPort, forKey: Keys.port)
            if isEnabled {
                restart()
            }
        }
    }

    var allowEdits: Bool {
        didSet {
            guard allowEdits != oldValue else { return }
            defaults.set(allowEdits, forKey: Keys.allowEdits)
            pushPermissions()
        }
    }

    var allowBuilds: Bool {
        didSet {
            guard allowBuilds != oldValue else { return }
            defaults.set(allowBuilds, forKey: Keys.allowBuilds)
            pushPermissions()
        }
    }

    private(set) var status: IDEMCPServerStatus = .stopped
    private(set) var activeSessionCount: Int = 0
    private(set) var currentToken: String?

    var permissions: IDEMCPServerPermissions {
        IDEMCPServerPermissions(allowEdits: allowEdits, allowBuilds: allowBuilds)
    }

    var discoveryFileURL: URL { discoveryURLProvider() }

    init(
        defaults: UserDefaults = .standard,
        provider: any IDEMCPWorkspaceProvider = IDEMCPWindowWorkspaceProvider(),
        discoveryURLProvider: @escaping () -> URL = {
            UmbraMCPDiscoveryStore.defaultFileURL(directory: IDESharedServices.testStoreDirectory)
        }
    ) {
        self.defaults = defaults
        self.provider = provider
        self.discoveryURLProvider = discoveryURLProvider
        self.isEnabled = defaults.bool(forKey: Keys.enabled)
        self.configuredPort = Self.clampPort(defaults.integer(forKey: Keys.port))
        self.allowEdits = defaults.bool(forKey: Keys.allowEdits)
        self.allowBuilds = defaults.bool(forKey: Keys.allowBuilds)
    }

    func startIfEnabled() {
        guard isEnabled else { return }
        syncServerState()
    }

    func restart() {
        enqueueLifecycle { [weak self] in
            await self?.stopInternal()
            if self?.isEnabled == true {
                await self?.startInternal()
            }
        }
    }

    func stopNow() async {
        lifecycleTask?.cancel()
        lifecycleTask = nil
        await stopInternal()
    }

    /// Synchronous best-effort cleanup on app termination (`applicationWillTerminate`).
    func applicationWillTerminate() {
        lifecycleTask?.cancel()
        lifecycleTask = nil
        let url = discoveryFileURL
        UmbraMCPDiscoveryStore.remove(at: url, matchingPID: ProcessInfo.processInfo.processIdentifier)
        if let server = httpServer {
            httpServer = nil
            status = .stopped
            activeSessionCount = 0
            let semaphore = DispatchSemaphore(value: 0)
            Task.detached {
                await server.stop()
                semaphore.signal()
            }
            _ = semaphore.wait(timeout: .now() + .seconds(2))
        }
    }

    func rotateToken() {
        enqueueLifecycle { [weak self] in
            guard let self, let server = self.httpServer else { return }
            do {
                let newToken = try UmbraMCPDiscoveryStore.generateToken()
                await server.router.rotateToken(to: newToken)
                self.currentToken = newToken
                let descriptor = UmbraMCPEndpointDescriptor(
                    endpoint: server.endpointURLString,
                    token: newToken
                )
                try UmbraMCPDiscoveryStore.write(descriptor, to: self.discoveryFileURL)
            } catch {
                self.status = .failed("Failed to rotate token: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Client Config Snippets

    /// Path to the bundled `umbra-mcp` CLI binary when running from `Umbra.app`, else `/Applications/Umbra.app/Contents/MacOS/umbra-mcp`.
    static func stdioBridgeExecutablePath() -> String {
        if let bundled = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("umbra-mcp"),
           FileManager.default.isExecutableFile(atPath: bundled.path)
        {
            return bundled.path
        }
        return "/Applications/Umbra.app/Contents/MacOS/umbra-mcp"
    }

    func stdioClientConfigJSON() -> String {
        let command = Self.stdioBridgeExecutablePath()
        let obj: [String: Any] = [
            "mcpServers": [
                "umbra": [
                    "command": command,
                ],
            ],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: data, encoding: .utf8)
        else { return "" }
        return text
    }

    func httpClientConfigJSON() -> String? {
        guard case .running(_, let endpoint) = status, let token = currentToken else { return nil }
        let obj: [String: Any] = [
            "mcpServers": [
                "umbra": [
                    "type": "http",
                    "url": endpoint,
                    "headers": [
                        "Authorization": "Bearer \(token)",
                    ],
                ],
            ],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: data, encoding: .utf8)
        else { return nil }
        return text
    }

    // MARK: - Internals

    private func syncServerState() {
        enqueueLifecycle { [weak self] in
            guard let self else { return }
            if self.isEnabled {
                if self.httpServer == nil {
                    await self.startInternal()
                }
            } else {
                await self.stopInternal()
            }
        }
    }

    private func pushPermissions() {
        let snapshot = permissions
        guard let server = httpServer else { return }
        Task {
            await server.router.updatePermissions(snapshot)
        }
    }

    private func enqueueLifecycle(_ work: @escaping @MainActor () async -> Void) {
        let previous = lifecycleTask
        lifecycleTask = Task { @MainActor in
            await previous?.value
            guard !Task.isCancelled else { return }
            await work()
        }
    }

    private func startInternal() async {
        guard httpServer == nil else { return }
        do {
            let token = try UmbraMCPDiscoveryStore.generateToken()
            let server = try await IDEMCPHTTPServer.start(
                requestedPort: configuredPort,
                token: token,
                permissions: permissions,
                provider: provider,
                taskManager: taskManager
            ) { [weak self] count in
                Task { @MainActor [weak self] in
                    self?.activeSessionCount = count
                }
            }
            let descriptor = UmbraMCPEndpointDescriptor(
                endpoint: server.endpointURLString,
                token: token
            )
            try UmbraMCPDiscoveryStore.write(descriptor, to: discoveryFileURL)
            httpServer = server
            currentToken = token
            activeSessionCount = 0
            status = .running(port: server.port, endpoint: server.endpointURLString)
        } catch {
            status = .failed(error.localizedDescription)
        }
    }

    private func stopInternal() async {
        let server = httpServer
        httpServer = nil
        currentToken = nil
        activeSessionCount = 0
        status = .stopped
        UmbraMCPDiscoveryStore.remove(at: discoveryFileURL, matchingPID: ProcessInfo.processInfo.processIdentifier)
        if let server {
            await server.stop()
        }
    }

    private static func clampPort(_ port: Int) -> Int {
        if port == 0 { return 0 }
        return min(max(port, 1024), 65535)
    }
}
