import AppKit
import JavaIntelligence
import SwiftIntelligence
import SwiftUI

/// Code ▸ Inspect Code… (and the second step of Run Inspection by Name…): which files, with
/// which profile. Analyze lists the findings in a Problems tab; Fix All applies a named
/// inspection's fixes straight away.
struct IDEInspectCodeSheet: View {
    @Environment(IDEWorkspace.self) private var workspace
    let request: IDEInspectCodeRequest

    private enum Choice: Hashable {
        case project, module, directory, currentFile, selectedFiles, uncommitted, openFiles
    }

    @State private var language: IDEInspectionLanguage = .java
    @State private var choice: Choice = .project
    @State private var modulePath = ""
    @State private var directory: URL?
    @State private var includeTests = true
    @State private var masks = ""
    @State private var includeProjectRules = false
    @State private var source: IDEWorkspaceInspections.Source = .global(IDEInspectionProfiles.defaultName)
    @State private var isBusy = false

    private var inspections: IDEWorkspaceInspections { workspace.inspections }

    private var modules: [(path: String, directory: URL)] {
        (workspace.javaSupport.projectModel?.subprojects ?? [])
            .filter { !$0.sourceSets.isEmpty }
            .map { ($0.path, $0.directory) }
    }

    private var openFiles: [URL] {
        workspace.workbench.allDocuments().compactMap(\.url).filter { $0.pathExtension == language.fileExtension }
    }

    private var uncommittedFiles: [URL] {
        guard let root = workspace.project.rootURL else {
            return []
        }
        return workspace.gitStatus.changes
            .map { URL(fileURLWithPath: $0.path, relativeTo: root).standardizedFileURL }
            .filter { $0.pathExtension == language.fileExtension }
    }

    /// What the chosen option covers, before it becomes one language's scope type.
    private var scopeKind: (java: JavaInspectionScope.Kind, swift: SwiftInspectionScope.Kind)? {
        switch choice {
        case .project:
            return (.project, .project)
        case .module:
            guard let match = modules.first(where: { $0.path == modulePath }) else {
                return nil
            }
            return (.module(directory: match.directory), .project)
        case .directory:
            guard let target = directory ?? workspace.project.rootURL else {
                return nil
            }
            return (.directory(target), .directory(target))
        case .currentFile:
            guard let file = request.currentFile else {
                return nil
            }
            return (.files([file]), .files([file]))
        case .selectedFiles:
            guard !request.selectedFiles.isEmpty else {
                return nil
            }
            return (.files(request.selectedFiles), .files(request.selectedFiles))
        case .uncommitted:
            return (.uncommitted(uncommittedFiles), .uncommitted(uncommittedFiles))
        case .openFiles:
            return (.openFiles(openFiles), .openFiles(openFiles))
        }
    }

    private var isScopeComplete: Bool { scopeKind != nil }

    private var title: String {
        request.rule.map { "Run Inspection: \($0.title)" } ?? "Inspect \(language.title) Code"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: IDEAppearance.Spacing.md) {
            Text(title).font(IDEAppearance.Typography.sidebarHeader)
            if let rule = request.rule {
                Text(rule.summary)
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !request.isLanguageFixed {
                Picker("Language", selection: $language) {
                    Text("Java").tag(IDEInspectionLanguage.java)
                    Text("Swift").tag(IDEInspectionLanguage.swift)
                }
                .pickerStyle(.segmented)
            }
            Picker("Scope", selection: $choice) {
                Text("Whole project").tag(Choice.project)
                if language == .java, !modules.isEmpty { Text("Module").tag(Choice.module) }
                Text("Directory").tag(Choice.directory)
                if request.currentFile != nil { Text("Current file").tag(Choice.currentFile) }
                if !request.selectedFiles.isEmpty { Text("Selected files (\(request.selectedFiles.count))").tag(Choice.selectedFiles) }
                Text("Uncommitted files (\(uncommittedFiles.count))").tag(Choice.uncommitted)
                Text("Open files (\(openFiles.count))").tag(Choice.openFiles)
            }
            if choice == .module {
                Picker("Module", selection: $modulePath) {
                    ForEach(modules, id: \.path) { Text($0.path).tag($0.path) }
                }
            }
            if choice == .directory {
                HStack {
                    Text(directory?.path ?? workspace.project.rootURL?.path ?? "No folder")
                        .lineLimit(1)
                        .truncationMode(.head)
                        .foregroundStyle(IDEAppearance.ColorToken.muted)
                    Spacer()
                    Button("Choose…") { chooseDirectory() }
                }
            }
            Toggle("Include test sources", isOn: $includeTests)
            HStack {
                Text("File masks")
                IDESearchField(text: $masks, placeholder: language == .java ? "*.java, !**/generated/**" : "*.swift, !**/Generated/**", symbol: nil)
            }
            Toggle("Include project-wide inspections (slower)", isOn: $includeProjectRules)
                .help(language == .java
                    ? "Unused declaration, weaker access, void return and constant parameter checks search the whole project"
                    : "Unused declaration looks for names nothing else in the project writes")
            Picker("Profile", selection: $source) {
                if inspections.hasProjectProfile { Text("Project").tag(IDEWorkspaceInspections.Source.project) }
                ForEach(inspections.store.names, id: \.self) { Text($0).tag(IDEWorkspaceInspections.Source.global($0)) }
            }
            HStack {
                Button("Configure Profile…") {
                    close()
                    workspace.requestedSettingsDomain = language.settingsDomain
                    workspace.showSettings()
                }
                Spacer()
                Button("Cancel", role: .cancel) { close() }
                    .keyboardShortcut(.cancelAction)
                if let rule = request.rule, rule.hasQuickFix {
                    Button("Fix All") { fixAll(rule: rule) }
                        .disabled(!isScopeComplete || isBusy)
                }
                Button("Analyze") { analyze() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!isScopeComplete || isBusy)
            }
        }
        .padding(IDEAppearance.Spacing.lg)
        .frame(width: 460)
        .onAppear { configureDefaults() }
        .onChange(of: language) { if language == .swift, choice == .module { choice = .project } }
    }

