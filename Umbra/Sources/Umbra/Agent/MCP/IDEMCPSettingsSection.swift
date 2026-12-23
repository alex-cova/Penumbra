import AgentKit
import SwiftUI

/// Settings ▸ Agent ▸ MCP Servers: the servers the user added (switched on with "Use", which is the
/// consent to run that command), the ones the open project's files list (allowed one by one), and
/// what each did when last started.
struct IDEMCPSettingsSection: View {
    let store: IDEMCPStore
    let manager: IDEMCPManager?
    let projectRoot: URL?
    @State private var nameDraft = ""
    @State private var commandDraft = ""
    @State private var environmentDraft = ""
    @State private var urlDraft = ""
    @State private var headersDraft = ""

    var body: some View {
        Section("MCP Servers") {
            Text("MCP servers give the agent more tools (a database, an issue tracker, a browser). Each is a program on this Mac that Umbra starts " +
                "when a chat first needs it, or a hosted server Umbra contacts over the network; both stop when the window closes. Every tool call " +
                "still asks first unless a rule allows it.")
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.muted)

            if store.servers.isEmpty {
                ContentUnavailableView(
                    "No MCP Servers",
                    systemImage: "server.rack",
                    description: Text("Add one by name and command, for example npx -y @modelcontextprotocol/server-filesystem /path, or by URL " +
                        "below.")
                )
            }
            ForEach(store.servers) { entry in
                let isOn = store.isEnabled(entry.id)
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.displayName)
                        Text(entry.displayEndpoint)
                            .font(IDEAppearance.Typography.monoSmall)
                            .foregroundStyle(IDEAppearance.ColorToken.muted)
                            .lineLimit(1)
                        if !entry.envKeys.isEmpty {
                            Text("Environment: \(entry.envKeys.joined(separator: ", ")) (in the Keychain)")
                                .font(IDEAppearance.Typography.caption)
                                .foregroundStyle(IDEAppearance.ColorToken.muted)
                        }
                        if !entry.headerKeys.isEmpty {
                            Text("Headers: \(entry.headerKeys.joined(separator: ", ")) (values in the Keychain)")
                                .font(IDEAppearance.Typography.caption)
                                .foregroundStyle(IDEAppearance.ColorToken.muted)
                        }
                        stateText(for: "user:\(entry.id)")
                        listsRow(for: "user:\(entry.id)")
                        signInRow(for: "user:\(entry.id)")
                        IDEMCPToolListView(store: store, server: entry.displayName, rows: toolRows(for: entry.displayName))
                    }
                    Spacer()
                    Button {
                        store.setEnabled(!isOn, id: entry.id)
                    } label: {
                        Label("Use", systemImage: isOn ? "checkmark.square" : "square")
                    }
                    .buttonStyle(.borderless)
                    .help(entry.isRemote
                        ? "Allow contacting this server and offer its tools to the agent. It is contacted with your next message."
                        : "Allow running this command on this Mac and offer its tools to the agent. It starts with your next message.")
                    .accessibilityLabel(isOn ? "Stop using \(entry.displayName)" : "Use \(entry.displayName)")
                    Button("Remove") { store.remove(id: entry.id) }
                }
            }
            IDETextField(text: $nameDraft, placeholder: "Name (e.g. Filesystem)")
            IDETextField(
                text: $commandDraft,
                placeholder: "Command (e.g. npx -y @modelcontextprotocol/server-filesystem ~/Documents)",
                font: IDEAppearance.Typography.monoSmall
            )
            IDETextField(
                text: $environmentDraft,
                placeholder: "Environment, one KEY=VALUE per line (optional)",
                font: IDEAppearance.Typography.monoSmall,
                axis: .vertical
            )
                .lineLimit(1...4)
            Button("Add Server") {
                store.add(name: nameDraft, commandLine: commandDraft, environment: environmentDraft)
                nameDraft = ""
                commandDraft = ""
                environmentDraft = ""
            }
            .disabled(commandDraft.trimmingCharacters(in: .whitespaces).isEmpty)
            Text("Adding a server does not start it; “Use” does. Environment values go to the Keychain, and the program only sees what is listed " +
                "here plus a basic PATH, not the rest of Umbra's environment.")
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
            IDETextField(
                text: $urlDraft,
                placeholder: "URL (e.g. https://mcp.example.com/mcp)",
                font: IDEAppearance.Typography.monoSmall
            )
            IDETextField(
                text: $headersDraft,
                placeholder: "Headers, one KEY=VALUE per line (optional)",
                font: IDEAppearance.Typography.monoSmall,
                axis: .vertical
            )
                .lineLimit(1...4)
            Button("Add Remote Server") {
                store.addRemote(name: nameDraft, url: urlDraft, headers: headersDraft)
                nameDraft = ""
                urlDraft = ""
                headersDraft = ""
            }
            .disabled(URL(string: urlDraft.trimmingCharacters(in: .whitespaces))?.scheme == nil)
            Text("A remote server is contacted over the network with the headers listed; header values go to the Keychain. Turning “Use” on is the " +
                "consent to contact it.")
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.muted)

            if let manager, !manager.project.servers.isEmpty || !manager.project.skipped.isEmpty || !manager.project.problems.isEmpty {
                projectServers(manager)
            }
        }
        .onAppear { manager?.refreshProject(root: projectRoot) }
    }

    @ViewBuilder
    private func projectServers(_ manager: IDEMCPManager) -> some View {
        Divider()
        Text("In this project (\(IDEMCPProjectConfig.fileNames.joined(separator: ", ")))")
            .font(IDEAppearance.Typography.caption)
            .foregroundStyle(IDEAppearance.ColorToken.muted)
        ForEach(manager.project.servers, id: \.name) { server in
            projectServerRow(server, manager: manager)
        }
        ForEach(manager.project.skipped, id: \.name) { skipped in
            Text("\(skipped.name): not used. \(skipped.reason)")
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
        }
        ForEach(manager.project.problems, id: \.self) { problem in
            Text(problem)
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.error)
        }
        Text("A project's servers never start on their own: the first chat asks, and a change "
            + "to a server's command, arguments, environment, URL or "
            + "headers asks again.")
            .font(IDEAppearance.Typography.caption)
            .foregroundStyle(IDEAppearance.ColorToken.muted)
    }

    @ViewBuilder
    private func projectServerRow(_ server: MCPServerConfig, manager: IDEMCPManager) -> some View {
        let allowed = store.isTrusted(server)
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Text(server.name)
                Text(server.displayCommand)
                    .font(IDEAppearance.Typography.monoSmall)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                    .lineLimit(2)
                switch server.transport {
                case .stdio(_, _, let env) where !env.isEmpty:
                    Text("Sets \(env.keys.sorted().joined(separator: ", "))")
                        .font(IDEAppearance.Typography.caption)
                        .foregroundStyle(IDEAppearance.ColorToken.muted)
                case .http(_, let headers) where !headers.isEmpty:
                    Text("Sends \(headers.keys.sorted().joined(separator: ", "))")
                        .font(IDEAppearance.Typography.caption)
                        .foregroundStyle(IDEAppearance.ColorToken.muted)
                default:
                    EmptyView()
                }
                stateText(for: "project:\(server.name)")
                listsRow(for: "project:\(server.name)")
                signInRow(for: "project:\(server.name)")
                IDEMCPToolListView(store: store, server: server.name, rows: toolRows(for: server.name))
            }
            Spacer()
            if allowed {
                Button("Revoke") { manager.revoke(server) }
            } else {
                Button("Allow") { manager.allow(server) }
                    .help(server.isRemote
                        ? "This is a hosted server the project's own files name. Allow it only if you trust this project."
                        : "These are programs from the project's own files. Allow them only if you trust this project.")
            }
        }
    }
}

