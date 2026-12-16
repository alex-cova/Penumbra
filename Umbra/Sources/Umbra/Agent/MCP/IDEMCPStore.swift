import AgentKit
import CryptoKit
import Foundation
import Observation
import SwiftUI
// swiftlint:disable file_length

/// A server the user added in Settings: either a local program (a command line whose secret
/// environment values are in the Keychain) or a hosted streamable HTTP endpoint (a URL whose secret
/// header values are in the Keychain). Exactly one of the two halves is set.
struct IDEMCPServerEntry: Equatable, Identifiable, Sendable {
    var id: UUID
    var name: String
    var command: String
    var args: [String]
    /// Names of the environment variables whose values are in the Keychain.
    var envKeys: [String]
    /// A hosted endpoint. Set for a remote server; a local server leaves it nil.
    var url: String?
    /// Names of the HTTP headers whose values are in the Keychain.
    var headerKeys: [String]

    init(
        id: UUID = UUID(), name: String, command: String = "", args: [String] = [], envKeys: [String] = [],
        url: String? = nil, headerKeys: [String] = []
    ) {
        self.id = id
        self.name = name
        self.command = command
        self.args = args
        self.envKeys = envKeys
        self.url = url
        self.headerKeys = headerKeys
    }

    var isRemote: Bool { url != nil }

    var displayName: String {
        if !name.isEmpty {
            return name
        }
        return url ?? command
    }
    var commandLine: String { ([command] + args).joined(separator: " ") }
    /// What Settings shows: the URL for a remote server, the command line for a local one.
    var displayEndpoint: String { url ?? commandLine }
}

extension IDEMCPServerEntry: Codable {
    private enum CodingKeys: String, CodingKey {
        case id, name, command, args, envKeys, url, headerKeys
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        command = try values.decodeIfPresent(String.self, forKey: .command) ?? ""
        args = try values.decodeIfPresent([String].self, forKey: .args) ?? []
        envKeys = try values.decodeIfPresent([String].self, forKey: .envKeys) ?? []
        url = try values.decodeIfPresent(String.self, forKey: .url)
        headerKeys = try values.decodeIfPresent([String].self, forKey: .headerKeys) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encode(name, forKey: .name)
        try values.encode(command, forKey: .command)
        try values.encode(args, forKey: .args)
        try values.encode(envKeys, forKey: .envKeys)
        try values.encodeIfPresent(url, forKey: .url)
        try values.encode(headerKeys, forKey: .headerKeys)
    }
}

/// A tool a server offered the last time it started, kept so Settings can list it before the next start.
struct IDEMCPKnownTool: Codable, Equatable, Identifiable, Sendable {
    /// The server's own name for the tool.
    var name: String
    /// Estimated tokens it adds to every request while it is listed.
    var tokens: Int
    /// The first line of the server's description.
    var summary: String

    var id: String { name }
}

/// How a server's tools reach the model.
enum IDEMCPLoading: String, CaseIterable, Identifiable, Sendable {
    /// Listed in every request unless the server is big, then reached by search.
    case automatic
    /// Always listed.
    case listed
    /// Never listed: found with `tool_search` and run with `tool_call`.
    case search

    var id: String { rawValue }

    var title: String {
        switch self {
        case .automatic:
            "Automatic"
        case .listed:
            "Always listed"
        case .search:
            "Search on demand"
        }
    }
}

/// What the user told Umbra about MCP servers: the ones they added, which of those are switched on, and
/// which servers a project file asked for that they said yes or no to. Kept on this Mac; environment
/// values are in the Keychain, never in `UserDefaults`.
@MainActor
@Observable
final class IDEMCPStore {
    private let defaults: UserDefaults
    private let keyStore: any IDEAgentKeyStore