    private func configureDefaults() {
        language = request.language
        source = inspections.activeSource
        modulePath = modules.first?.path ?? ""
        directory = request.directory
        if request.directory != nil {
            choice = .directory
        } else if !request.selectedFiles.isEmpty {
            choice = .selectedFiles
        } else if request.rule != nil, request.currentFile != nil {
            choice = .currentFile
        }
    }

    private func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = directory ?? workspace.project.rootURL
        if panel.runModal() == .OK { directory = panel.url }
    }

    private func close() {
        workspace.inspectionRuns.pendingScopeRequest = nil
    }

    private func launch() -> IDEInspectionLaunch? {
        guard let kind = scopeKind else {
            return nil
        }
        switch language {
        case .java:
            let profile = inspections.profile(for: source) ?? inspections.activeProfile
            return IDEInspectionLaunch(
                scope: JavaInspectionScope(kind: kind.java, includeTests: includeTests, fileMasks: masks), profile: profile,
                profileName: inspections.title(for: source),
                onlyRules: request.rule.flatMap { JavaInspectionRule(code: $0.code) }.map { [$0] },
                includeProjectRules: includeProjectRules
            )
        case .swift:
            let profile = (inspections.profile(for: source) ?? inspections.activeProfile).swift
            return IDEInspectionLaunch(
                swiftScope: SwiftInspectionScope(kind: kind.swift, includeTests: includeTests, fileMasks: masks),
                profile: profile, profileName: inspections.title(for: source), root: workspace.project.rootURL,
                onlyRules: request.rule.flatMap { SwiftInspectionRule(code: $0.code) }.map { [$0] },
                includeProjectRules: includeProjectRules
            )
        }
    }

    private func analyze() {
        guard let launch = launch() else {
            return
        }
        close()
        workspace.startInspection(launch)
    }

    private func fixAll(rule: IDEInspectionRuleInfo) {
        guard let launch = launch() else {
            return
        }
        isBusy = true
        let root = workspace.project.rootURL
        let roots = root.map { [$0] } ?? []
        let classifier = JavaInspectionFileClassifier(projectRoot: root, testRoots: workspace.javaTestSourceRoots)
        Task {
            let files = await Task.detached(priority: .userInitiated) { () -> [URL] in
                switch launch.backend {
                case .java(let scope, _, _, _):
                    scope.resolve(projectRoots: roots, classifier: classifier)
                case .swift(let scope, _, _, _, _):
                    scope.resolve(projectRoots: roots)
                }
            }.value
            let outcome = await workspace.fixAll(ruleCodes: [rule.code], language: launch.language, in: files)
            close()
            if outcome.fixedCount == 0 {
                workspace.notifications.post("Nothing to fix", detail: rule.title)
            } else {
                workspace.notifications.post(
                    "Fixed \(outcome.fixedCount) problem\(outcome.fixedCount == 1 ? "" : "s") in \(outcome.fileCount) "
                        + "file\(outcome.fileCount == 1 ? "" : "s")",
                    detail: rule.title, action: .showSourceControl
                )
            }
        }
    }
}