extension IDEMCPSettingsSection {
    /// What a server lists besides tools, and whether the agent may read its resources on its own.
    @ViewBuilder
    private func listsRow(for id: String) -> some View {
        if let state = manager?.states.first(where: { $0.id == id }), let key = state.grantKey,
           state.resources > 0 || state.prompts > 0 || store.allowsModelResources(key) {
            Text("\(state.resources) resource\(state.resources == 1 ? "" : "s") (@mcp:) · "
                + "\(state.prompts) prompt\(state.prompts == 1 ? "" : "s") (/mcp__)")
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
            Toggle("Let the agent list and read this server's resources", isOn: store.modelResourcesBinding(key: key))
                .font(IDEAppearance.Typography.caption)
                .disabled(state.resources == 0 && !store.allowsModelResources(key))
                .help("Off: a resource is read only when you attach it with @mcp:. On: the agent may also list and read them without asking. " +
                    "Applies from your next message.")
        }
    }

    /// Sign in to, or out of, a remote server.
    @ViewBuilder
    private func signInRow(for id: String) -> some View {
        if let manager, let state = manager.states.first(where: { $0.id == id }), let target = state.signIn {
            let isBusy = manager.signingIn.contains(target.key)
            HStack(spacing: IDEAppearance.Spacing.xs) {
                if store.isSignedIn(target.key) {
                    Label("Signed in", systemImage: "person.badge.key")
                        .font(IDEAppearance.Typography.caption)
                        .foregroundStyle(IDEAppearance.ColorToken.muted)
                    Button("Sign Out") { Task { await manager.signOut(target) } }
                        .help("Forget the sign-in on this Mac and ask the server to revoke it")
                    if state.kind == .needsSignIn {
                        Button("Sign In Again…") { Task { await manager.signIn(target) } }.disabled(isBusy)
                    }
                } else {
                    Button("Sign In…") { Task { await manager.signIn(target) } }
                        .disabled(isBusy)
                        .help("Sign in to \(target.url.host() ?? target.name) in a browser window")
                }
            }
            .controlSize(.small)
            if let problem = manager.signInErrors[target.key] {
                Text(problem)
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.error)
            }
        }
    }

    /// The server's tools with what each costs, from the last start.
    private func toolRows(for server: String) -> [IDEMCPToolRow] {
        if let live = manager?.toolRows[server] {
            return live
        }
        return (store.knownTools[server] ?? []).map { tool in
            IDEMCPToolRow(server: server, name: tool.name, summary: tool.summary, tokens: tool.tokens, isHidden: false, isDeferred: false)
        }
    }

    @ViewBuilder
    private func stateText(for id: String) -> some View {
        if let state = manager?.states.first(where: { $0.id == id }) {
            switch state.kind {
            case let .running(tools, tokens, searchOnly):
                let mode = searchOnly
                    ? "found by search, not listed"
                    : "listed, about \(tokens) tokens per request"
                Label("Running · \(tools) tool\(tools == 1 ? "" : "s") · \(mode)", systemImage: searchOnly ? "magnifyingglass" : "list.bullet")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.success)
            case .failed(let reason):
                Label("Did not start: \(reason)", systemImage: "exclamationmark.triangle")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.error)
                    .lineLimit(3)
            case .waiting(let note):
                Text(note)
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
            case .needsSignIn:
                Label("Sign in to use this server", systemImage: "person.badge.key")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.warning)
            case .off:
                EmptyView()
            }
        }
    }
}
