import SwiftUI

/// The Vulnerabilities tab: a table of the libraries that have known advisories, and under it the
/// advisories of the selected one. Update writes the safe version into the build file; Copy puts it on
/// the pasteboard. It reaches the window only through the weak handle, since menu and panel closures
/// outlive the window.
struct IDEDependencyAuditPanel: View {
    let model: IDEDependencyAuditModel
    let ref: IDEWorkspaceRef

    var body: some View {
        VStack(spacing: 0) {
            switch model.state {
            case .idle:
                IDEDependencyAuditMessage(text: "Choose Tools ▸ Check Dependencies for Vulnerabilities to look this project's libraries up on osv.dev.")
            case .running(let progress):
                HStack(spacing: IDEAppearance.Spacing.sm) {
                    ProgressView().controlSize(.small)
                    Text(progress)
                        .font(IDEAppearance.Typography.caption)
                        .foregroundStyle(IDEAppearance.ColorToken.muted)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .stopped:
                IDEDependencyAuditMessage(text: "The analysis was stopped.", systemImage: "stop.circle")
            case .failed(let message):
                IDEDependencyAuditMessage(text: message, systemImage: "exclamationmark.triangle")
            case .finished:
                if let report = model.report { IDEDependencyAuditResult(model: model, report: report, ref: ref) }
            }
        }
        .background(IDEAppearance.ColorToken.panel)
    }
}

private struct IDEDependencyAuditMessage: View {
    let text: String
    var systemImage: String?

