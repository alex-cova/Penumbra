import JavaIntelligence
import Observation
import SwiftUI

/// One class of the Test Results tree, with its test cases.
struct IDETestResultGroup: Identifiable {
    let className: String
    let cases: [IDETestCaseResult]

    var id: String { className }

    /// Failed if any case failed, else skipped if all were, else passed.
    var status: IDETestCaseResult.Status {
        if cases.contains(where: { $0.status == .failed || $0.status == .aborted }) { return .failed }
        if !cases.isEmpty, cases.allSatisfy({ $0.status == .skipped }) { return .skipped }
        return .passed
    }

    var duration: TimeInterval { cases.reduce(0) { $0 + $1.duration } }
}

/// What the Test Results tab shows after a Gradle test run, and what is needed to run it again.
@MainActor
@Observable
final class IDETestResultsStore {
    enum Sort: String, CaseIterable {
        case name = "Name"
        case duration = "Duration"
    }

    let gradle = IDEGradleTestPresentation()
    private(set) var cases: [IDETestCaseResult] = []
    private(set) var passedCount = 0
    private(set) var failedCount = 0
    private(set) var skippedCount = 0
    private(set) var duration: TimeInterval = 0
    private(set) var isRunning = false
    private(set) var hasContent = false
    private(set) var summaryMessage: String?
    /// What ran last, for Rerun; and whether it ran under the debugger.
    private(set) var lastScope: JavaTestRunScope?
    private(set) var lastRunWasDebug = false
    /// Whether the last Gradle run measured coverage or recorded a profile, so Rerun repeats it.
    private(set) var lastInstrumentation: JavaRunInstrumentation = .none
    /// How a run that is not a Gradle one (SwiftPM) is repeated: `failedOnly` asks for just the
    /// cases that failed. Set by whoever began the run; a Gradle run replaces it with a scope.
    private(set) var rerunHandler: (@MainActor (_ failedOnly: Bool) -> Void)?
    var selectedID: String?
    var showsPassed = true
    var showsSkipped = true
    var sort: Sort = .name
    var collapsedClasses: Set<String> = []

    func beginRun(
        label: String,
        scope: JavaTestRunScope? = nil,
        debug: Bool = false,
        instrumentation: JavaRunInstrumentation = .none,
        rerunHandler: (@MainActor (_ failedOnly: Bool) -> Void)? = nil
    ) {
        isRunning = true
        hasContent = true
        summaryMessage = label
        if let scope {
            lastScope = scope
            lastRunWasDebug = debug
            lastInstrumentation = debug ? .none : instrumentation
            self.rerunHandler = nil
        } else if let rerunHandler {
            // The newest run owns Rerun, whichever build system it came from.
            lastScope = nil
            lastRunWasDebug = false
            self.rerunHandler = rerunHandler
        }
        // The last results stay readable until the new ones arrive.
    }

    /// Gradle never started (the project is busy, untrusted, or not Gradle). The tab keeps the reason.
    func stopRun(message: String) {
        isRunning = false
        hasContent = true
        summaryMessage = message
    }

    /// One case that has already finished, while the run is still going. The final report replaces these.
    func noteRunningCase(_ result: JavaTestCaseResult) {
        let item = IDETestCaseResult(result)
        guard isRunning, !cases.contains(where: { $0.id == item.id }) else { return }
        cases.append(item)
        switch item.status {
        case .passed: passedCount += 1
        case .failed, .aborted: failedCount += 1
        case .skipped: skippedCount += 1
        }
        duration += item.duration
        hasContent = true
    }

    func finishRun(_ result: JavaTestRunResult) {
        isRunning = false
        cases = result.cases.map(IDETestCaseResult.init)
        passedCount = result.passedCount
        failedCount = result.failedCount
        skippedCount = result.skippedCount
        duration = result.duration
        summaryMessage = "\(passedCount) passed, \(failedCount) failed, \(skippedCount) skipped"
            + (duration > 0 ? String(format: " · %.2f s", duration) : "")
        hasContent = true
        if let selectedID, !cases.contains(where: { $0.id == selectedID }) { self.selectedID = nil }
        if selectedID == nil { selectedID = cases.first { $0.status == .failed || $0.status == .aborted }?.id }
    }

