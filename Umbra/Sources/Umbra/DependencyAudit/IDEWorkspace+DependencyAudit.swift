import AppKit
import EditorIntelligence
import Foundation

extension IDEWorkspace {
    /// The Vulnerabilities tab is offered once an analysis was asked for in this window.
    var showsDependencyAuditTab: Bool { dependencyAudit.hasStarted }

    /// Tools ▸ Check Dependencies for Vulnerabilities…: looks every Gradle or Maven library of the
    /// project up on osv.dev and shows the result in the Vulnerabilities tab. Only the libraries' names
    /// and versions are sent.
    func analyzeDependencyVulnerabilities() {
        guard hasOpenProject else {
            notifications.post("Open a project to check its dependencies", category: .general, severity: .warning)
            return
        }
        guard !dependencyAudit.isRunning else {
            bottomTabs.show(.dependencyAudit)
            return
        }
        let packages = dependencyAuditPackages()
        if packages.isEmpty {
            dependencyAudit.fail("No Gradle or Maven libraries to check. Open a Gradle or Maven project and let it finish syncing, then try again.")
        } else {
            dependencyAudit.start(packages: packages) { [weak self] report in
                await self?.dependencyDeclarations(for: report) ?? [:]
            }
        }
        bottomTabs.show(.dependencyAudit)
    }

    func stopDependencyAudit() {
        dependencyAudit.cancel()
    }

    /// The project's libraries as osv.dev knows them: one entry per `group:artifact:version` on a
    /// compile or runtime classpath, transitive ones included. Jars that are not from a Gradle or Maven
    /// repository have no coordinates and are left out.
    func dependencyAuditPackages() -> [IDEAuditPackage] {
        let packages = externalLibraries.libraries.compactMap { library -> IDEAuditPackage? in
            let coordinates = library.coordinates
            guard coordinates.origin != .local, !coordinates.group.isEmpty, !coordinates.artifact.isEmpty,
                  !coordinates.version.isEmpty else { return nil }
            return .maven(group: coordinates.group, artifact: coordinates.artifact, version: coordinates.version)
        }
        return Array(Set(packages)).sorted { ($0.name, $0.version) < ($1.name, $1.version) }
    }

    // MARK: - Changing a version

    /// The project's build files as the user sees them: the open buffer where there is one, else the file.
    private func dependencyBuildFiles() async -> [IDEDependencyBuildFile] {
        guard let root = project.rootURL else { return [] }
        let onDisk = await runDetached { IDEDependencyBuildFiles.read(under: root) }
        return onDisk.map { file in
            openBufferText(for: file.url).map { IDEDependencyBuildFile(url: file.url, text: $0) } ?? file
        }
    }

    private static func coordinates(of package: IDEAuditPackage) -> (group: String, artifact: String)? {
        let parts = package.name.split(separator: ":", maxSplits: 1).map(String.init)
        return parts.count == 2 ? (parts[0], parts[1]) : nil
    }

    /// Where each finding that has a version to move to has its own version written, for Update.
    func dependencyDeclarations(for report: IDEDependencyAuditReport) async -> [String: String] {
        let candidates = report.findings.filter { $0.recommendedVersion != nil }
        guard !candidates.isEmpty else { return [:] }
        let files = await dependencyBuildFiles()
        var found: [String: String] = [:]
        for finding in candidates {
            guard let version = finding.recommendedVersion, let name = Self.coordinates(of: finding.package) else { continue }
            let edits = IDEDependencyVersionEditor.edits(
                group: name.group, artifact: name.artifact, from: finding.package.version, to: version, in: files
            )
            var places: [String] = []
            for edit in edits where !places.contains(edit.summary) { places.append(edit.summary) }
            if !places.isEmpty { found[finding.id] = places.joined(separator: ", ") }
        }
        return found
    }

    /// Writes the safe version into the build file that declares the library, as one undoable edit
    /// (Edit ▸ Undo, and Local History). A buffer that is open changes in the editor and stays unsaved.
    func updateVulnerableDependency(_ findingID: String) {
        guard let finding = dependencyAudit.report?.findings.first(where: { $0.id == findingID }),
              let version = finding.recommendedVersion else { return }
        Task { [weak self] in await self?.performDependencyUpdate(finding, to: version) }
    }

    private func performDependencyUpdate(_ finding: IDEDependencyFinding, to version: String) async {
        guard dependencyAudit.updated[finding.id] == nil, let name = Self.coordinates(of: finding.package) else { return }
        let files = await dependencyBuildFiles()
        let edits = IDEDependencyVersionEditor.edits(
            group: name.group, artifact: name.artifact, from: finding.package.version, to: version, in: files
        )
        guard !edits.isEmpty else {
            notifications.post(
                "Couldn't find where \(name.artifact) is declared",
                detail: "Its version isn't written in a pom.xml, build.gradle(.kts) or version catalog of this project. "
                    + "Copy \(version) and change it where the library comes from.",
                severity: .warning
            )
            return
        }
        let texts = Dictionary(files.map { ($0.url, $0.text) }, uniquingKeysWith: { first, _ in first })
        let edit = IDEDependencyVersionEditor.workspaceEdit(
            from: edits, texts: texts, title: "Update \(name.artifact) to \(version)"
        )
        let openFiles = Set(edits.map(\.file).filter { openBufferText(for: $0) != nil })
        let result = await refactorings.apply(edit)
        refactorings.refreshAfterEdit(result)
        if let failure = result.failures.values.first, result.appliedFiles.isEmpty {
            notifications.post("Couldn't update \(name.artifact)", detail: failure, severity: .error)
            return
        }
        dependencyAudit.markUpdated(finding.id, to: version)
        let fileNames = Array(Set(edits.map { $0.file.lastPathComponent })).sorted().joined(separator: ", ")
        var detail = "\(finding.package.version) → \(version) in \(fileNames)."
        if !openFiles.isEmpty { detail += " Save the file, then reload the project to download it." } else { detail += " Reload the project to download it." }
        notifications.post("Updated \(name.artifact) to \(version)", detail: detail, severity: .success)
    }

    // MARK: - Copying

    func copyDependencySafeVersion(_ findingID: String) {
        guard let version = dependencyAudit.report?.findings.first(where: { $0.id == findingID })?.recommendedVersion else { return }
        copyDependencyText(version)
    }

    /// `group:artifact:version`, for a build file.
    func copyDependencySafeCoordinates(_ findingID: String) {
        guard let finding = dependencyAudit.report?.findings.first(where: { $0.id == findingID }),
              let version = finding.recommendedVersion else { return }
        copyDependencyText("\(finding.package.name):\(version)")
    }

    func copyDependencyText(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