    var servers: [IDEMCPServerEntry] { didSet { persistServers() } }
    /// "Use" is the consent to run an added server.
    private(set) var enabledIDs: Set<UUID> { didSet { defaults.set(enabledIDs.map(\.uuidString).sorted(), forKey: Keys.enabled) } }
    /// Fingerprints of project-file servers the user allowed or refused. A server that changes in any
    /// way (command, arguments, environment) has a new fingerprint and is asked about again.
    private(set) var trusted: Set<String> { didSet { defaults.set(trusted.sorted(), forKey: Keys.trusted) } }
    private(set) var declined: Set<String> { didSet { defaults.set(declined.sorted(), forKey: Keys.declined) } }
    /// Tools the user hid, by the server's name then the tool's own name. A hidden tool is not in any
    /// request and cannot be called.
    private(set) var hiddenTools: [String: [String]] { didSet { persist(hiddenTools, Keys.hidden) } }
    /// What each server offered when it last started, for the Settings list.
    private(set) var knownTools: [String: [IDEMCPKnownTool]] { didSet { persist(knownTools, Keys.known) } }
    /// Servers whose resources the model may list and read, as `grantKey`s: off unless the user turns
    /// it on for exactly that server from exactly that origin.
    private(set) var resourceGrants: Set<String> { didSet { defaults.set(resourceGrants.sorted(), forKey: Keys.resources) } }
    /// Counts sign-ins and sign-outs by credential key, so a hub that used the old state restarts.
    private(set) var signInGenerations: [String: Int] = [:]
    /// One per credential for every window, so two of them do not refresh the same token at once.
    @ObservationIgnored private var authorizers: [String: MCPOAuthAuthorizer] = [:]
    /// Per server, how its tools are loaded (by name; absent means Automatic).
    private(set) var loadingChoices: [String: String] { didSet { defaults.set(loadingChoices, forKey: Keys.loading) } }

    private enum Keys {
        static let servers = "umbra.agent.mcpServers"
        static let enabled = "umbra.agent.mcpEnabled"
        static let trusted = "umbra.agent.mcpTrusted"
        static let declined = "umbra.agent.mcpDeclined"
        static let hidden = "umbra.agent.mcpHidden"
        static let known = "umbra.agent.mcpKnownTools"
        static let loading = "umbra.agent.mcpLoading"
        static let resources = "umbra.agent.mcpResourceAccess"
    }

    init(defaults: UserDefaults, keyStore: any IDEAgentKeyStore) {
        self.defaults = defaults
        self.keyStore = keyStore
        servers = defaults.data(forKey: Keys.servers).flatMap { try? JSONDecoder().decode([IDEMCPServerEntry].self, from: $0) } ?? []
        enabledIDs = Set((defaults.stringArray(forKey: Keys.enabled) ?? []).compactMap(UUID.init(uuidString:)))
        trusted = Set(defaults.stringArray(forKey: Keys.trusted) ?? [])
        declined = Set(defaults.stringArray(forKey: Keys.declined) ?? [])
        hiddenTools = defaults.data(forKey: Keys.hidden).flatMap { try? JSONDecoder().decode([String: [String]].self, from: $0) } ?? [:]
        knownTools = defaults.data(forKey: Keys.known).flatMap { try? JSONDecoder().decode([String: [IDEMCPKnownTool]].self, from: $0) } ?? [:]
        loadingChoices = defaults.dictionary(forKey: Keys.loading) as? [String: String] ?? [:]
        resourceGrants = Set(defaults.stringArray(forKey: Keys.resources) ?? [])
    }

