import AppKit
import EditorIntelligence
import JavaIntelligence
import Penumbra
import SwiftUI

// swiftlint:disable file_length

struct IDEPreferencesJavaPane: View {
    @Bindable var preferences: IDEPreferences

    /// One section per concern, each reading only its own preferences. With Observation,
    /// typing in a text field re-evaluates that section alone instead of the whole page.
    var body: some View {
        IDEPreferencesJDKSection()
        IDEJavaGradleSection(preferences: preferences)
        IDEJavaMavenSection(preferences: preferences)
        IDEJavaRunSection(preferences: preferences)
        IDEJavaCoverageSection(preferences: preferences)
        IDEJavaProfilingSection(preferences: preferences)
        IDEJavaHeapDumpSection(preferences: preferences)
        IDEJavaAnalysisSection(preferences: preferences)
        IDEJavaPostfixSection(preferences: preferences)
        IDEJavaImportsSection(preferences: preferences)
        IDEJavaReformatSection(preferences: preferences)
        IDEJavaGutterIconsSection(preferences: preferences)
        IDEFrameworkGutterIconsSection(preferences: preferences)
        IDEPreferencesIntentionsPane(preferences: preferences)
        IDEPreferencesInspectionsPane(preferences: preferences)
    }
}

private struct IDEJavaGradleSection: View {
    @Bindable var preferences: IDEPreferences

    var body: some View {
        IDESettingsSection(
            "Gradle",
            footer: "Resolves modules and dependencies when a Gradle project opens. Build scripts still run only after you trust the project. A " +
                "first sync may download a Gradle distribution."
        ) {
            IDESettingsToggle("Sync Gradle Projects", isOn: $preferences.javaGradleAutoSync)

            IDEPreferencesStepper(
                title: "Sync Timeout",
                value: $preferences.javaGradleSyncTimeoutSeconds,
                range: 30...3_600,
                step: 30,
                valueWidth: 48,
                valueSuffix: "s"
            )
            IDEPreferencesStepper(
                title: "Test History Age", value: $preferences.gradleTestHistoryDays,
                range: 1...365, step: 1, valueWidth: 48, valueSuffix: "d"
            )
            IDEPreferencesStepper(
                title: "Test History Disk Limit", value: $preferences.gradleTestHistoryGiB,
                range: 1...500, step: 1, valueWidth: 60, valueSuffix: " GiB"
            )
        }
    }
}

private struct IDEJavaMavenSection: View {
    @Bindable var preferences: IDEPreferences

    var body: some View {
        IDESettingsSection(
            "Maven",
            footer: "Reading POMs needs no trust. Goals and downloads run only after you trust the project."
        ) {
            IDESettingsToggle("Read Maven Projects", isOn: $preferences.javaMavenAutoRead)
            IDESettingsToggle(
                "Download Dependencies",
                isOn: $preferences.javaMavenDownloadDependencies,
                detail: "Fetches jars that are not already in the local repository."
            )
            VStack(alignment: .leading, spacing: IDEAppearance.Spacing.xs) {
                Text("Maven Executable")
                IDETextField(text: $preferences.javaMavenExecutable, placeholder: "mvn on PATH", font: IDEAppearance.Typography.monoSmall)
                Text("Used when the project has no mvnw. Empty looks up mvn.")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
            }
            VStack(alignment: .leading, spacing: IDEAppearance.Spacing.xs) {
                Text("User Settings File")
                IDETextField(text: $preferences.javaMavenSettingsFile, placeholder: "~/.m2/settings.xml", font: IDEAppearance.Typography.monoSmall)
                Text("Passed as mvn -s. Empty uses Maven's own settings lookup.")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
            }
            IDEPreferencesStepper(
                title: "Goal Timeout",
                value: $preferences.javaMavenGoalTimeoutSeconds,
                range: 30...3_600,
                step: 30,
                valueWidth: 48,
                valueSuffix: "s"
            )
        }
    }
}

private struct IDEJavaRunSection: View {
    @Bindable var preferences: IDEPreferences