    func clear() {
        gradle.clear()
        cases = []
        passedCount = 0
        failedCount = 0
        skippedCount = 0
        duration = 0
        isRunning = false
        hasContent = false
        summaryMessage = nil
        selectedID = nil
    }

    /// The classes and cases the filters let through, sorted.
    var groups: [IDETestResultGroup] {
        var grouped: [String: [IDETestCaseResult]] = [:]
        var order: [String] = []
        for testCase in cases where isShown(testCase) {
            if grouped[testCase.className] == nil { order.append(testCase.className) }
            grouped[testCase.className, default: []].append(testCase)
        }
        let groups = order.map { IDETestResultGroup(className: $0, cases: sorted(grouped[$0] ?? [])) }
        switch sort {
        case .name: return groups.sorted { $0.className < $1.className }
        case .duration: return groups.sorted { $0.duration > $1.duration }
        }
    }

    private func isShown(_ testCase: IDETestCaseResult) -> Bool {
        switch testCase.status {
        case .passed: return showsPassed
        case .skipped: return showsSkipped
        case .failed, .aborted: return true
        }
    }

    private func sorted(_ cases: [IDETestCaseResult]) -> [IDETestCaseResult] {
        switch sort {
        case .name: return cases.sorted { $0.name < $1.name }
        case .duration: return cases.sorted { $0.duration > $1.duration }
        }
    }

    /// Rerun is available for a Gradle scope or a handler the run left.
    var canRerun: Bool { lastScope != nil || rerunHandler != nil }

    /// Rerun Failed needs a Gradle scope for the failures, or a handler and at least one failure.
    var canRerunFailed: Bool {
        failedScope != nil || (rerunHandler != nil && cases.contains { $0.status == .failed || $0.status == .aborted })
    }

    var selectedCase: IDETestCaseResult? {
        cases.first { $0.id == selectedID }
    }

    /// The failed tests of the last run as one scope (`--tests Class.method` each).
    var failedScope: JavaTestRunScope? {
        guard let taskPath = lastTaskPath else { return nil }
        let filters = cases.filter { $0.status == .failed || $0.status == .aborted }.map { testCase -> String in
            // `add(int)[1]` → `add`: Gradle filters by method name.
            let method = testCase.name.prefix { $0 != "(" && $0 != "[" && $0 != " " }
            return method.isEmpty ? testCase.className : "\(testCase.className).\(method)"
        }
        let unique = Array(NSOrderedSet(array: filters)) as? [String] ?? filters
        return unique.isEmpty ? nil : .tests(taskPath: taskPath, filters: unique)
    }

    private var lastTaskPath: String? {
        switch lastScope {
        case .allInModule(let taskPath)?: return taskPath
        case .testClass(let testClass)?: return testClass.gradleTaskPath
        case .testMethod(_, let taskPath)?: return taskPath
        case .tests(let taskPath, _)?: return taskPath
        case nil: return nil
        }
    }

    func title(for scope: JavaTestRunScope) -> String {
        switch scope {
        case .allInModule(let taskPath): return taskPath
        case .testClass(let testClass): return String(testClass.qualifiedName.split(separator: ".").last ?? "")
        case .testMethod(let method, _): return "\(method.methodName)()"
        case .tests(_, let filters): return filters.count == 1 ? filters[0] : "\(filters.count) failed tests"
        }
    }
}

/// Classes and cases as a flat list so arrow keys can walk Test Results like Gradle.
enum IDETestResultsTree {
    enum Kind: Equatable {
        case group(String)
        case test(String)
    }

    struct Row: Identifiable, Equatable {
        var id: String
        var title: String
        var depth: Int
        var canDisclose: Bool
        var isExpanded: Bool
        var kind: Kind
        var status: IDETestCaseResult.Status
        var duration: TimeInterval
        var className: String
        var testName: String?
    }

    static func groupKey(_ className: String) -> String { "group:\(className)" }