    private func persist<T: Encodable>(_ value: T, _ key: String) {
        if let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: key) }
    }

    // MARK: - Which tools reach the model

    func isHidden(_ tool: String, server: String) -> Bool { hiddenTools[server]?.contains(tool) ?? false }

    func setHidden(_ hidden: Bool, tool: String, server: String) {
        var names = Set(hiddenTools[server] ?? [])
        if hidden { names.insert(tool) } else { names.remove(tool) }
        hiddenTools[server] = names.isEmpty ? nil : names.sorted()
    }

    /// Hides the tools of `server` that do what Umbra's own tools already do.
    func hideDuplicates(server: String) {
        let names = Set(hiddenTools[server] ?? []).union((knownTools[server] ?? []).map(\.name).filter(Self.duplicatesOfBuiltIns.contains))
        hiddenTools[server] = names.isEmpty ? nil : names.sorted()
    }

    /// File tools that servers such as the reference filesystem server offer, matching `read_file`,
    /// `write_file`, `edit_file`, `list_dir`, `grep` and `glob` here.
    static let duplicatesOfBuiltIns: Set<String> = [
        "read_file", "read_text_file", "read_multiple_files", "write_file", "create_file", "edit_file", "list_directory",
        "list_directory_with_sizes", "directory_tree", "search_files", "list_dir", "grep", "glob"
    ]

    var hiddenMap: [String: Set<String>] { hiddenTools.mapValues(Set.init) }

    func loading(for server: String) -> IDEMCPLoading { loadingChoices[server].flatMap(IDEMCPLoading.init(rawValue:)) ?? .automatic }

    /// Bindings for Settings rows, so views do not build `Binding(get:set:)` inline in `body`.
    func shownBinding(tool: String, server: String) -> Binding<Bool> {
        Binding(get: { !self.isHidden(tool, server: server) }, set: { self.setHidden(!$0, tool: tool, server: server) })
    }

    func loadingBinding(server: String) -> Binding<IDEMCPLoading> {
        Binding(get: { self.loading(for: server) }, set: { self.setLoading($0, server: server) })
    }

    func setLoading(_ choice: IDEMCPLoading, server: String) {
        loadingChoices[server] = choice == .automatic ? nil : choice.rawValue
    }

    /// The hub's rule for deferring, for the provider in use (its token counts differ).
    func deferral(provider: String) -> MCPDeferral {
        var perServer: [String: MCPDeferral.Mode] = [:]
        for (server, raw) in loadingChoices {
            switch IDEMCPLoading(rawValue: raw) {
            case .listed:
                perServer[server] = .never
            case .search:
                perServer[server] = .always
            default:
                break
            }
        }
        return MCPDeferral(mode: Self.defaultDeferral, provider: provider, perServer: perServer)
    }

    /// What "Automatic" does.
    static let defaultDeferral: MCPDeferral.Mode = .never

    func remember(_ tools: [IDEMCPKnownTool], server: String) { knownTools[server] = tools }

    // MARK: - Resources for the model

    /// Where a server came from: added in Settings, or listed by one project's files. What the user
    /// grants one origin never reaches another, even for the same name, command or URL.
    nonisolated static let userScope = "user"

    nonisolated static func projectScope(_ root: URL) -> String {
        "project:" + root.standardizedFileURL.resolvingSymlinksInPath().path
    }

    nonisolated static func grantKey(of config: MCPServerConfig, scope: String) -> String {
        SHA256.hash(data: Data((scope + "\n" + config.canonicalText).utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func allowsModelResources(_ key: String) -> Bool { resourceGrants.contains(key) }

    func setModelResources(_ allowed: Bool, key: String) {
        if allowed { resourceGrants.insert(key) } else { resourceGrants.remove(key) }
    }

    func modelResourcesBinding(key: String) -> Binding<Bool> {
        Binding(get: { self.allowsModelResources(key) }, set: { self.setModelResources($0, key: key) })
    }

    // MARK: - Sign-ins

    var oauthStore: IDEMCPOAuthKeychainStore { IDEMCPOAuthKeychainStore(keyStore: keyStore) }

    /// Asked of the Keychain's attributes, so it never prompts.
    func isSignedIn(_ key: String) -> Bool {
        _ = signInGenerations[key]
        return (try? keyStore.contains(account: IDEMCPOAuthKeychainStore.account(key))) == true
    }

    func noteSignInChanged(_ key: String) { signInGenerations[key, default: 0] += 1 }

    func authorizer(for target: IDEMCPSignInTarget) -> MCPOAuthAuthorizer {
        let cacheKey = target.key + "\n" + MCPOAuth.canonicalResource(target.url)
        if let found = authorizers[cacheKey] {
            return found
        }
        let made = MCPOAuthAuthorizer(store: oauthStore, key: target.key, endpoint: target.url)
        authorizers[cacheKey] = made
        return made
    }

    /// Forgets the credential and asks the server to revoke it.
    func signOut(_ target: IDEMCPSignInTarget) async {
        await authorizer(for: target).signOut()
        noteSignInChanged(target.key)
    }

    // MARK: - Added servers

    /// Adds a server from a typed command line and `KEY=VALUE` lines. Turning "Use" on is a separate
    /// step: adding one does not start it.
    @discardableResult
    func add(name: String, commandLine: String, environment: String) -> IDEMCPServerEntry? {
        guard let parsed = IDEACPDefinition.parseCommandLine(commandLine) else {
            return nil
        }
        var entry = IDEMCPServerEntry(name: name.trimmingCharacters(in: .whitespaces), command: parsed.command, args: parsed.args)
        for (key, value) in Self.parseEnvironment(environment) {
            if (try? keyStore.save(value, account: Self.account(entry.id, key))) != nil { entry.envKeys.append(key) }
        }
        servers.append(entry)
        return entry
    }

    /// Adds a hosted streamable HTTP server. Header values go to the Keychain under the header's
    /// name; turning "Use" on is the consent to contact the URL. Returns nil for a URL that is not
    /// http or https.
    @discardableResult
    func addRemote(name: String, url: String, headers: String) -> IDEMCPServerEntry? {
        let trimmed = url.trimmingCharacters(in: .whitespaces)
        guard let scheme = URL(string: trimmed)?.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return nil
        }
        var entry = IDEMCPServerEntry(name: name.trimmingCharacters(in: .whitespaces), url: trimmed)
        for (key, value) in Self.parseHeaders(headers) {
            if (try? keyStore.save(value, account: Self.account(entry.id, key))) != nil { entry.headerKeys.append(key) }
        }
        servers.append(entry)
        return entry
    }

    func remove(id: UUID) {
        if let entry = servers.first(where: { $0.id == id }) {
            // Adding the same server again starts from no grant, and signed out unless another
            // entry with the same address still uses the sign-in.
            let config = config(for: entry)
            resourceGrants.remove(Self.grantKey(of: config, scope: Self.userScope))
            if let target = Self.signInTarget(of: config, scope: Self.userScope), isSignedIn(target.key),
               !servers.contains(where: { $0.id != id && Self.signInTarget(of: self.config(for: $0), scope: Self.userScope)?.key == target.key }) {
                Task { await signOut(target) }
            }
            for key in entry.envKeys + entry.headerKeys { try? keyStore.delete(account: Self.account(id, key)) }
        }
        servers.removeAll { $0.id == id }
        enabledIDs.remove(id)
    }

    func isEnabled(_ id: UUID) -> Bool { enabledIDs.contains(id) }

    func setEnabled(_ enabled: Bool, id: UUID) {
        if enabled { enabledIDs.insert(id) } else { enabledIDs.remove(id) }
    }

    /// The servers to start: the ones added here and switched on.
    func enabledConfigs() -> [MCPServerConfig] {
        servers.filter { enabledIDs.contains($0.id) }.map(config(for:))
    }

    func config(for entry: IDEMCPServerEntry) -> MCPServerConfig {
        if let url = entry.url {
            var headers: [String: String] = [:]
            for key in entry.headerKeys {
                if let value = try? keyStore.load(account: Self.account(entry.id, key)), !value.isEmpty { headers[key] = value }
            }
            return MCPServerConfig(name: entry.displayName, url: url, headers: headers)
        }
        var env: [String: String] = [:]
        for key in entry.envKeys {
            if let value = try? keyStore.load(account: Self.account(entry.id, key)), !value.isEmpty { env[key] = value }
        }
        return MCPServerConfig(name: entry.displayName, command: entry.command, args: entry.args, env: env)
    }

    static func account(_ id: UUID, _ key: String) -> String { "mcp.\(id.uuidString).\(key)" }

    /// `KEY=VALUE` lines for header names: letters, digits and hyphens, so `X-Team: x` works
    /// (environment variable names cannot have those). Blank lines, `#` comments and other names
    /// are skipped.
    static func parseHeaders(_ text: String) -> [(key: String, value: String)] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#"), let equals = trimmed.firstIndex(of: "=") else {
                return nil
            }
            let key = String(trimmed[..<equals]).trimmingCharacters(in: .whitespaces)
            let valid = (key.first?.isLetter ?? false)
                && key.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
            guard valid else {
                return nil
            }
            return (key, String(trimmed[trimmed.index(after: equals)...]))
        }
    }

    /// `KEY=VALUE` lines; blank lines, `#` comments and names that are not variable names are skipped.
    static func parseEnvironment(_ text: String) -> [(key: String, value: String)] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#"), let equals = trimmed.firstIndex(of: "=") else {
                return nil
            }
            let key = String(trimmed[..<equals]).trimmingCharacters(in: .whitespaces)
            let valid = !key.isEmpty && !(key.first?.isNumber ?? true)
                && key.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
            guard valid else {
                return nil
            }
            return (key, String(trimmed[trimmed.index(after: equals)...]))
        }
    }

    // MARK: - Project servers

    /// What the user's yes is about: a hash of everything that decides what would run.
    nonisolated static func fingerprint(of config: MCPServerConfig) -> String {
        SHA256.hash(data: Data(config.canonicalText.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func isTrusted(_ config: MCPServerConfig) -> Bool { trusted.contains(Self.fingerprint(of: config)) }
    func isDeclined(_ config: MCPServerConfig) -> Bool { declined.contains(Self.fingerprint(of: config)) }

    func trust(_ config: MCPServerConfig) {
        let fingerprint = Self.fingerprint(of: config)
        trusted.insert(fingerprint)
        declined.remove(fingerprint)
    }

    func decline(_ config: MCPServerConfig) {
        let fingerprint = Self.fingerprint(of: config)
        declined.insert(fingerprint)
        trusted.remove(fingerprint)
    }

    /// Forgets the answer, so the next chat in the project asks again.
    func forget(_ config: MCPServerConfig) {
        let fingerprint = Self.fingerprint(of: config)
        trusted.remove(fingerprint)
        declined.remove(fingerprint)
    }

    private func persistServers() {
        if let data = try? JSONEncoder().encode(servers) { defaults.set(data, forKey: Keys.servers) }
    }
}

/// The servers a project's own files list: `.umbra/mcp.json`, then `.mcp.json` (Claude Code's file).
/// Read, never run: a server listed here starts only after the user has said yes to exactly it.
enum IDEMCPProjectConfig {
    struct Loaded: Equatable {
        var servers: [MCPServerConfig] = []
        var skipped: [(name: String, reason: String)] = []
        /// A file that exists but cannot be used, for the settings pane.
        var problems: [String] = []

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.servers == rhs.servers && lhs.problems == rhs.problems
                && lhs.skipped.map(\.name) == rhs.skipped.map(\.name)
        }
    }

    static let fileNames = [".umbra/mcp.json", ".mcp.json"]

    static func load(root: URL) -> Loaded {
        var loaded = Loaded()
        var names = Set<String>()
        for name in fileNames {
            let url = root.appendingPathComponent(name)
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { continue }
            // A link could point anywhere on the Mac; the file must be the project's own.
            guard values.isSymbolicLink != true else {
                loaded.problems.append("\(name) is a symbolic link, which is not read.")
                continue
            }
            guard values.isRegularFile == true else { continue }
            guard let data = try? Data(contentsOf: url) else { continue }
            do {
                let file = try MCPConfigFile.parse(data)
                for server in file.servers where names.insert(server.name).inserted { loaded.servers.append(server) }
                loaded.skipped += file.skipped
            } catch {
                loaded.problems.append("\(name): \(error.localizedDescription)")
            }
        }
        return loaded
    }
}
