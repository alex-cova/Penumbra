import JavaIntelligence
import SwiftUI

/// Run or Debug in a Gradle module that has neither `run` nor `bootRun`: which task to launch.
struct IDEGradleRunTaskPrompt: Equatable {
    /// `:` for the root project, `:app` for a module.
    let projectPath: String
    let tasks: [JavaGradleProjectModel.GradleTask]
    let launchMode: JavaLaunchMode
}

/// Lists a module's Gradle tasks for Run to launch. The pick is saved as the module's run
/// configuration, so the question comes up once.
struct IDEGradleTaskPickerSheet: View {
    @Environment(IDEWorkspace.self) private var workspace
    let prompt: IDEGradleRunTaskPrompt
    @State private var query = ""
    @State private var selection: String?
    @FocusState private var isFilterFocused: Bool
    @FocusState private var isListFocused: Bool

    /// Alphabetical groups and tasks, filtered by name, description or group.
    private var groups: [JavaGradleProjectModel.TaskGroup] {
        IDEGradleTaskPickerOrder.groups(tasks: prompt.tasks, query: query)
    }

    private var keyboardIDs: [String] { IDEGradleTaskPickerOrder.keyboardIDs(groups) }

    private var moduleName: String {
        prompt.projectPath == ":" ? "the root project" : prompt.projectPath
    }

    private var verb: String {
        prompt.launchMode == .debug ? "Debug" : "Run"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: IDEAppearance.Spacing.md) {
            Text("Choose a Gradle Task")
                .font(IDEAppearance.Typography.brandTitle)
                .foregroundStyle(IDEAppearance.ColorToken.foreground)

            Text("\(moduleName) has no run or bootRun task. Choose the task to \(verb.lowercased()):")
                .font(IDEAppearance.Typography.body)
                .foregroundStyle(IDEAppearance.ColorToken.foreground)

            IDESearchField(text: $query, placeholder: "Filter tasks", focused: $isFilterFocused)
                .onKeyPress(.downArrow) {
                    if selection == nil { selection = keyboardIDs.first }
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

            List(selection: $selection) {
                ForEach(groups, id: \.name) { group in
                    Section(group.displayName) {
                        ForEach(group.tasks, id: \.name) { task in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(task.name)
                                    .font(IDEAppearance.Typography.monoSmall)
                                    .foregroundStyle(IDEAppearance.ColorToken.foreground)
                                if !task.description.isEmpty {
                                    Text(task.description)
                                        .font(IDEAppearance.Typography.caption)
                                        .foregroundStyle(IDEAppearance.ColorToken.muted)
                                        .lineLimit(1)
                                }
                            }
                            .tag(task.name)
                            .contentShape(Rectangle())
                            .onTapGesture(count: 2) { workspace.run.chooseGradleRunTask(task.name) }
                            .accessibilityAction { workspace.run.chooseGradleRunTask(task.name) }
                        }
                    }
                }
            }
            .frame(height: 260)
            .focused($isListFocused)
            .onKeyPress(.return) {
                guard let selection else {
                    return .ignored
                }
                workspace.run.chooseGradleRunTask(selection)
                return .handled
            }
            .onChange(of: query) { _, _ in
                if let selection, !keyboardIDs.contains(selection) {
                    self.selection = nil
                }
            }

            Text("Your choice is saved as a run configuration. Change it with Edit Configurations.")
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.muted)

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { workspace.run.dismissGradleRunTaskPrompt() }
                    .keyboardShortcut(.cancelAction)
                Button(verb) {
                    if let selection { workspace.run.chooseGradleRunTask(selection) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(selection == nil)
            }
        }
        .padding(IDEAppearance.Spacing.lg)
        .frame(width: 440)
        .onAppear { isFilterFocused = true }
    }
}

/// The displayed Gradle task order, shared with keyboard navigation.
enum IDEGradleTaskPickerOrder {
    static func groups(tasks: [JavaGradleProjectModel.GradleTask], query: String) -> [JavaGradleProjectModel.TaskGroup] {
        let needle = query.trimmingCharacters(in: .whitespaces)
        let filtered = needle.isEmpty ? tasks : tasks.filter { task in
            task.name.localizedCaseInsensitiveContains(needle)
                || task.description.localizedCaseInsensitiveContains(needle)
                || task.group.localizedCaseInsensitiveContains(needle)
        }
        return JavaGradleProjectModel.groupTasks(filtered)
    }

    static func keyboardIDs(_ groups: [JavaGradleProjectModel.TaskGroup]) -> [String] {
        groups.flatMap { $0.tasks.map(\.name) }
    }
}