    static func flatten(groups: [IDETestResultGroup], collapsed: Set<String>) -> [Row] {
        var rows: [Row] = []
        for group in groups {
            let expanded = !collapsed.contains(group.className)
            let short = group.className.split(separator: ".").last.map(String.init) ?? group.className
            rows.append(Row(
                id: groupKey(group.className),
                title: short,
                depth: 0,
                canDisclose: true,
                isExpanded: expanded,
                kind: .group(group.className),
                status: group.status,
                duration: group.duration,
                className: group.className,
                testName: nil
            ))
            guard expanded else { continue }
            for testCase in group.cases {
                rows.append(Row(
                    id: testCase.id,
                    title: testCase.name,
                    depth: 1,
                    canDisclose: false,
                    isExpanded: false,
                    kind: .test(testCase.id),
                    status: testCase.status,
                    duration: testCase.duration,
                    className: testCase.className,
                    testName: testCase.name
                ))
            }
        }
        return rows
    }
}

/// The bottom panel's Test Results tab: a toolbar (Rerun, Rerun Failed, Debug Failed, filters,
/// sort), the tests by class, and the selected test's message, stack trace and output.
struct IDETestResultsPanel: View {
    @Environment(IDEWorkspace.self) private var workspace
    @State private var selectedRowID: String?
    @State private var typeahead = IDETypeaheadBuffer()
    @FocusState private var isListFocused: Bool

    var body: some View {
        let store = workspace.testResults
        if workspace.gradle.isActive {
            IDEGradleTestResultsPanel(store: store.gradle)
        } else {
            legacyPanel(store)
        }
    }

    private func legacyPanel(_ store: IDETestResultsStore) -> some View {
        VStack(spacing: 0) {
            toolbar(store)
            Divider()
            if store.cases.isEmpty {
                VStack(spacing: IDEAppearance.Spacing.xs) {
                    if store.isRunning {
                        ProgressView().controlSize(.small)
                    }
                    Text(store.summaryMessage ?? (store.isRunning ? "Running tests…" : """
                        No tests have run yet. Use the run button beside a test, or Run ▸ Run in Context.
                        """))
                        .multilineTextAlignment(.center)
                        .font(IDEAppearance.Typography.body)
                        .foregroundStyle(IDEAppearance.ColorToken.muted)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .focusable()
                .focused($isListFocused)
                .focusEffectDisabled()
                .onKeyPress(.escape) {
                    workspace.focusActiveEditor()
                    return .handled
                }
            } else {
                SplitPanes(minPrimary: 220, minSecondary: 220, storageKey: "umbra.testResults.split") {
                    tree(store)
                } secondary: {
                    detail(store)
                } divider: {
                    Splitter.rule()
                }
            }
        }
        .ideBottomTabFocus(on: $isListFocused)
    }

    private func toolbar(_ store: IDETestResultsStore) -> some View {
        HStack(spacing: IDEAppearance.Spacing.xs) {
            IDEIconButton(systemImage: "arrow.clockwise", help: "Rerun") {
                workspace.rerunTests(failedOnly: false)
            }
            .disabled(!store.canRerun || store.isRunning)
            IDEIconButton(systemImage: "arrow.clockwise.circle", help: "Rerun Failed Tests") {
                workspace.rerunTests(failedOnly: true, debug: false)
            }
            .disabled(!store.canRerunFailed || store.isRunning)
            IDEIconButton(systemImage: "ladybug", help: "Debug Failed Tests") {
                workspace.rerunTests(failedOnly: true, debug: true)
            }
            .disabled(store.failedScope == nil || store.isRunning)
            Divider().frame(height: 14)
            IDEIconButton(systemImage: store.showsPassed ? "checkmark.circle.fill" : "checkmark.circle",
                                     help: store.showsPassed ? "Hide Passed" : "Show Passed") {
                store.showsPassed.toggle()
            }
            IDEIconButton(systemImage: store.showsSkipped ? "minus.circle.fill" : "minus.circle",
                                     help: store.showsSkipped ? "Hide Ignored" : "Show Ignored") {
                store.showsSkipped.toggle()
            }
            IDEIconMenu(systemImage: "arrow.up.arrow.down", help: "Sort and Expand") {
                Picker("Sort", selection: Bindable(store).sort) {
                    ForEach(IDETestResultsStore.Sort.allCases, id: \.self) { Text("By \($0.rawValue)").tag($0) }
                }
                .pickerStyle(.inline)
                Divider()
                Button("Expand All") { store.collapsedClasses = [] }
                Button("Collapse All") { store.collapsedClasses = Set(store.groups.map(\.className)) }
            }
            if store.isRunning {
                ProgressView().controlSize(.mini)
            }
            if let summary = store.summaryMessage {
                Text(summary)
                    .font(IDEAppearance.Typography.monoSmall)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .ideIconButtonSize(.compact)
        .padding(.horizontal, IDEAppearance.Spacing.sm)
        .frame(height: IDEAppearance.Spacing.iconButton + 4)
    }

    private func tree(_ store: IDETestResultsStore) -> some View {
        let rows = IDETestResultsTree.flatten(groups: store.groups, collapsed: store.collapsedClasses)
        let highlight = selectedRowID ?? store.selectedID
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(rows) { row in
                        IDETestResultsTreeRow(
                            row: row,
                            isSelected: highlight == row.id,
                            statusIcon: { statusIcon(row.status) },
                            duration: { durationText(row.duration) },
                            onSelect: { select(row, in: store, toggling: row.canDisclose) },
                            onActivate: { activate(row, in: store) },
                            menu: { testMenu(row, store: store) }
                        )
                        .id(row.id)
                    }
                }
                .padding(.vertical, IDEAppearance.Spacing.xs)
            }
            .focusable()
            .focused($isListFocused)
            .focusEffectDisabled()
            .onKeyPress(phases: [.down, .repeat]) { press in
                handleKey(press, rows: rows, store: store)
            }
            .ideSpeaksSelection(highlight, isListFocused: isListFocused) { id in
                rows.first { $0.id == id }.map { "\($0.title), \($0.status.spokenName)" }
            }
            .onChange(of: highlight) { _, id in
                if let id { proxy.scrollTo(id) }
            }
            .onChange(of: store.selectedID) { _, id in
                if let id, rows.contains(where: { $0.id == id }) { selectedRowID = id }
            }
        }
    }