    var body: some View {
        IDESettingsSection(
            "Run",
            footer: "Running a class or a test from its gutter button makes a temporary run configuration. Only the newest few are kept, shown " +
                "faded in the run picker; Save Configuration keeps one for good."
        ) {
            IDEPreferencesStepper(
                title: "Temporary Configurations",
                value: $preferences.runTemporaryConfigurationLimit,
                range: 1...50,
                valueWidth: 32
            )
        }
    }
}

private struct IDEJavaCoverageSection: View {
    @Bindable var preferences: IDEPreferences
    @Environment(IDEWorkspace.self) private var workspace

    var body: some View {
        IDESettingsSection(
            "Coverage",
            footer: "Run ▸ Run with Coverage starts the program or the tests with the JaCoCo agent and paints the lines the run executed. Editing a " +
                "file removes its colours, since they describe the text that ran."
        ) {
            IDESettingsToggle("Show Coverage in the Editor", isOn: $preferences.javaCoverageShowsInEditor)
                .onChange(of: preferences.javaCoverageShowsInEditor) {
                    workspace.refreshCoverageBands()
                }
            IDESettingsToggle(
                "Include Test Sources",
                isOn: $preferences.javaCoverageIncludesTests,
                detail: "Reports on the test classes too."
            )
            VStack(alignment: .leading, spacing: IDEAppearance.Spacing.xs) {
                Text("Package Filter")
                IDETextField(
                    text: $preferences.javaCoveragePackageFilter,
                    placeholder: "com.acme, org.example.util",
                    font: IDEAppearance.Typography.monoSmall
                )
                Text("Limits the report to these packages and their subpackages. Empty reports on all of them.")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
            }
            IDESettingsToggle(
                "Clear Coverage on the Next Run",
                isOn: $preferences.javaCoverageClearsOnRun,
                detail: "Off keeps the previous colours until the new report is ready."
            )
            IDESettingsToggle("Open the Coverage Tab After a Run", isOn: $preferences.javaCoverageOpensWindow)
        }
    }
}

private struct IDEJavaProfilingSection: View {
    @Bindable var preferences: IDEPreferences
    @Environment(IDEWorkspace.self) private var workspace

    var body: some View {
        IDESettingsSection(
            "Profiling",
            footer: "Profile uses Java Flight Recorder, which comes with the JDK (Java 11 or newer). Nothing is attached to a running program: the " +
                "recording is made by the JVM Umbra starts. 0 keeps the recording settings' own value; the period, allocation rate and wait " +
                "threshold need Java 17, and a custom .jfc file carries them on older JDKs."
        ) {
            IDESettingsPicker("Recording Settings", selection: $preferences.javaProfileSettings) {
                Text("Profile (about 2% overhead)").tag("profile")
                Text("Default (about 1%)").tag("default")
                Text("Custom .jfc file").tag("custom")
            }
            if preferences.javaProfileSettings == "custom" {
                IDESettingsRow("Settings File") {
                    HStack(spacing: IDEAppearance.Spacing.xs) {
                        Text(preferences.javaProfileSettingsFile.isEmpty
                            ? "None chosen" : URL(fileURLWithPath: preferences.javaProfileSettingsFile).lastPathComponent)
                            .font(IDEAppearance.Typography.caption)
                            .foregroundStyle(IDEAppearance.ColorToken.muted)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Button("Choose…") {
                            let panel = NSOpenPanel()
                            panel.canChooseFiles = true
                            panel.canChooseDirectories = false
                            panel.message = "Choose a Java Flight Recorder settings file (.jfc), made in JDK Mission Control."
                            panel.allowsOtherFileTypes = true
                            if panel.runModal() == .OK, let url = panel.url { preferences.javaProfileSettingsFile = url.path }
                        }
                        .controlSize(.small)
                    }
                }
            }
            IDEPreferencesStepper(
                title: "CPU Sample Period",
                value: $preferences.javaProfileSamplePeriod,
                range: 0...100,
                valueWidth: 40,
                valueSuffix: "ms"
            )
            IDEPreferencesStepper(
                title: "Stack Depth",
                value: $preferences.javaProfileStackDepth,
                range: 16...JavaFlightRecorder.maximumStackDepth,
                step: 16,
                valueWidth: 40
            )
            IDEPreferencesStepper(
                title: "Allocation Samples per Second",
                value: $preferences.javaProfileAllocationRate,
                range: 0...5_000,
                step: 50,
                valueWidth: 48,
                valueSuffix: "/s"
            )
            IDEPreferencesStepper(
                title: "Shortest Wait Recorded",
                value: $preferences.javaProfileWaitThreshold,
                range: 0...1_000,
                step: 5,
                valueWidth: 48,
                valueSuffix: "ms"
            )
            IDESettingsToggle(
                "Show Live Charts While Running",
                isOn: $preferences.javaProfileShowsLiveCharts,
                detail: "Opens the profiler when a run starts, with CPU, heap and thread charts, Capture Snapshot and Perform GC. The report fills " +
                    "in when the program ends."
            )
            IDESettingsToggle(
                "Show Profile Hints in the Editor",
                isOn: $preferences.javaProfileLineHints,
                detail: "Each line of an open Java file gets its share of the profile you are looking at, and the hottest lines are tinted. It " +
                    "replaces the Git blame column while it is showing."
            )
            .onChange(of: preferences.javaProfileLineHints) { workspace.profiler.lineHintsPreferenceChanged() }
            IDESettingsToggle("Open the Recording After a Run", isOn: $preferences.javaProfileOpensRecording)
            IDEPreferencesStepper(
                title: "Ask Before Reading Over",
                value: $preferences.javaProfileConfirmMegabytes,
                range: 50...5_000,
                step: 50,
                valueWidth: 48,
                valueSuffix: "MB"
            )
        }
    }
}

