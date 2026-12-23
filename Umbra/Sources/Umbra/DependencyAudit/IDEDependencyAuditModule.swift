import Penumbra
import SwiftUI

/// Tools ▸ Check Dependencies for Vulnerabilities…: the project's Gradle and Maven libraries looked up
/// on osv.dev (https://google.github.io/osv.dev/api/), the result in a Vulnerabilities tab of the bottom
/// panel with the version to move to, a button that writes it into the build file and one that copies it.
/// Nothing runs until the user asks; only library names and versions leave the machine.
struct IDEDependencyAuditModule: IDELanguageModule {
    static let id = "dependency-audit"
    var id: String { Self.id }

    func commands(for workspace: IDEWorkspace) -> [EditorCommand] {
        [EditorCommand(
            id: "app.dependencyAudit.analyze", title: "Dependencies: Check for Vulnerabilities", group: "Dependencies",
            action: { [weak workspace] in workspace?.analyzeDependencyVulnerabilities() }
        )]
    }

    func menuItems(for workspace: IDEWorkspace) -> [IDEMenuContribution] {
        [IDEMenuContribution(id: "dependencyAudit.analyze", menu: .tools, order: 150) { ref in
            AnyView(IDEDependencyAuditMenuItem(ref: ref))
        }]
    }

    func bottomTabs(for workspace: IDEWorkspace) -> [IDEBottomTabContribution] {
        guard workspace.showsDependencyAuditTab else { return [] }
        return [IDEBottomTabContribution(
            tab: .dependencyAudit, order: IDEBottomPanelTab.Order.dependencyAudit,
            item: { workspace in
                AnyView(IDEDependencyAuditTabItem(
                    model: workspace.dependencyAudit,
                    isSelected: workspace.bottomTabs.isSelected(.dependencyAudit),
                    onSelect: { [weak workspace] in workspace?.bottomTabs.show(.dependencyAudit) }
                ))
            },
            content: { workspace in
                AnyView(IDEDependencyAuditPanel(model: workspace.dependencyAudit, ref: workspace.reference))
            },
            controls: { _ in AnyView(IDEDependencyAuditControls()) },
            staysWhenLastShellCloses: true
        )]
    }
}

extension IDEBottomPanelTab {
    /// The libraries with known vulnerabilities.
    static let dependencyAudit = IDEBottomPanelTab("dependencyAudit")
}

extension IDEBottomPanelTab.Order {
    static let dependencyAudit = 36
}

private struct IDEDependencyAuditMenuItem: View {
    let ref: IDEWorkspaceRef

    /// Resolved when read, never stored: menu actions run long after this view was built, and a
    /// stored workspace would stay alive with them after its window closed.
    private var workspace: IDEWorkspace? { ref.workspace }

    var body: some View {
        Button("Check Dependencies for Vulnerabilities…", systemImage: "checkmark.shield") {
            workspace?.analyzeDependencyVulnerabilities()
        }
        .disabled(!(workspace?.hasOpenProject ?? false) || (workspace?.dependencyAudit.isRunning ?? false))
    }
}

/// The strip item: the title, with a spinner while the analysis runs and the number of vulnerable
/// libraries when it found some.
private struct IDEDependencyAuditTabItem: View {
    let model: IDEDependencyAuditModel
    let isSelected: Bool
    let onSelect: () -> Void

    var body: some View {
        IDEChromeTabItem(title: "Vulnerabilities", isSelected: isSelected, onSelect: onSelect) {
            if model.isRunning {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.6)
            } else if let count = model.report?.findings.count, count > 0 {
                Image(systemName: "exclamationmark.shield.fill")
                    .font(.system(size: IDEAppearance.IconSize.badgeText))
                    .foregroundStyle(IDEAppearance.ColorToken.error)
            } else {
                Image(systemName: "checkmark.shield")
                    .font(.system(size: IDEAppearance.IconSize.badgeText))
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
            }
        } trailing: {
            EmptyView()
        }
    }
}