/// Code ▸ Run Inspection by Name…: a search over every inspection; Return picks one and asks for
/// the scope.
struct IDEInspectionByNameSheet: View {
    @Environment(IDEWorkspace.self) private var workspace
    @State private var query = ""
    @State private var language: IDEInspectionLanguage = .java
    @State private var highlighted: IDEInspectionRuleInfo?
    @FocusState private var isFilterFocused: Bool
    @FocusState private var isListFocused: Bool

    private var matches: [IDEInspectionRuleInfo] {
        IDEInspectionByNameOrder.matches(rules: language.rules, query: query)
    }

    private var visibleMatches: [IDEInspectionRuleInfo] {
        IDEInspectionByNameOrder.visible(matches)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: IDEAppearance.Spacing.sm) {
            Text("Run Inspection by Name").font(IDEAppearance.Typography.sidebarHeader)
            Picker("Language", selection: $language) {
                Text("Java").tag(IDEInspectionLanguage.java)
                Text("Swift").tag(IDEInspectionLanguage.swift)
            }
            .pickerStyle(.segmented)
            .onChange(of: language) { _, _ in highlighted = nil }
            IDESearchField(text: $query, placeholder: "Inspection name", focused: $isFilterFocused) {
                    pick(highlighted ?? visibleMatches.first)
                }
                .onKeyPress(.downArrow) {
                    if highlighted == nil { highlighted = visibleMatches.first }
                    isListFocused = true
                    return .handled
                }
                .onKeyPress(.escape) {
                    guard !query.isEmpty else {
                        return .ignored
                    }
                    query = ""
                    return .handled
                }
            HStack(alignment: .top, spacing: IDEAppearance.Spacing.md) {
                List(visibleMatches, id: \.self, selection: $highlighted) { rule in
                    HStack {
                        Text(rule.title)
                        Spacer()
                        Text(rule.groupTitle)
                            .font(IDEAppearance.Typography.caption)
                            .foregroundStyle(IDEAppearance.ColorToken.muted)
                    }
                    .tag(rule)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { pick(rule) }
                    .accessibilityAction { pick(rule) }
                }
                .frame(minHeight: 260)
                .focused($isListFocused)
                .onKeyPress(.return) {
                    guard let rule = highlighted ?? visibleMatches.first else {
                        return .ignored
                    }
                    pick(rule)
                    return .handled
                }
                .onChange(of: query) { _, _ in
                    if let highlighted, !visibleMatches.contains(highlighted) {
                        self.highlighted = nil
                    }
                }
                VStack(alignment: .leading, spacing: 6) {
                    if let rule = highlighted ?? visibleMatches.first {
                        Text(rule.title).font(IDEAppearance.Typography.sidebarHeader)
                        Text(rule.summary).font(IDEAppearance.Typography.body)
                        Text(rule.hasQuickFix ? "Has a quick fix" : "No quick fix")
                            .font(IDEAppearance.Typography.caption)
                            .foregroundStyle(IDEAppearance.ColorToken.muted)
                    }
                    Spacer()
                }
                .frame(width: 200, alignment: .topLeading)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { workspace.inspectionRuns.isNamePickerPresented = false }
                    .keyboardShortcut(.cancelAction)
                Button("Continue") { pick(highlighted ?? visibleMatches.first) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(visibleMatches.isEmpty)
            }
        }
        .padding(IDEAppearance.Spacing.lg)
        .frame(width: 640)
        .onAppear {
            language = workspace.inspectionRuns.nameQueryLanguage
            isFilterFocused = true
        }
    }

    private func pick(_ rule: IDEInspectionRuleInfo?) {
        guard let rule else {
            return
        }
        workspace.inspectionRuns.isNamePickerPresented = false
        workspace.presentRunInspectionByName(rule: rule)
    }
}

/// Painted Run Inspection by Name order: title-sorted, then the words in the query.
enum IDEInspectionByNameOrder {
    static let visibleLimit = 200

    static func matches(rules: [IDEInspectionRuleInfo], query: String) -> [IDEInspectionRuleInfo] {
        let words = query.lowercased().split(separator: " ").map(String.init)
        let sorted = rules.sorted { $0.title < $1.title }
        guard !words.isEmpty else {
            return sorted
        }
        return sorted.filter { rule in
            let haystack = (rule.title + " " + rule.code + " " + rule.groupTitle).lowercased()
            return words.allSatisfy { haystack.contains($0) }
        }
    }

    static func visible(_ matches: [IDEInspectionRuleInfo]) -> [IDEInspectionRuleInfo] {
        Array(matches.prefix(visibleLimit))
    }
}