private struct IDEJavaHeapDumpSection: View {
    @Bindable var preferences: IDEPreferences
    @Environment(IDEWorkspace.self) private var workspace
    @State private var usage: (indexes: Int64, dumps: Int64)?

    var body: some View {
        IDESettingsSection(
            "Heap Dumps",
            footer: "A heap dump (.hprof, or .hprof.gz) opens in the analyzer. Its object index (instances, references, dominators) is built on " +
                "request in Umbra's caches and reused until the dump changes; indexes of dumps that moved or changed are removed. The cap and " +
                "threshold apply to dumps opened afterwards."
        ) {
            IDEPreferencesStepper(
                title: "Keep Object Indexes Under",
                value: $preferences.javaHeapIndexCacheGigabytes,
                range: 5...500,
                step: 5,
                valueWidth: 48,
                valueSuffix: "GB"
            )
            IDEPreferencesStepper(
                title: "Leak Suspects Hold at Least",
                value: $preferences.javaHeapSuspectThreshold,
                range: 1...50,
                valueWidth: 40,
                valueSuffix: "%"
            )
            IDESettingsToggle(
                "Write Out-of-Memory Dumps to Umbra's Folder",
                isOn: $preferences.javaHeapDumpsToUmbraFolder,
                detail: "A run whose VM options turn on HeapDumpOnOutOfMemoryError without a HeapDumpPath writes its dump to Umbra's heap dump " +
                    "folder (in Application Support, never cleaned up, where Capture Heap Dump writes too) instead of the project folder. The Run " +
                    "console links the dump either way."
            )
            IDESettingsRow("On Disk") {
                HStack(spacing: IDEAppearance.Spacing.sm) {
                    Text(usageText)
                        .font(IDEAppearance.Typography.caption)
                        .foregroundStyle(IDEAppearance.ColorToken.muted)
                        .monospacedDigit()
                    Button("Show Dumps in Finder") {
                        if let folder = IDEWorkspace.heapDumpFolder() {
                            NSWorkspace.shared.activateFileViewerSelecting([folder])
                        }
                    }
                    Button("Clear Object Indexes") {
                        workspace.clearHeapDumpIndexes()
                        refreshUsage()
                    }
                    .help("Deletes every object index except those of this window's open heap dump tabs. Dumps are kept.")
                }
                .controlSize(.small)
            }
        }
        .onAppear { refreshUsage() }
    }

