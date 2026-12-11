import SwiftUI

struct IDEGitHubToolWindow: View {
    let workspace: IDEWorkspace
    let accounts: IDEGitHubAccounts
    let model: IDEGitHubWorkspaceModel

    @State private var reload = 0
    @FocusState private var hasFocus: Bool

    private struct Request: Equatable {
        let remotes: [IDEGitHubWorkspaceModel.Remote]
        let remote: String?
        let account: Int64?
        let revision: Int
        let reload: Int
    }

    private var request: Request {
        Request(remotes: model.remotes, remote: model.selectedRemote,
                account: model.accountID(accounts.identities), revision: accounts.revision, reload: reload)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: IDEAppearance.Spacing.md) {
                HStack {
                    Text("Repository").font(.headline).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button("Refresh", systemImage: "arrow.clockwise") {
                        reload += 1
                        model.refreshRemotes()
                    }
                    .labelStyle(.iconOnly)
                }
                content
                Button("Browse GitHub…", action: workspace.browseGitHub)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(IDEAppearance.Spacing.md)
        }
        .foregroundStyle(IDEAppearance.ColorToken.foreground)
        .focusable()
        .focused($hasFocus)
        .onChange(of: workspace.sidebar.sidebarFocusRequestID, initial: true) {
            if workspace.sidebar.consumeSidebarFocusIfNeeded(for: .github) { hasFocus = true }
        }
        .onAppear { model.activate() }
        .onDisappear { model.deactivate() }
        .task { await accounts.reload() }
        .task(id: request) {
            await model.loadMetadata(using: accounts)
        }
    }

    @ViewBuilder private var content: some View {
        if model.discovering, model.remotes.isEmpty {
            ProgressView("Looking for GitHub remotes…")
        } else if model.remoteReadFailed {
            Text("Umbra couldn’t read this repository’s Git remotes.")
                .foregroundStyle(IDEAppearance.ColorToken.muted)
            Button("Try Again", action: model.refreshRemotes)
        } else if model.remotes.isEmpty {
            Text("This repository has no supported GitHub.com fetch remotes.")
                .foregroundStyle(IDEAppearance.ColorToken.muted)
            Button("Publish to GitHub…", action: workspace.publishToGitHub)
        } else {
            Picker("Remote", selection: Binding(get: { model.selectedRemote }, set: model.selectRemote)) {
                Text("Choose a remote").tag(nil as String?)
                ForEach(model.remotes) { remote in
                    Text("\(remote.name) · \(remote.repository.owner)/\(remote.repository.repository)")
                        .tag(Optional(remote.name))
                }
            }
            if accounts.service == nil {
                Text("GitHub sign-in isn’t configured for this build.")
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
            } else if accounts.identities.isEmpty {
                Text(accounts.loadError ?? "Connect a GitHub account to load repository details.")
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                Button("Open GitHub Settings…", action: workspace.showGitHubSettings)
            } else {
                Picker("Account", selection: Binding(get: {
                    model.accountID(accounts.identities)
                }, set: model.selectAccount)) {
                    Text("Choose an account").tag(nil as Int64?)
                    ForEach(accounts.identities, id: \.id) { identity in
                        Text(identity.login).tag(Optional(identity.id))
                    }
                }
                if model.requestRevision == accounts.revision {
                    repositoryDetails
                }
            }
        }
    }

    @ViewBuilder private var repositoryDetails: some View {
        if model.loading {
            ProgressView("Loading repository details…")
        } else if let failure = model.failure {
            explanation(failure)
        } else if let metadata = model.metadata {
            LabeledContent("Name", value: metadata.fullName)
            LabeledContent("Default branch", value: metadata.defaultBranch)
            LabeledContent("Visibility", value: metadata.visibility.capitalized)
            if metadata.archived { Label("Archived", systemImage: "archivebox") }
            appAccess
        }
    }

    @ViewBuilder private var appAccess: some View {
        switch model.access {
        case nil: ProgressView("Checking app access…")
        case .covered: LabeledContent("App access", value: "Installed")
        case .unconfirmed: LabeledContent("App access", value: "Couldn’t confirm")
        case .installationRequired(let owner): explanation(.installationRequired(owner: owner))
        case .repositoryNotSelected(let installation): explanation(.repositoryNotSelected(installation))
        }
    }

    @ViewBuilder private func explanation(_ failure: GitHubFailure) -> some View {
        Text(failure.message).foregroundStyle(IDEAppearance.ColorToken.muted)
        switch failure.recovery {
        case .openSettings: Button("Open GitHub Settings…", action: workspace.showGitHubSettings)
        case .installApp:
            if let url = accounts.installationURL { Link("Install GitHub App…", destination: url) }
        case .configureInstallation(let url): Link("Configure Installation…", destination: url)
        case .retry: Button("Try Again") { reload += 1 }
        case .none: EmptyView()
        }
    }
}