    @ViewBuilder
    private func testMenu(_ row: IDETestResultsTree.Row, store: IDETestResultsStore) -> some View {
        if case .test(let id) = row.kind, let testCase = store.cases.first(where: { $0.id == id }) {
            Button("Jump to Source") { workspace.openTestSource(testCase) }
            Button("Run ‘\(testCase.name)’") { workspace.runTestCase(testCase, debug: false) }
            Button("Debug ‘\(testCase.name)’") { workspace.runTestCase(testCase, debug: true) }
        }
    }

    private func handleKey(
        _ press: KeyPress, rows: [IDETestResultsTree.Row], store: IDETestResultsStore
    ) -> KeyPress.Result {
        let currentID = selectedRowID ?? store.selectedID
        let current = rows.first { $0.id == currentID }
        switch press.key {
        case .upArrow, .downArrow:
            typeahead.reset()
            let delta = press.key == .downArrow ? 1 : -1
            if let id = IDEListNeighbor.move(currentID, in: rows.map(\.id), by: delta),
               let row = rows.first(where: { $0.id == id }) {
                select(row, in: store, toggling: false)
            }
            return .handled
        case .rightArrow:
            typeahead.reset()
            guard let current, current.canDisclose, !current.isExpanded else { return .ignored }
            toggle(current, in: store)
            return .handled
        case .leftArrow:
            typeahead.reset()
            guard let current else { return .ignored }
            if current.canDisclose, current.isExpanded {
                toggle(current, in: store)
            } else if let index = rows.firstIndex(where: { $0.id == current.id }),
                      let parent = rows[..<index].last(where: { $0.depth < current.depth }) {
                select(parent, in: store, toggling: false)
            }
            return .handled
        case .return:
            typeahead.reset()
            guard let current else { return .ignored }
            activate(current, in: store)
            return .handled
        case .escape:
            typeahead.reset()
            workspace.focusActiveEditor()
            return .handled
        default:
            guard let character = IDEListTypeahead.character(from: press) else { return .ignored }
            if let row = IDEListTypeahead.match(
                query: typeahead.typed(character), in: rows, selected: current, title: \.title
            ) {
                select(row, in: store, toggling: false)
            }
            return .handled
        }
    }