    private var usageText: String {
        guard let usage else {
            return "…"
        }
        let format = { (bytes: Int64) in ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
        return "Indexes \(format(usage.indexes)) · captured dumps \(format(usage.dumps))"
    }

    private func refreshUsage() {
        Task {
            let measured = await Task.detached(priority: .utility) { IDEWorkspace.heapDumpDiskUsage() }.value
            usage = measured
        }
    }
}

private struct IDEJavaAnalysisSection: View {
    @Bindable var preferences: IDEPreferences
    @Environment(IDEWorkspace.self) private var workspace

    var body: some View {
        IDESettingsSection("Analysis") {
            IDESettingsToggle(
                "Compiler Diagnostics",
                isOn: $preferences.javaCompilerDiagnostics,
                detail: "Checks open Java files with the JDK javac and lists errors under Problems."
            )
            .onChange(of: preferences.javaCompilerDiagnostics) {
                workspace.javaCompilerDiagnosticsPreferenceChanged()
            }

            IDESettingsToggle(
                "Semantic Highlighting",
                isOn: $preferences.semanticHighlighting,
                detail: "Colours types, methods, fields, parameters, and locals by role."
            )
            .onChange(of: preferences.semanticHighlighting) {
                workspace.semanticHighlightingPreferenceChanged()
            }

            Button("Inlay Hints…", action: workspace.showInlayHintSettings)
        }
    }
}

private struct IDEJavaPostfixSection: View {
    @Bindable var preferences: IDEPreferences
    @Environment(IDEWorkspace.self) private var workspace

    var body: some View {
        IDESettingsSection(
            "Postfix Completion",
            footer: "The expansion key applies a template when the caret is just after .key and the popup is closed. A word that is not a template " +
                "is typed normally. ⌘J in the IntelliJ keymap lists the templates that apply at the caret."
        ) {
            IDESettingsToggle("Enable Postfix Completion", isOn: postfixEnabled)
            IDESettingsPicker("Expand With", selection: postfixExpansionKey) {
                ForEach(PostfixExpansionKey.allCases, id: \.self) { key in
                    Text(key.title).tag(key)
                }
            }
            .disabled(!preferences.javaPostfix.isEnabled)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), alignment: .leading)], alignment: .leading, spacing: IDEAppearance.Spacing.xs) {
                ForEach(JavaPostfixConfiguration.builtInKeys, id: \.self) { key in
                    Toggle(key, isOn: postfixKeyBinding(key))
                        .toggleStyle(.checkbox)
                }
            }
            .disabled(!preferences.javaPostfix.isEnabled)
            VStack(alignment: .leading, spacing: IDEAppearance.Spacing.md) {
                Text("Custom Templates")
                    .font(IDEAppearance.Typography.body.weight(.semibold))
                    .foregroundStyle(IDEAppearance.ColorToken.foreground)
                ForEach(preferences.javaPostfix.customTemplates) { template in
                    IDEPostfixCustomTemplateRow(preferences: preferences, templateID: template.id)
                }
                Button("Add Template") {
                    updatePostfix { $0.customTemplates.append(JavaPostfixCustomTemplate(key: "")) }
                }
                .disabled(!preferences.javaPostfix.isEnabled)
            }
            .disabled(!preferences.javaPostfix.isEnabled)
        }
        .onChange(of: preferences.javaPostfix) {
            workspace.applyPreferencesToAllHosts()
        }
    }

    private var postfixEnabled: Binding<Bool> {
        Binding {
            preferences.javaPostfix.isEnabled
        } set: { isOn in
            updatePostfix { $0.isEnabled = isOn }
        }
    }

    private var postfixExpansionKey: Binding<PostfixExpansionKey> {
        Binding {
            preferences.javaPostfix.expansionKey
        } set: { key in
            updatePostfix { $0.expansionKey = key }
        }
    }

    private func postfixKeyBinding(_ key: String) -> Binding<Bool> {
        Binding {
            !preferences.javaPostfix.disabledKeys.contains(key)
        } set: { isOn in
            updatePostfix { configuration in
                if isOn {
                    configuration.disabledKeys.removeAll { $0 == key }
                } else if !configuration.disabledKeys.contains(key) {
                    configuration.disabledKeys.append(key)
                    configuration.disabledKeys.sort()
                }
            }
        }
    }

    private func updatePostfix(_ change: (inout JavaPostfixConfiguration) -> Void) {
        var configuration = preferences.javaPostfix
        change(&configuration)
        preferences.javaPostfix = configuration
    }
}

