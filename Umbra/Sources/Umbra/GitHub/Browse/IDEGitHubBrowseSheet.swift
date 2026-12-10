import SwiftUI

/// File ▸ Clone from GitHub…: pick a repository the app is installed on, look around, clone it.
struct IDEGitHubBrowseSheet: View {
    @Environment(IDEWorkspace.self) private var workspace
    @Bindable var model: IDEGitHubBrowseModel
    let sheetID: String

    @AppStorage(GitHubCloneProtocol.defaultsKey) private var cloneProtocol = GitHubCloneProtocol.https.rawValue

    private var accounts: IDEGitHubAccounts { model.accounts }

    var body: some View {
        VStack(alignment: .leading, spacing: IDEAppearance.Spacing.md) {
            Text("Browse GitHub")
                .font(IDEAppearance.Typography.sectionHeader)
                .accessibilityAddTraits(.isHeader)
            if accounts.service == nil {
                message("GitHub sign-in isn’t configured for this build.")
            } else if accounts.identities.isEmpty {
                message(accounts.loadError ?? "Connect a GitHub account to see its repositories.")
                Button("Open GitHub Settings…") {
                    close()
                    workspace.showGitHubSettings()
                }
            } else {
                pickers
                HStack(alignment: .top, spacing: IDEAppearance.Spacing.md) {
                    repositoryList.frame(width: 260)
                    detail.frame(maxWidth: .infinity, alignment: .topLeading)
                }
                .frame(height: 340)
                status
            }
            buttons
        }
        .frame(width: 720)
        .foregroundStyle(IDEAppearance.ColorToken.foreground)
        .task { await accounts.reload() }
        .onChange(of: accounts.revision, initial: true) { model.accountsChanged() }
        .onDisappear { model.stop() }
    }

    private var pickers: some View {
        HStack {
            Picker("Account", selection: Binding(get: { model.userID }, set: model.selectAccount)) {
                Text("Choose an account").tag(nil as Int64?)
                ForEach(accounts.identities, id: \.id) { Text($0.login).tag(Optional($0.id)) }
            }
            Picker("Owner", selection: Binding(get: { model.installationID }, set: model.selectInstallation)) {
                Text("Choose an owner").tag(nil as Int64?)
                ForEach(model.installations, id: \.id) { Text($0.account.login).tag(Optional($0.id)) }
            }
            if let url = accounts.installationURL { Link("Install App…", destination: url) }
        }
    }

    private var repositoryList: some View {
        VStack(alignment: .leading, spacing: IDEAppearance.Spacing.xs) {
            IDESearchField(text: $model.filter, placeholder: "Filter repositories")
            List(model.visibleRepositories, selection: Binding(
                get: { model.repository?.id },
                set: { id in model.selectRepository(model.repositories.first { $0.id == id }) }
            )) { repository in
                Label {
                    Text(verbatim: repository.fullName).lineLimit(1).truncationMode(.middle)
                } icon: {
                    Image(systemName: repository.isPrivate ? "lock" : "book.closed")
                        .accessibilityLabel(repository.isPrivate ? "Private" : "Public")
                }
                .help(Text(verbatim: repository.description ?? repository.fullName))
                .tag(repository.id)
            }
            if model.repositoriesIncomplete {
                message("Showing the first \(model.repositories.count) repositories.")
            }
        }
    }

    @ViewBuilder private var detail: some View {
        if model.repository == nil {
            message("Choose a repository.")
        } else if model.isEmptyRepository {
            message("This repository is empty.")
        } else {
            VStack(alignment: .leading, spacing: IDEAppearance.Spacing.xs) {
                HStack {
                    Picker("Branch", selection: Binding(get: { model.branch }, set: { if let name = $0 { model.selectBranch(name) } })) {
                        ForEach(model.branches, id: \.name) { Text(verbatim: $0.name).tag(Optional($0.name)) }
                    }
                    if model.branchesIncomplete { message("Some branches aren’t listed.") }
                }
                HStack {
                    Button("Up", systemImage: "chevron.up", action: model.goUp)
                        .labelStyle(.iconOnly)
                        .disabled(model.path.isEmpty)
                    Text(verbatim: "/" + model.path.joined(separator: "/")).lineLimit(1).truncationMode(.head)
                }
                List(model.entries) { entry in
                    Button { activate(entry) } label: {
                        Label { Text(verbatim: entry.name) } icon: { Image(systemName: symbol(entry.kind)) }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    @ViewBuilder private var status: some View {
        if model.loading {
            ProgressView("Loading from GitHub…").controlSize(.small)
        } else if let failure = model.failure {
            HStack {
                message(failure.message)
                switch failure.recovery {
                case .openSettings:
                    Button("Open GitHub Settings…") {
                        close()
                        workspace.showGitHubSettings()
                    }
                case .installApp:
                    if let url = accounts.installationURL { Link("Install GitHub App…", destination: url) }
                case .configureInstallation(let url):
                    Link("Configure Installation…", destination: url)
                case .retry:
                    Button("Try Again", action: model.retry)
                case .none:
                    EmptyView()
                }
            }
        } else if let notice = model.notice {
            message(notice)
        }
    }

    private var buttons: some View {
        HStack {
            Picker("Protocol", selection: $cloneProtocol) {
                ForEach(GitHubCloneProtocol.allCases) { Text($0.title).tag($0.rawValue) }
            }
            .pickerStyle(.segmented)
            .fixedSize()
            Spacer()
            Button("Cancel", role: .cancel, action: close).keyboardShortcut(.cancelAction)
            Button("Clone…", action: clone)
                .keyboardShortcut(.defaultAction)
                .disabled(model.repository == nil)
        }
    }

    private func message(_ text: String) -> some View {
        Text(verbatim: text).font(IDEAppearance.Typography.caption).foregroundStyle(IDEAppearance.ColorToken.muted)
    }

    private func symbol(_ kind: GitHubContentEntry.Kind) -> String {
        switch kind {
        case .directory:
            "folder"
        case .file:
            "doc"
        case .symlink:
            "arrow.turn.up.right"
        case .submodule:
            "shippingbox"
        }
    }

    private func activate(_ entry: GitHubContentEntry) {
        guard entry.kind != .directory else {
            return model.open(entry)
        }
        Task {
            guard let url = await model.file(entry) else {
                return
            }
            close()
            await workspace.openDocument(from: url)
        }
    }

    private func close() {
        model.stop()
        workspace.gitStatus.sheets.finish(sheetID)
    }

    private func clone() {
        guard let repository = model.repository, let userID = model.userID else {
            return
        }
        let chosen = GitHubCloneProtocol(rawValue: cloneProtocol) ?? .https
        close()
        workspace.cloneFromGitHub(repository.remote, using: chosen, userID: userID)
    }
}
