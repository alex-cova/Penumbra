import SwiftUI

/// Publish to GitHub…. The model outlives this view, so a credential or trust prompt can take
/// the screen and hand it back.
struct IDEGitHubPublishSheet: View {
    @Environment(IDEWorkspace.self) private var workspace
    @Bindable var model: IDEGitHubPublishModel
    let sheetID: String

    private var accounts: IDEGitHubAccounts { model.accounts }
    private var locked: Bool { model.running || model.step != .none }

    var body: some View {
        VStack(alignment: .leading, spacing: IDEAppearance.Spacing.md) {
            Text("Publish to GitHub")
                .font(IDEAppearance.Typography.sectionHeader)
                .accessibilityAddTraits(.isHeader)
            if accounts.service == nil {
                note("GitHub sign-in isn’t configured for this build.")
            } else if accounts.identities.isEmpty {
                note(accounts.loadError ?? "Connect a GitHub account to publish.")
                Button("Open GitHub Settings…") {
                    close()
                    workspace.showGitHubSettings()
                }
            } else if !model.loaded {
                ProgressView("Reading the repository…")
            } else if model.step == .pushed {
                published
            } else if model.head == nil {
                note("Commit first, on a branch. Publishing sends commits and never creates them.")
            } else {
                form
                steps
            }
            if let failure = model.failure { note(failure.message) }
            buttons
        }
        .frame(width: 480)
        .foregroundStyle(IDEAppearance.ColorToken.foreground)
        .task {
            await accounts.reload()
            if !model.running { await model.load() }
        }
    }

    private var form: some View {
        Form {
            Picker("Account", selection: Binding(get: { model.userID }, set: { id in
                Task { await model.selectAccount(id) }
            })) {
                Text("Choose an account").tag(nil as Int64?)
                ForEach(accounts.identities, id: \.id) { Text($0.login).tag(Optional($0.id)) }
            }
            .disabled(locked)
            Picker("Owner", selection: $model.owner) {
                ForEach(model.owners) { Text(verbatim: $0.login).tag($0.login) }
            }
            .disabled(locked)
            IDETextField(text: $model.name, placeholder: "Name").disabled(locked)
            IDETextField(text: $model.details, placeholder: "Description").disabled(locked)
            Picker("Visibility", selection: $model.isPrivate) {
                Text("Private").tag(true)
                Text("Public").tag(false)
            }
            .disabled(locked)
            IDETextField(
                text: $model.remoteName,
                placeholder: "Remote name",
                font: IDEAppearance.Typography.monoSmall
            )
            .disabled(model.running || model.step >= .remoteAdded)
            Picker("Protocol", selection: $model.cloneProtocol) {
                ForEach(GitHubCloneProtocol.allCases) { Text($0.title).tag($0) }
            }
            .disabled(model.running || model.step >= .remoteAdded)
        }
    }

    private var steps: some View {
        VStack(alignment: .leading, spacing: IDEAppearance.Spacing.xs) {
            if let head = model.head {
                let createVerb = model.reusedExisting ? "Use the existing empty" : "Create the"
                let visibility = model.isPrivate ? "private" : "public"
                let commitCount = head.commitCount >= 200 ? "200+" : String(head.commitCount)
                let commitNoun = head.commitCount == 1 ? "commit" : "commits"
                row(1, done: model.step >= .created,
                    "\(createVerb) \(visibility) repository \(model.owner)/\(model.name)")
                row(2, done: model.step >= .remoteAdded, "Add the remote “\(model.remoteName)”")
                row(3, done: false, "Push \(head.branch) (\(commitCount) \(commitNoun))")
            }
            if model.running { ProgressView("Publishing…").controlSize(.small) }
        }
    }

    private var published: some View {
        VStack(alignment: .leading, spacing: IDEAppearance.Spacing.xs) {
            Label("Published", systemImage: "checkmark.circle")
            if let name = model.fullName, let url = URL(string: "https://github.com/\(name)") {
                Link(name, destination: url)
            }
        }
    }

    private var buttons: some View {
        HStack {
            Spacer()
            Button(model.step == .pushed ? "Done" : "Cancel", role: .cancel, action: close)
                .keyboardShortcut(.cancelAction)
            if model.step != .pushed {
                Button(model.step == .none ? "Publish" : "Resume") {
                    if let approval = model.approve() { model.start(approval) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!model.isValid)
            }
        }
    }

    private func row(_ number: Int, done: Bool, _ text: String) -> some View {
        Label {
            Text(verbatim: text)
        } icon: {
            Image(systemName: done ? "checkmark.circle.fill" : "\(number).circle")
                .accessibilityLabel(done ? "Done" : "Step \(number)")
        }
        .font(IDEAppearance.Typography.caption)
    }

    private func note(_ text: String) -> some View {
        Text(verbatim: text).font(IDEAppearance.Typography.caption).foregroundStyle(IDEAppearance.ColorToken.muted)
    }

    private func close() {
        model.cancel()
        workspace.gitStatus.sheets.finish(sheetID)
    }
}