/// One user-written postfix template. A stable identity per template id, so editing one
/// template's fields does not rebuild the rows of the others.
private struct IDEPostfixCustomTemplateRow: View {
    @Bindable var preferences: IDEPreferences
    let templateID: UUID

    private var template: JavaPostfixCustomTemplate {
        preferences.javaPostfix.customTemplates.first { $0.id == templateID }
            ?? JavaPostfixCustomTemplate(key: "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: IDEAppearance.Spacing.sm) {
            HStack {
                IDETextField(text: templateBinding(\.key), placeholder: "Key", font: IDEAppearance.Typography.monoSmall)
                    .frame(width: 120)
                Picker("Applies to", selection: postfixApplicableTag) {
                    Text("Any").tag("any")
                    Text("Boolean").tag("boolean")
                    Text("Non-void").tag("nonVoid")
                    Text("Iterable").tag("iterable")
                    Text("Array").tag("array")
                    Text("String").tag("string")
                    Text("Number").tag("number")
                    Text("Class").tag("class")
                }
                .labelsHidden()
                .frame(width: 140)
                Spacer()
                Button("Remove") {
                    updatePostfix { $0.customTemplates.removeAll { $0.id == templateID } }
                }
            }
            if case .qualifiedClass = template.applicable {
                IDETextField(
                    text: postfixQualifiedClass,
                    placeholder: "Qualified class",
                    font: IDEAppearance.Typography.monoSmall
                )
            }
            IDETextField(
                text: templateBinding(\.body),
                placeholder: "Body ($EXPR$ is the receiver)",
                font: IDEAppearance.Typography.monoSmall,
                axis: .vertical
            )
            .lineLimit(2...6)
            Toggle("Apply to the topmost expression", isOn: templateBinding(\.topmost))
                .toggleStyle(.checkbox)
            Toggle("Use static import if possible", isOn: templateBinding(\.useStaticImport))
                .toggleStyle(.checkbox)
        }
        .padding(.vertical, IDEAppearance.Spacing.xs)
    }

    private func templateBinding<Value>(_ keyPath: WritableKeyPath<JavaPostfixCustomTemplate, Value>) -> Binding<Value> {
        Binding {
            template[keyPath: keyPath]
        } set: { newValue in
            updatePostfix { configuration in
                guard let index = configuration.customTemplates.firstIndex(where: { $0.id == templateID }) else {
                    return
                }
                configuration.customTemplates[index][keyPath: keyPath] = newValue
            }
        }
    }

    private var postfixApplicableTag: Binding<String> {
        Binding {
            switch template.applicable {
            case .any:
                return "any"
            case .boolean:
                return "boolean"
            case .nonVoid:
                return "nonVoid"
            case .iterable:
                return "iterable"
            case .array:
                return "array"
            case .string:
                return "string"
            case .number:
                return "number"
            case .qualifiedClass:
                return "class"
            }
        } set: { tag in
            updatePostfix { configuration in
                guard let index = configuration.customTemplates.firstIndex(where: { $0.id == templateID }) else {
                    return
                }
                let current = configuration.customTemplates[index].applicable
                configuration.customTemplates[index].applicable = switch tag {
                case "boolean":
                    .boolean
                case "nonVoid":
                    .nonVoid
                case "iterable":
                    .iterable
                case "array":
                    .array
                case "string":
                    .string
                case "number":
                    .number
                case "class":
                    if case .qualifiedClass(let name) = current { .qualifiedClass(name) } else { .qualifiedClass("") }
                default:
                    .any
                }
            }
        }
    }

    private var postfixQualifiedClass: Binding<String> {
        Binding {
            guard case .qualifiedClass(let name) = template.applicable else {
                return ""
            }
            return name
        } set: { name in
            updatePostfix { configuration in
                guard let index = configuration.customTemplates.firstIndex(where: { $0.id == templateID }) else {
                    return
                }
                configuration.customTemplates[index].applicable = .qualifiedClass(name)
            }
        }
    }