    var body: some View {
        VStack(spacing: IDEAppearance.Spacing.sm) {
            if let systemImage {
                Image(systemName: systemImage).foregroundStyle(IDEAppearance.ColorToken.muted)
            }
            Text(text)
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 480)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct IDEDependencyAuditResult: View {
    let model: IDEDependencyAuditModel
    let report: IDEDependencyAuditReport
    let ref: IDEWorkspaceRef

    private var workspace: IDEWorkspace? { ref.workspace }

    private var selection: Binding<String?> {
        Binding(get: { model.selectedFindingID }, set: { model.selectedFindingID = $0 })
    }

    var body: some View {
        VStack(spacing: 0) {
            summary
            Divider()
            if report.findings.isEmpty {
                IDEDependencyAuditMessage(
                    text: "No known vulnerabilities in \(report.checkedCount) libraries.",
                    systemImage: "checkmark.shield"
                )
            } else {
                table
                if let finding = model.selectedFinding {
                    Divider()
                    IDEDependencyAdvisoryList(finding: finding)
                        .frame(height: 150)
                }
            }
        }
    }

    private var summary: some View {
        HStack(spacing: IDEAppearance.Spacing.sm) {
            Text(summaryText)
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(report.findings.isEmpty ? IDEAppearance.ColorToken.muted : IDEAppearance.ColorToken.foreground)
            Spacer(minLength: 0)
            Text("Only library names and versions are sent to osv.dev.")
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
        }
        .padding(.horizontal, IDEAppearance.Spacing.md)
        .padding(.vertical, IDEAppearance.Spacing.xs)
    }

    private var summaryText: String {
        var text = report.findings.isEmpty
            ? "Checked \(report.checkedCount) libraries"
            : "\(report.findings.count) of \(report.checkedCount) libraries have known vulnerabilities (\(report.advisoryCount) advisories)"
        text += " · \(report.date.formatted(date: .omitted, time: .shortened))"
        if !report.missingAdvisoryIDs.isEmpty {
            text += " · \(report.missingAdvisoryIDs.count) advisories could not be loaded"
        }
        return text
    }

    private var table: some View {
        Table(report.findings, selection: selection) {
            TableColumn("Severity") { finding in
                IDEDependencySeverityBadge(severity: finding.severity, score: finding.highestScore)
            }
            .width(min: 84, ideal: 96, max: 120)
            TableColumn("Library") { finding in
                Text(finding.package.name)
                    .font(IDEAppearance.Typography.monoSmall)
                    .lineLimit(1)
                    .help(finding.package.name)
            }
            .width(min: 140, ideal: 260)
            TableColumn("Version") { finding in
                Text(finding.package.version)
                    .font(IDEAppearance.Typography.monoSmall)
            }
            .width(min: 60, ideal: 90, max: 140)
            TableColumn("Vulnerabilities") { finding in
                Text(Self.vulnerabilityText(finding))
                    .font(IDEAppearance.Typography.caption)
                    .lineLimit(1)
                    .help(finding.matches.map { "\($0.advisory.displayID): \($0.advisory.summary ?? "")" }.joined(separator: "\n"))
            }
            .width(min: 120, ideal: 200)
            TableColumn("Safe version") { finding in
                IDEDependencySafeVersion(finding: finding, updatedTo: model.updated[finding.id])
            }
            .width(min: 100, ideal: 150)
            TableColumn("") { finding in
                IDEDependencyActions(
                    finding: finding,
                    declaration: model.declarations[finding.id],
                    updatedTo: model.updated[finding.id],
                    copy: { workspace?.copyDependencySafeVersion(finding.id) },
                    copyCoordinates: { workspace?.copyDependencySafeCoordinates(finding.id) },
                    update: { workspace?.updateVulnerableDependency(finding.id) }
                )
            }
            .width(min: 140, ideal: 160)
        }
        .tableStyle(.inset)
        .ideBottomTabFocus()
        .contextMenu(forSelectionType: String.self) { ids in
            if let id = ids.first, let finding = report.findings.first(where: { $0.id == id }) {
                Button("Copy group:artifact:version") { workspace?.copyDependencyText("\(finding.package.name):\(finding.package.version)") }
                if finding.recommendedVersion != nil {
                    Button("Copy Safe Version") { workspace?.copyDependencySafeVersion(id) }
                    Button("Copy Safe group:artifact:version") { workspace?.copyDependencySafeCoordinates(id) }
                }
            }
        }
    }

    static func vulnerabilityText(_ finding: IDEDependencyFinding) -> String {
        let names = finding.matches.prefix(2).map(\.advisory.displayID).joined(separator: ", ")
        let more = finding.matches.count - 2
        return more > 0 ? "\(names) and \(more) more" : names
    }
}

private struct IDEDependencySeverityBadge: View {
    let severity: IDEVulnerabilitySeverity
    let score: Double?

    var body: some View {
        HStack(spacing: IDEAppearance.Spacing.xs) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(score.map { "\(severity.title) \(String(format: "%.1f", $0))" } ?? severity.title)
                .font(IDEAppearance.Typography.caption)
                .lineLimit(1)
        }
    }

    private var color: Color {
        switch severity {
        case .critical: IDEAppearance.ColorToken.error
        case .high: Color.orange
        case .moderate: Color.yellow
        case .low: IDEAppearance.ColorToken.accent
        case .unknown: IDEAppearance.ColorToken.muted
        }
    }
}

private struct IDEDependencySafeVersion: View {
    let finding: IDEDependencyFinding
    let updatedTo: String?

    var body: some View {
        switch finding.recommendation {
        case .upgrade(let version):
            if let updatedTo {
                Label(updatedTo, systemImage: "checkmark.circle.fill")
                    .font(IDEAppearance.Typography.monoSmall)
                    .foregroundStyle(IDEAppearance.ColorToken.run)
            } else {
                Text(version)
                    .font(IDEAppearance.Typography.monoSmall)
                    .foregroundStyle(IDEAppearance.ColorToken.run)
            }
        case .noFixAvailable:
            Text("No fix released").font(IDEAppearance.Typography.caption).foregroundStyle(IDEAppearance.ColorToken.muted)
                .help("At least one of these advisories has no fixed version yet.")
        case .noCleanVersion:
            Text("None found").font(IDEAppearance.Typography.caption).foregroundStyle(IDEAppearance.ColorToken.muted)
                .help("Every fix is itself affected by another advisory, and no later version is known to be clean.")
        case .unknown:
            Text("Unknown").font(IDEAppearance.Typography.caption).foregroundStyle(IDEAppearance.ColorToken.muted)
                .help("An advisory does not say which version fixes it.")
        }
    }
}

private struct IDEDependencyActions: View {
    let finding: IDEDependencyFinding
    let declaration: String?
    let updatedTo: String?
    let copy: () -> Void
    let copyCoordinates: () -> Void
    let update: () -> Void