    private func select(_ row: IDETestResultsTree.Row, in store: IDETestResultsStore, toggling: Bool) {
        selectedRowID = row.id
        isListFocused = true
        if case .test(let id) = row.kind { store.selectedID = id }
        if toggling { toggle(row, in: store) }
    }

    private func toggle(_ row: IDETestResultsTree.Row, in store: IDETestResultsStore) {
        guard case .group(let className) = row.kind else { return }
        if store.collapsedClasses.contains(className) {
            store.collapsedClasses.remove(className)
        } else {
            store.collapsedClasses.insert(className)
        }
    }

    private func activate(_ row: IDETestResultsTree.Row, in store: IDETestResultsStore) {
        select(row, in: store, toggling: false)
        switch row.kind {
        case .group:
            toggle(row, in: store)
        case .test(let id):
            if let testCase = store.cases.first(where: { $0.id == id }) {
                workspace.openTestSource(testCase)
            }
        }
    }

    @ViewBuilder
    private func detail(_ store: IDETestResultsStore) -> some View {
        if let testCase = store.selectedCase {
            ScrollView {
                VStack(alignment: .leading, spacing: IDEAppearance.Spacing.sm) {
                    HStack(spacing: IDEAppearance.Spacing.xs) {
                        statusIcon(testCase.status)
                        Text("\(testCase.className).\(testCase.name)")
                            .font(IDEAppearance.Typography.body.weight(.medium))
                            .textSelection(.enabled)
                        Spacer(minLength: 0)
                        durationText(testCase.duration)
                    }
                    if let message = testCase.message, !message.isEmpty {
                        Text(message)
                            .font(IDEAppearance.Typography.monoSmall)
                            .foregroundStyle(IDEAppearance.ColorToken.error)
                            .textSelection(.enabled)
                    }
                    if let stack = testCase.stackTrace, !stack.isEmpty {
                        IDEStackTraceText(text: stack) { frame in workspace.openStackFrame(frame) }
                    }
                    if let output = testCase.output, !output.isEmpty {
                        Text("Output")
                            .font(IDEAppearance.Typography.caption.weight(.semibold))
                            .foregroundStyle(IDEAppearance.ColorToken.muted)
                        Text(output)
                            .font(IDEAppearance.Typography.monoSmall)
                            .textSelection(.enabled)
                    }
                    if testCase.status == .passed && (testCase.output ?? "").isEmpty {
                        Text("Passed with no output.")
                            .font(IDEAppearance.Typography.caption)
                            .foregroundStyle(IDEAppearance.ColorToken.muted)
                    }
                }
                .padding(IDEAppearance.Spacing.sm)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            Text("Select a test to see its output.")
                .font(IDEAppearance.Typography.body)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func statusIcon(_ status: IDETestCaseResult.Status) -> some View {
        Image(systemName: icon(for: status))
            .font(.system(size: IDEAppearance.IconSize.rowGlyph))
            .foregroundStyle(color(for: status))
    }

    @ViewBuilder
    private func durationText(_ duration: TimeInterval) -> some View {
        if duration > 0 {
            Text(duration >= 1 ? String(format: "%.2f s", duration) : "\(Int((duration * 1000).rounded())) ms")
                .font(IDEAppearance.Typography.monoSmall)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
        }
    }

    private func icon(for status: IDETestCaseResult.Status) -> String {
        switch status {
        case .passed: return "checkmark.circle.fill"
        case .failed, .aborted: return "xmark.circle.fill"
        case .skipped: return "minus.circle"
        }
    }

    private func color(for status: IDETestCaseResult.Status) -> Color {
        switch status {
        case .passed:
            return IDEAppearance.ColorToken.success
        case .failed, .aborted:
            return IDEAppearance.ColorToken.error
        case .skipped: return IDEAppearance.ColorToken.muted
        }
    }
}

private extension IDETestCaseResult.Status {
    /// The result in words: the views show it only as a colored icon.
    var spokenName: String {
        switch self {
        case .passed:
            "Passed"
        case .failed:
            "Failed"
        case .aborted:
            "Aborted"
        case .skipped:
            "Ignored"
        }
    }
}

private struct IDETestResultsTreeRow<StatusIcon: View, Duration: View, Menu: View>: View {
    let row: IDETestResultsTree.Row
    let isSelected: Bool
    @ViewBuilder let statusIcon: () -> StatusIcon
    @ViewBuilder let duration: () -> Duration
    let onSelect: () -> Void
    let onActivate: () -> Void
    @ViewBuilder let menu: () -> Menu

    @State private var isHovering = false

    var body: some View {
        HStack(spacing: IDEAppearance.Spacing.xs) {
            if row.canDisclose {
                IDEDisclosureChevron(isExpanded: row.isExpanded)
                    .foregroundStyle(IDEAppearance.ColorToken.row(\.muted, isSelected: isSelected))
            } else {
                Spacer().frame(width: 12)
            }
            statusIcon()
            Text(row.title)
                .font(row.depth == 0 ? IDEAppearance.Typography.body.weight(.medium) : IDEAppearance.Typography.body)
                .lineLimit(1)
                .help(row.depth == 0 ? row.className : row.title)
            Spacer(minLength: 0)
            duration()
        }
        .padding(.leading, CGFloat(row.depth) * 14 + CGFloat(IDEAppearance.Spacing.sm))
        .padding(.trailing, IDEAppearance.Spacing.sm)
        .padding(.vertical, IDEAppearance.Spacing.tight)
        .background(IDERowFill(isSelected: isSelected, isHovering: isHovering))
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .onTapGesture(count: 2, perform: onActivate)
        .simultaneousGesture(TapGesture().onEnded(onSelect))
        .contextMenu { menu() }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(row.depth == 0 ? row.className : "\(row.className).\(row.title)")
        .accessibilityValue(
            [row.status.spokenName, row.canDisclose ? (row.isExpanded ? "Expanded" : "Collapsed") : nil]
                .compactMap { $0 }.joined(separator: ", ")
        )
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .ideRowActions(openName: row.canDisclose ? "Expand or Collapse" : "Jump to Source", select: onSelect, open: onActivate)
    }
}

/// A frame of a Java stack trace: `at pkg.Cls.method(File.java:12)`.
struct IDEStackFrameReference: Equatable {
    let className: String
    let fileName: String
    let line: Int

    /// The frame on one line of a trace, if it is one with a file and line.
    static func parse(_ line: String) -> IDEStackFrameReference? {
        guard let match = line.firstMatch(of: /at\s+(?:[\w.$\/@]+\/)?([\w.$]+)\.[\w$<>]+\(([\w$]+\.(?:java|kt|groovy)):(\d+)\)/),
              let number = Int(match.3) else { return nil }
        return IDEStackFrameReference(className: String(match.1), fileName: String(match.2), line: number)
    }
}

/// A stack trace whose `at …(File.java:N)` lines open their source when clicked.
struct IDEStackTraceText: View {
    let text: String
    let onOpen: (IDEStackFrameReference) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: IDEAppearance.Spacing.hairline) {
            ForEach(Array(text.split(separator: "\n", omittingEmptySubsequences: false).prefix(200).enumerated()), id: \.offset) { _, line in
                let string = String(line)
                if let frame = IDEStackFrameReference.parse(string) {
                    Button { onOpen(frame) } label: {
                        Text(string)
                            .font(IDEAppearance.Typography.monoSmall)
                            .foregroundStyle(IDEAppearance.ColorToken.accent)
                            .underline()
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                    .help("Open \(frame.fileName):\(frame.line)")
                } else {
                    Text(string)
                        .font(IDEAppearance.Typography.monoSmall)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }
}

/// Tab-strip item for the Test Results tab.
struct IDETestResultsTabItem: View {
    let title: String
    let isSelected: Bool
    let onSelect: () -> Void

    var body: some View {
        IDEChromeTabItem(title: title, isSelected: isSelected, onSelect: onSelect) {
            Image(systemName: "flask")
                .font(.system(size: IDEAppearance.IconSize.smallGlyph))
                .foregroundStyle(IDEAppearance.ColorToken.muted)
        } trailing: {
            EmptyView()
        }
    }
}