    private func updatePostfix(_ change: (inout JavaPostfixConfiguration) -> Void) {
        var configuration = preferences.javaPostfix
        change(&configuration)
        preferences.javaPostfix = configuration
    }
}

private struct IDEJavaReformatSection: View {
    @Bindable var preferences: IDEPreferences

    var body: some View {
        IDESettingsSection(
            "Reformat",
            footer: "Reformat Code and Reformat on Save always use the project's EditorConfig indentation. Wrapping only breaks lines longer than " +
                "the right margin: the EditorConfig max_line_length, else the page guide column (Settings ▸ Editor). It breaks before a chained " +
                "call, an operator, ? and :, extends, implements and throws, and between arguments or parameters, and never inside a string or a " +
                "comment."
        ) {
            IDESettingsToggle(
                "Wrap Long Lines",
                isOn: $preferences.javaWrapLongLines,
                detail: "Off keeps every line break as you wrote it."
            )
            IDESettingsToggle(
                "Chop Down Arguments and Parameters",
                isOn: $preferences.javaChopDownLists,
                detail: "One to a line, instead of filling each line."
            )
            .disabled(!preferences.javaWrapLongLines)
            IDESettingsToggle(
                "Optimize Imports",
                isOn: $preferences.javaReformatOptimizesImports,
                detail: "Reformat Code also removes unused imports and sorts the rest."
            )
        }
    }
}

private struct IDEJavaImportsSection: View {
    @Bindable var preferences: IDEPreferences
    @Environment(IDEWorkspace.self) private var workspace

    var body: some View {
        IDESettingsSection(
            "Imports",
            footer: "An unresolved type is imported after a pause when only one class matches. Several matches stay for Show Context Actions. A " +
                "package becomes a star import at the class count, and one class's static imports at the names count. 999 never collapses. Excluded " +
                "classes and packages are never imported or offered."
        ) {
            IDESettingsToggle(
                "Add Unambiguous Imports on the Fly",
                isOn: $preferences.javaAddUnambiguousImports
            )
            .onChange(of: preferences.javaAddUnambiguousImports) {
                workspace.applyCodeInsightPreferences()
            }

            IDESettingsToggle(
                "Insert Imports on Paste",
                isOn: $preferences.javaInsertImportsOnPaste,
                detail: "Adds imports for unresolved types in pasted code."
            )
            .onChange(of: preferences.javaInsertImportsOnPaste) {
                workspace.applyCodeInsightPreferences()
            }

            IDESettingsToggle(
                "Use Single Class Imports",
                isOn: $preferences.javaUseSingleClassImports,
                detail: "Off writes import pkg.* once a second class from that package is imported."
            )
            .onChange(of: preferences.javaUseSingleClassImports) {
                workspace.applyCodeInsightPreferences()
            }

            IDEPreferencesStepper(
                title: "Class Count to Use '*'",
                value: $preferences.javaClassCountToUseStarImport,
                range: 1...999,
                valueWidth: 36
            )
            .onChange(of: preferences.javaClassCountToUseStarImport) {
                workspace.applyCodeInsightPreferences()
            }

            IDEPreferencesStepper(
                title: "Names Count to Use Static '*'",
                value: $preferences.javaStaticCountToUseStarImport,
                range: 1...999,
                valueWidth: 36
            )
            .onChange(of: preferences.javaStaticCountToUseStarImport) {
                workspace.applyCodeInsightPreferences()
            }

            VStack(alignment: .leading, spacing: IDEAppearance.Spacing.xs) {
                Text("Exclude Classes and Packages")
                IDETextField(
                    text: $preferences.javaImportExclusions,
                    placeholder: "java.awt.List, java.awt",
                    font: IDEAppearance.Typography.monoSmall
                )
                Text("A package name excludes classes in that package, not in a subpackage.")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
            }
            .onChange(of: preferences.javaImportExclusions) {
                workspace.applyCodeInsightPreferences()
            }

            VStack(alignment: .leading, spacing: IDEAppearance.Spacing.xs) {
                Text("Classes to Import Static Members From")
                IDETextField(text: $preferences.javaStaticMemberClasses, placeholder: "java.util.Objects", font: IDEAppearance.Typography.monoSmall)
                Text("Completion can insert import static for their public members. A leading minus drops one member, such as " +
                    "-java.util.Objects.requireNonNull.")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
            }
            .onChange(of: preferences.javaStaticMemberClasses) {
                workspace.applyCodeInsightPreferences()
            }
        }
    }
}

