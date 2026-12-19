import AppKit
import GitIntelligence
import SwiftUI

/// The Submodules destination: each submodule's state against the commit this repository records, with
/// initialize, update and sync.
struct IDEGitSubmodulesView: View {
    @Environment(IDEWorkspace.self) private var workspace

    private var gitStatus: IDEGitStatusModel { workspace.gitStatus }

    var body: some View {
        let _ = IDEBodyDiagnostics.note("IDEGitSubmodulesView")
        VStack(spacing: 0) {
            header
            if gitStatus.submodules.isEmpty {
                VStack(spacing: IDEAppearance.Spacing.sm) {
                    Image(systemName: "shippingbox").font(.system(size: 26)).foregroundStyle(IDEAppearance.ColorToken.muted)
                    Text("No submodules").font(IDEAppearance.Typography.body.weight(.semibold))
                    Text("A repository lists its submodules in .gitmodules.")
                        .font(IDEAppearance.Typography.caption)
                        .foregroundStyle(IDEAppearance.ColorToken.muted)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(gitStatus.submodules) { module in
                            row(module)
                            Divider().overlay(IDEAppearance.ColorToken.border)
                        }
                    }
                }
            }
        }
        .onAppear { gitStatus.loadSubmodules() }
    }

    private var header: some View {
        HStack(spacing: IDEAppearance.Spacing.md) {
            Text(IDEGitSubmodulePresentation.summary(gitStatus.submodules))
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
            Spacer(minLength: 0)
            Button("Initialize All") { gitStatus.initializeSubmodules() }
                .help("Copy the URLs from .gitmodules into the local config")
            Button("Sync URLs") { gitStatus.syncSubmodules() }
                .help("Copy each URL in .gitmodules into the submodule's own config")
            Button("Update All") { gitStatus.updateSubmodules() }
                .help("Check each out at the commit this repository records, cloning the ones not cloned yet")
        }
        .controlSize(.small)
        .disabled(gitStatus.submodules.isEmpty || gitStatus.isBusy)
        .padding(IDEAppearance.Spacing.md)
    }

    private func row(_ module: GitSubmodule) -> some View {
        let url = workspace.gitStatus.rootURL?.appendingPathComponent(module.path, isDirectory: true)
        return HStack(spacing: IDEAppearance.Spacing.md) {
            Image(systemName: icon(module.state))
                .foregroundStyle(module.state == .upToDate ? IDEAppearance.ColorToken.muted : IDEAppearance.ColorToken.gitModified)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: IDEAppearance.Spacing.sm) {
                    Text(module.path).font(IDEAppearance.Typography.body).fontWeight(.semibold)
                    Text(String(module.hash.prefix(7))).font(IDEAppearance.Typography.monoSmall).foregroundStyle(IDEAppearance.ColorToken.muted)
                }
                if let remote = module.url {
                    Text(remote)
                        .font(IDEAppearance.Typography.caption)
                        .foregroundStyle(IDEAppearance.ColorToken.muted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Text(IDEGitSubmodulePresentation.stateText(module))
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(module.state == .upToDate ? IDEAppearance.ColorToken.muted : IDEAppearance.ColorToken.gitModified)
            }
            Spacer(minLength: 0)
            if let title = IDEGitSubmodulePresentation.actionTitle(module) {
                Button(title) { gitStatus.updateSubmodules([module.path]) }
                    .controlSize(.small)
                    .disabled(gitStatus.isBusy)
            }
            if module.state != .uninitialized, let url {
                Button("Open") { IDEGitRepositoryOpening.open(url) }
                    .controlSize(.small)
                    .help("Open the submodule in its own window")
            }
        }
        .padding(.horizontal, IDEAppearance.Spacing.md)
        .frame(minHeight: 56)
        .contentShape(Rectangle())
        .contextMenu {
            if module.state == .uninitialized {
                Button("Initialize") { gitStatus.initializeSubmodules([module.path]) }
            }
            Button("Update") { gitStatus.updateSubmodules([module.path]) }
            Button("Sync URL") { gitStatus.syncSubmodules([module.path]) }
            if module.state != .uninitialized, let url {
                Divider()
                Button("Open in New Window") { IDEGitRepositoryOpening.open(url) }
                Button("Open in Terminal") { workspace.gitWorkspace.openTerminal(at: url) }
                Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }
            Button("Copy Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(module.path, forType: .string)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(module.path), \(IDEGitSubmodulePresentation.stateText(module))")
    }

    private func icon(_ state: GitSubmoduleState) -> String {
        switch state {
        case .upToDate: "shippingbox"
        case .uninitialized: "arrow.down.circle"
        case .modified: "arrow.triangle.2.circlepath"
        case .conflicted: "exclamationmark.triangle"
        }
    }
}