    var body: some View {
        HStack(spacing: IDEAppearance.Spacing.xs) {
            Button("Update", action: update)
                .disabled(finding.recommendedVersion == nil || declaration == nil || updatedTo != nil)
                .help(updateHelp)
            Button("Copy", action: copy)
                .disabled(finding.recommendedVersion == nil)
                .help("Copy the safe version")
                .contextMenu {
                    Button("Copy Safe Version", action: copy)
                    Button("Copy Safe group:artifact:version", action: copyCoordinates)
                }
        }
        .controlSize(.small)
    }

    private var updateHelp: String {
        if let updatedTo { return "Already changed to \(updatedTo). Reload the project to download it." }
        guard let version = finding.recommendedVersion else { return "There is no version to update to." }
        guard let declaration else {
            return "This version isn't written in your build files: it comes from another library or a BOM. Copy \(version) and change it where the library is declared."
        }
        return "Change the version to \(version) in \(declaration)."
    }
}

private struct IDEDependencyAdvisoryList: View {
    let finding: IDEDependencyFinding

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: IDEAppearance.Spacing.sm) {
                ForEach(finding.matches) { match in
                    HStack(alignment: .firstTextBaseline, spacing: IDEAppearance.Spacing.sm) {
                        IDEDependencySeverityBadge(severity: match.severity, score: match.advisory.score)
                            .frame(width: 110, alignment: .leading)
                        VStack(alignment: .leading, spacing: IDEAppearance.Spacing.xxs) {
                            HStack(spacing: IDEAppearance.Spacing.sm) {
                                Link(match.advisory.displayID, destination: match.advisory.url)
                                    .font(IDEAppearance.Typography.caption)
                                if match.advisory.displayID != match.advisory.id {
                                    Text(match.advisory.id)
                                        .font(IDEAppearance.Typography.monoSmall)
                                        .foregroundStyle(IDEAppearance.ColorToken.muted)
                                }
                                Text(fixText(match.fix))
                                    .font(IDEAppearance.Typography.caption)
                                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                            }
                            if let summary = match.advisory.summary {
                                Text(summary)
                                    .font(IDEAppearance.Typography.caption)
                                    .foregroundStyle(IDEAppearance.ColorToken.foreground)
                                    .textSelection(.enabled)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                }
            }
            .padding(IDEAppearance.Spacing.md)
        }
    }

    private func fixText(_ fix: IDEAdvisoryFix) -> String {
        switch fix {
        case .fixed(let version): "· fixed in \(version)"
        case .none: "· no fix released"
        case .unknown: ""
        }
    }
}

/// The controls at the right end of the panel's header: run the analysis again, or stop it.
struct IDEDependencyAuditControls: View {
    @Environment(IDEWorkspace.self) private var workspace

    var body: some View {
        HStack(spacing: IDEAppearance.Spacing.sm) {
            if workspace.dependencyAudit.isRunning {
                IDEIconButton(systemImage: "stop.fill", help: "Stop the Analysis", isDisabled: false) {
                    workspace.stopDependencyAudit()
                }
            } else {
                IDEIconButton(systemImage: "arrow.clockwise", help: "Check Dependencies Again", isDisabled: !workspace.hasOpenProject) {
                    workspace.analyzeDependencyVulnerabilities()
                }
            }
        }
    }
}