private struct IDEJavaGutterIconsSection: View {
    @Bindable var preferences: IDEPreferences
    @Environment(IDEWorkspace.self) private var workspace

    /// The order never changes; sorting per body evaluation wasted a pass on every keystroke.
    private static let sortedKinds = JavaLineMarkerKind.allCases.sorted { $0.preferenceTitle < $1.preferenceTitle }
    /// One vector image per kind, shared by every evaluation. The glyphs resolve their colours
    /// at draw time, so a cached image stays correct in light and dark mode.
    private static let glyphImages: [JavaLineMarkerKind: NSImage] = Dictionary(
        uniqueKeysWithValues: sortedKinds.map { ($0, GutterLineMarkerGlyphs.image(for: $0.gutterIcon, pointSize: 14)) }
    )

    var body: some View {
        IDESettingsSection(
            "Gutter Icons",
            footer: "Icons beside the line numbers for methods that implement or override another, types and methods that project subclasses " +
                "implement or override, and recursive calls. Click an arrow to jump to the related declarations."
        ) {
            ForEach(Self.sortedKinds, id: \.self) { kind in
                Toggle(isOn: gutterIconBinding(kind)) {
                    Label {
                        Text(kind.preferenceTitle)
                            .foregroundStyle(IDEAppearance.ColorToken.foreground)
                    } icon: {
                        if let image = Self.glyphImages[kind] {
                            Image(nsImage: image)
                        }
                    }
                }
                .toggleStyle(.checkbox)
            }
        }
    }

    private func gutterIconBinding(_ kind: JavaLineMarkerKind) -> Binding<Bool> {
        Binding {
            !preferences.javaDisabledGutterIcons.contains(kind)
        } set: { isOn in
            if isOn {
                preferences.javaDisabledGutterIcons.remove(kind)
            } else {
                preferences.javaDisabledGutterIcons.insert(kind)
            }
            workspace.javaGutterIconsPreferenceChanged()
        }
    }
}

/// The gutter markers that language and framework layers declare (Spring beans, injection points…), grouped by layer. Each has its own
/// toggle, stored by descriptor id so a marker kind keeps its setting across releases.
private struct IDEFrameworkGutterIconsSection: View {
    @Bindable var preferences: IDEPreferences
    @Environment(IDEWorkspace.self) private var workspace

    var body: some View {
        let descriptors = workspace.languages.lineMarkerDescriptors
        if !descriptors.isEmpty {
            let groups = Dictionary(grouping: descriptors, by: \.group)
            ForEach(groups.keys.sorted(), id: \.self) { group in
                IDESettingsSection(
                    "\(group) Gutter Icons",
                    footer: "Markers beside the line numbers. When several markers share a line the most specific one is drawn with a count, and " +
                        "clicking it lists all of them."
                ) {
                    ForEach(groups[group] ?? []) { descriptor in
                        Toggle(isOn: binding(descriptor)) {
                            Label {
                                Text(descriptor.title).foregroundStyle(IDEAppearance.ColorToken.foreground)
                            } icon: {
                                Image(systemName: descriptor.symbolName)
                            }
                        }
                        .toggleStyle(.checkbox)
                        .accessibilityLabel(descriptor.accessibilityLabel)
                    }
                }
            }
        }
    }

    private func binding(_ descriptor: LineMarkerDescriptor) -> Binding<Bool> {
        Binding {
            !preferences.disabledMarkerDescriptors.contains(descriptor.id.rawValue)
        } set: { isOn in
            if isOn {
                preferences.disabledMarkerDescriptors.remove(descriptor.id.rawValue)
            } else {
                preferences.disabledMarkerDescriptors.insert(descriptor.id.rawValue)
            }
            workspace.javaGutterIconsPreferenceChanged()
        }
    }
}
