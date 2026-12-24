import AppKit
import SwiftUI

// MARK: - Shell helpers

/// The account's shell, for a terminal whose Settings ▸ Terminal ▸ Shell leaves the command empty.
enum IDETerminalShell {
    static func resolvedShell() -> String {
        let bufsize = sysconf(_SC_GETPW_R_SIZE_MAX)
        guard bufsize > 0 else {
            return fallbackShell()
        }
        let buffer = UnsafeMutablePointer<Int8>.allocate(capacity: bufsize)
        defer { buffer.deallocate() }
        var pwd = passwd()
        var result: UnsafeMutablePointer<passwd>?
        if getpwuid_r(getuid(), &pwd, buffer, bufsize, &result) == 0,
           let shell = result?.pointee.pw_shell {
            return String(cString: shell)
        }
        return fallbackShell()
    }

    /// Login-shell argv[0] (`-zsh`) so profile/rc files load like Terminal.app.
    static func loginExecName(for shell: String) -> String {
        "-" + (shell as NSString).lastPathComponent
    }

    private static func fallbackShell() -> String {
        if let shell = ProcessInfo.processInfo.environment["SHELL"], !shell.isEmpty {
            return shell
        }
        return "/bin/zsh"
    }
}

// MARK: - Host view

@MainActor
final class IDETerminalHostView: NSView {
    /// The child view that owns the shell and the keyboard.
    private let ghosttyView = GhosttyTerminalView(frame: .zero)
    /// The terminal got the keyboard: IntelliJ saves files "when switching to … a built-in terminal".
    /// The view's `becomeFirstResponder` is not open to override, so the window's first responder
    /// is watched instead.
    var onFocus: (() -> Void)?
    private var firstResponderObservation: NSKeyValueObservation?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        firstResponderObservation = window?.observe(\.firstResponder, options: [.new]) { [weak self] _, change in
            guard let self, let responder = change.newValue ?? nil else { return }
            MainActor.assumeIsolated {
                if responder === self.ghosttyView || self.findBarOwns(responder) { self.onFocus?() }
            }
        }
    }
    private var isActive = false
    /// Set once `terminateProcess()` ran. The window is closing, but SwiftUI can still update this view
    /// (tearing down changes the state it reads) and ask it to become active again, which would start a
    /// new shell in a window that is going away.
    private var isShutDown = false
    private var pendingFocus = false

    /// Whether this is the terminal tab the user is looking at.
    var isShownActive: Bool { isActive && !isShutDown }
    /// Shown in a column next to the selected tab: its shell runs, but it does not take the keyboard.
    private var isColumnVisible = false
    private var runsShell: Bool { isActive || isColumnVisible }
    /// An agent command tab displays text and never starts a shell.
    private var mirrorsOutput = false
    private var pendingMirror = ""

    /// The last `lines` non-empty lines of the screen and scrollback, as text.
    func recentText(lines: Int) -> String? {
        ghosttyView.recentText(lines: lines)
    }

    /// Whether the shell process is running.
    var isShellRunning: Bool { ghosttyView.isProcessRunning }

    /// The shell's process id, or 0 when none has been started.
    var shellPid: pid_t { ghosttyView.shellPid }

    /// Writes bytes to the shell, the same write a decoded keystroke uses.
    func sendToShell(_ text: String) {
        ghosttyView.send(Data(text.utf8))
    }

    /// Colored cells from the snapshot the terminal paints, as `text:r,g,b`.
    func renderedColoredCells() -> [String] {
        ghosttyView.renderedColoredCells()
    }

    /// Every viewport cell as `text/width`.
    func renderedGrid() -> [[String]] {
        ghosttyView.renderedGrid()
    }

    /// Selects columns on one viewport row, copies them, and returns the copied string.
    func copyCells(row: Int, fromCol: Int, toCol: Int) -> String? {
        ghosttyView.selectCells(row: row, fromCol: fromCol, toCol: toCol)
        ghosttyView.copySelectionToPasteboard()
        return ghosttyView.selectedText()
    }

    /// Pastes the general pasteboard into the shell, the same path as Paste.
    func pasteIntoShell() {
        ghosttyView.pasteFromPasteboard()
    }

    /// The rows that fit inside the terminal view, as text (tests: what the user sees).
    func visibleText() -> String? {
        ghosttyView.visibleText()
    }

    /// The grid the terminal, and the PTY, are sized to.
    var terminalGrid: GhosttyGridLayout { ghosttyView.gridLayout }

    /// The terminal view itself (tests: first-responder checks).
    var terminalView: NSView { ghosttyView }

    var workingDirectory: URL?
    var commandLaunch: IDETerminalCommand?
    var onTitleUpdate: ((String) -> Void)?
    var onDirectoryUpdate: ((URL) -> Void)?
    /// OSC 9 / OSC 777 from a program in this terminal: title (may be empty) and body.
    var onDesktopNotification: ((String, String) -> Void)? {
        get { ghosttyView.onDesktopNotification }
        set { ghosttyView.onDesktopNotification = newValue }
    }

    /// Settings ▸ Terminal as last applied; the colours are resolved against the UI scheme every time.
    private var terminalSettings = IDETerminalSettings()
    private var leadingInset: NSLayoutConstraint?
    private var topInset: NSLayoutConstraint?
    private var bottomInset: NSLayoutConstraint?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        let child: NSView = ghosttyView
        ghosttyView.onTitleUpdate = { [weak self] in self?.onTitleUpdate?($0) }
        ghosttyView.onDirectoryUpdate = { [weak self] in self?.onDirectoryUpdate?($0) }
        ghosttyView.onProcessTerminated = { [weak self] in self?.handleProcessTerminated() }
        ghosttyView.onSearchStateChange = { [weak self] in self?.findBar?.show($0) }
        ghosttyView.translatesAutoresizingMaskIntoConstraints = false
        // Inset so the prompt doesn't touch the bottom panel card's rounded edge; the host paints
        // the terminal's background so the inset reads as part of the terminal.
        wantsLayer = true
        addSubview(child)
        let leading = child.leadingAnchor.constraint(equalTo: leadingAnchor)
        let top = child.topAnchor.constraint(equalTo: topAnchor)
        let bottom = child.bottomAnchor.constraint(equalTo: bottomAnchor)
        leadingInset = leading
        topInset = top
        bottomInset = bottom
        NSLayoutConstraint.activate([top, leading, child.trailingAnchor.constraint(equalTo: trailingAnchor), bottom])
        applyTerminalAppearance(
            IDEPreferences.shared.terminal,
            editorFontName: IDEPreferences.shared.fontName,
            editorFontSize: IDEPreferences.shared.fontSize)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { false }

    override func layout() {
        super.layout()
        if mirrorsOutput {
            flushMirror()
            return
        }
        if runsShell {
            startProcessIfNeeded()
        }
        if isActive {
            if pendingFocus {
                pendingFocus = false
                requestFocus()
            }
        }
    }

    /// The UI colour scheme changed: the terminal follows it unless Settings ▸ Terminal has its own colours.
    func applyUIColorScheme() {
        refreshAppearance(editorFontName: lastEditorFont.name, editorFontSize: lastEditorFont.size)
        findBar?.applyColors()
        ghosttyView.setNeedsDisplay(ghosttyView.bounds)
    }

    func setMirrorsOutput(_ mirror: Bool) {
        mirrorsOutput = mirror
        ghosttyView.setMirrorsOutput(mirror)
    }

    func setColumnVisible(_ visible: Bool) {
        guard isColumnVisible != visible else { return }
        isColumnVisible = visible
        if visible, !mirrorsOutput {
            startProcessIfNeeded()
        }
    }

    func setActive(_ active: Bool) {
        guard isActive != active else { return }
        isActive = active
        if !active { pendingFocus = false }
        if active, !mirrorsOutput {
            startProcessIfNeeded()
        }
    }

    private var lastEditorFont: (name: String, size: Double) = (IDEEditorFonts.defaultFamilyName, 13)

    /// Applies Settings ▸ Terminal: font (the editor's, or the terminal's own), colours, cursor, padding and
    /// behaviour. Cheap when nothing changed, so the representable calls it on every update.
    func applyTerminalAppearance(_ settings: IDETerminalSettings, editorFontName: String, editorFontSize: Double) {
        terminalSettings = settings
        refreshAppearance(editorFontName: editorFontName, editorFontSize: editorFontSize)
    }

    private func refreshAppearance(editorFontName: String, editorFontSize: Double) {
        lastEditorFont = (editorFontName, editorFontSize)
        let settings = terminalSettings
        if settings.fontFollowsEditor {
            ghosttyView.applyFont(IDEEditorFonts.nsFont(familyName: editorFontName, size: CGFloat(editorFontSize)))
        } else {
            ghosttyView.applyFont(IDEEditorFonts.nsFont(familyName: settings.fontFamily, size: CGFloat(settings.fontSize)))
        }
        let configuration = GhosttyTerminalViewConfiguration(
            settings: settings,
            scheme: (
                foreground: IDEAppearance.NSToken.foreground.terminalHex,
                background: IDEAppearance.NSToken.editor.terminalHex,
                cursor: IDEAppearance.NSToken.accent.terminalHex),
            termName: IDEPreferences.shared.terminalShell.termName)
        ghosttyView.apply(configuration)
        layer?.backgroundColor = NSColor(
            srgbRed: CGFloat((configuration.vt.background >> 16) & 0xFF) / 255,
            green: CGFloat((configuration.vt.background >> 8) & 0xFF) / 255,
            blue: CGFloat(configuration.vt.background & 0xFF) / 255, alpha: 1).cgColor
        leadingInset?.constant = settings.paddingX
        topInset?.constant = settings.paddingY
        bottomInset?.constant = -settings.paddingY
    }

    func requestFocus() {
        window?.makeFirstResponder(ghosttyView)
    }

    func scheduleFocus() {
        pendingFocus = true
        if bounds.width > 0, bounds.height > 0 {
            pendingFocus = false
            Task { @MainActor [weak self] in
                self?.requestFocus()
            }
        }
    }

    func syncWorkingDirectory(_ url: URL?) {
        workingDirectory = url ?? FileManager.default.homeDirectoryForCurrentUser
    }

    func restartProcess() {
        guard !mirrorsOutput, !isShutDown else { return }
        // SIGHUP is what actually ends an interactive shell (SIGTERM is ignored),
        // so the next start uses the working directory just set (closing a folder
        // retargets the shell at the home directory). The backend already SIGHUPs
        // (plus a tty hangup) inside terminate; the extra kill here is a harmless
        // no-op for it.
        if ghosttyView.isProcessRunning {
            let pid = ghosttyView.shellPid
            ghosttyView.terminateProcess()
            if pid > 0 {
                kill(pid, SIGHUP)
            }
        }
        commandLaunch?.hasLaunched = false
        startProcessIfNeeded()
    }

    /// Draws text into a command tab. Queued until the view has a size, then fed to the terminal.
    func feedOutput(_ text: String) {
        guard mirrorsOutput, !text.isEmpty else { return }
        pendingMirror += text
        flushMirror()
    }

    private func flushMirror() {
        guard mirrorsOutput, !pendingMirror.isEmpty, bounds.width > 1, bounds.height > 1 else { return }
        ghosttyView.feedOutput(pendingMirror)
        pendingMirror.removeAll(keepingCapacity: true)
    }

    /// Wipes the screen and scrollback, then sends Ctrl-L so the shell draws its prompt again.
    func clearScreen() {
        ghosttyView.feedOutput("\u{1B}[H\u{1B}[2J\u{1B}[3J")
        ghosttyView.send(Data([0x0C]))
    }

    /// ⌘K clears the terminal, as in Terminal.app and IntelliJ's terminal. It is claimed only while
    /// this terminal has the keyboard: in an editor ⌘K starts the ⌘K ⌘D chord.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if window?.firstResponder === ghosttyView, modifiers == .command,
           event.charactersIgnoringModifiers?.lowercased() == "k" {
            clearScreen()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    // MARK: - Find

    /// This session's find bar, made on first ⌘F. Each terminal tab has its own, with its own needle
    /// and matches, so searching one shell never touches another.
    private(set) var findBar: GhosttyTerminalFindBar?

    var isFindBarVisible: Bool { findBar.map { !$0.isHidden } ?? false }

    /// ⌘F while this terminal has the keyboard (`IDEWorkspace.showFind`): shows the bar with the last
    /// search selected, or, when it is already open, puts the keyboard back in its field.
    func showFindBar() {
        let bar = findBar ?? makeFindBar()
        let wasHidden = bar.isHidden
        bar.isHidden = false
        if wasHidden, !bar.query.isEmpty {
            ghosttyView.search(bar.query)
        }
        bar.focusField()
    }

    /// Escape in the bar, or its ×: ends the search, clears the highlights and gives the keyboard
    /// back to the terminal.
    func closeFindBar() {
        guard let bar = findBar, !bar.isHidden else { return }
        bar.isHidden = true
        ghosttyView.endSearch()
        window?.makeFirstResponder(ghosttyView)
    }

    private func makeFindBar() -> GhosttyTerminalFindBar {
        let bar = GhosttyTerminalFindBar(frame: .zero)
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.isHidden = true
        bar.onQueryChange = { [weak self] in self?.ghosttyView.search($0) }
        bar.onNext = { [weak self] in self?.ghosttyView.findNext() }
        bar.onPrevious = { [weak self] in self?.ghosttyView.findPrevious() }
        bar.onClose = { [weak self] in self?.closeFindBar() }
        addSubview(bar, positioned: .above, relativeTo: ghosttyView)
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            // Clear of the overlay scroller.
            bar.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20),
            bar.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 6),
        ])
        findBar = bar
        return bar
    }

    /// Whether `responder` is the find bar's field, or the field editor typing into it.
    private func findBarOwns(_ responder: NSResponder) -> Bool {
        guard let bar = findBar else { return false }
        if let view = Self.view(for: responder) { return view.isDescendant(of: bar) }
        return false
    }

    /// The terminal session that `responder` belongs to: its terminal view, its find bar, or the
    /// field editor typing into that bar. Nil for anything else (an editor, a panel's table).
    static func owning(_ responder: NSResponder?) -> IDETerminalHostView? {
        guard let responder, var view = view(for: responder) else { return nil }
        while true {
            if let host = view as? IDETerminalHostView { return host }
            guard let parent = view.superview else { return nil }
            view = parent
        }
    }

    /// A field editor is a window-wide text view whose delegate is the field it edits.
    private static func view(for responder: NSResponder) -> NSView? {
        if let editor = responder as? NSTextView, editor.isFieldEditor, let field = editor.delegate as? NSView {
            return field
        }
        return responder as? NSView
    }

    /// Ends the shell. SIGHUP is what a closing terminal sends, and shells
    /// (and their foreground jobs) exit on it.
    func terminateProcess() {
        isActive = false
        isShutDown = true
        guard ghosttyView.isProcessRunning else { return }
        let pid = ghosttyView.shellPid
        ghosttyView.terminateProcess()
        if pid > 0 {
            kill(pid, SIGHUP)
        }
    }

    func startProcessIfNeeded() {
        guard !mirrorsOutput else { return }
        guard runsShell, !isShutDown else { return }
        guard bounds.width > 1, bounds.height > 1 else { return }
        guard !ghosttyView.isProcessRunning else { return }

        // Settings ▸ Terminal ▸ Shell is read here, so a change reaches the next shell that starts.
        guard commandLaunch?.hasLaunched != true else { return }
        let launch = commandLaunch?.launch ?? IDETerminalLaunch.make(
            shell: IDEPreferences.shared.terminalShell,
            resolvedLoginShell: IDETerminalShell.resolvedShell(),
            projectDirectory: workingDirectory)
        commandLaunch?.hasLaunched = true
        ghosttyView.startProcess(
            executable: launch.executable,
            execName: launch.execName,
            currentDirectory: launch.directory,
            arguments: launch.arguments,
            environment: launch.environment)
    }

    func handleProcessTerminated() {
        guard commandLaunch?.hasLaunched != true, runsShell, !mirrorsOutput else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            self?.startProcessIfNeeded()
        }
    }
}

// MARK: - Representable

private struct IDETerminalHostRepresentable: NSViewRepresentable {
    let tabID: UUID
    let workingDirectory: URL?
    let commandLaunch: IDETerminalCommand?
    let isActive: Bool
    /// Shown in a column, selected or not.
    let isColumnVisible: Bool
    let terminalSettings: IDETerminalSettings
    /// The editor's font, which the terminal follows unless its settings choose another.
    let editorFontName: String
    let editorFontSize: Double
    let uiColorSchemeID: String
    /// Read so a new request updates the view; `takeFocusRequest` answers it.
    let focusRequestID: UInt64
    /// Whether the user asked for the terminal. A shell that comes to the front on its own (a tab
    /// closed, a restored window) must not take the keyboard from the editor.
    let takeFocusRequest: () -> Bool
    let restartRequestID: UInt64
    let clearRequestID: UInt64
    let mirrorsOutput: Bool
    let agentFeedGeneration: UInt64
    let takeAgentFeed: () -> String
    let onTitleUpdate: (String) -> Void
    let onDirectoryUpdate: (URL) -> Void
    let onDesktopNotification: (String, String) -> Void
    /// Tells the workspace about the view, so closing the window can end its shell.
    let onHostCreated: (IDETerminalHostView) -> Void

    func makeNSView(context: Context) -> IDETerminalHostView {
        let view = IDETerminalHostView(frame: .zero)
        onHostCreated(view)
        view.workingDirectory = workingDirectory
        view.commandLaunch = commandLaunch
        view.onTitleUpdate = onTitleUpdate
        view.onDirectoryUpdate = onDirectoryUpdate
        view.onDesktopNotification = onDesktopNotification
        view.setMirrorsOutput(mirrorsOutput)
        view.setActive(isActive)
        view.setColumnVisible(isColumnVisible)
        view.applyTerminalAppearance(terminalSettings, editorFontName: editorFontName, editorFontSize: editorFontSize)
        context.coordinator.hostView = view
        context.coordinator.lastRestartRequestID = restartRequestID
        context.coordinator.lastClearRequestID = clearRequestID
        context.coordinator.lastUIColorSchemeID = uiColorSchemeID
        focusIfRequested(view)
        deliverAgentFeed(generation: agentFeedGeneration, to: view, coordinator: context.coordinator)
        return view
    }

    func updateNSView(_ view: IDETerminalHostView, context: Context) {
        view.onTitleUpdate = onTitleUpdate
        view.onDirectoryUpdate = onDirectoryUpdate
        view.onDesktopNotification = onDesktopNotification
        view.setMirrorsOutput(mirrorsOutput)
        view.syncWorkingDirectory(workingDirectory)
        if context.coordinator.lastUIColorSchemeID != uiColorSchemeID {
            context.coordinator.lastUIColorSchemeID = uiColorSchemeID
            view.applyUIColorScheme()
        }
        view.applyTerminalAppearance(terminalSettings, editorFontName: editorFontName, editorFontSize: editorFontSize)
        view.setActive(isActive)
        view.setColumnVisible(isColumnVisible)
        focusIfRequested(view)

        if context.coordinator.lastClearRequestID != clearRequestID {
            context.coordinator.lastClearRequestID = clearRequestID
            if isActive {
                view.clearScreen()
            }
        }

        if context.coordinator.lastRestartRequestID != restartRequestID {
            context.coordinator.lastRestartRequestID = restartRequestID
            if isActive {
                view.restartProcess()
            }
        }
        deliverAgentFeed(generation: agentFeedGeneration, to: view, coordinator: context.coordinator)
    }

    /// An agent command's tab answers the request without taking the keyboard: it has no input.
    private func focusIfRequested(_ view: IDETerminalHostView) {
        guard isActive, takeFocusRequest(), !mirrorsOutput else {
            return
        }
        view.scheduleFocus()
    }

    private func deliverAgentFeed(generation: UInt64, to view: IDETerminalHostView, coordinator: Coordinator) {
        guard mirrorsOutput, generation != coordinator.lastAgentFeedGeneration else { return }
        coordinator.lastAgentFeedGeneration = generation
        view.feedOutput(takeAgentFeed())
    }

    /// `static`, as `NSViewRepresentable` declares it: an instance method of this name is never called, and the
    /// shell of a view SwiftUI drops would run on with nothing showing it.
    static func dismantleNSView(_ nsView: IDETerminalHostView, coordinator: Coordinator) {
        nsView.terminateProcess()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    final class Coordinator {
        weak var hostView: IDETerminalHostView?
        var lastRestartRequestID: UInt64 = 0
        var lastClearRequestID: UInt64 = 0
        var lastAgentFeedGeneration: UInt64 = 0
        var lastUIColorSchemeID = ""
    }
}

// MARK: - Panel

struct IDETerminalPanel: View {
    @Environment(IDEWorkspace.self) private var workspace

    var body: some View {
        let _ = IDEBodyDiagnostics.note("IDETerminalPanel")
        VStack(spacing: 0) {
            HStack(spacing: IDEAppearance.Spacing.sm) {
                IDETerminalTabsBar()
                IDEIconButton(systemImage: "plus", help: "New Terminal Tab") {
                    workspace.terminal.addTerminalTab()
                }
                if workspace.bottomTabs.isSelected(.usages) {
                    IDEUsagesControls()
                } else if workspace.bottomTabs.isSelected(.problems) {
                    IDEProblemsControls()
                } else if workspace.bottomTabs.isSelected(.sourceControl) {
                    IDESourceControlControls()
                } else if let controls = workspace.languageModuleBottomTabs()
                    .first(where: { $0.tab == workspace.bottomPanel.selectedTab })?.controls {
                    // A language module's tab brings its own header controls.
                    IDEBottomTabContributionView(build: controls)
                } else if !workspace.bottomTabs.isSelected(.docker) {
                    IDEIconButton(systemImage: "arrow.clockwise", help: "Restart shell") {
                        workspace.terminal.restartTerminal()
                    }
                }
                IDETerminalLayoutMenu()
                // In Terminal mode the panel is the window: it is not resized, expanded or closed
                // from here (the toolbar leads to the editor).
                if !workspace.mode.isTerminalMode {
                    IDEIconButton(
                        systemImage: workspace.bottomPanel.isExpanded
                            ? "arrow.down.right.and.arrow.up.left"
                            : "arrow.up.forward.square",
                        help: workspace.bottomPanel.isExpanded ? "Restore Panel Size" : "Expand Over the Editor"
                    ) {
                        workspace.terminal.toggleBottomPanelExpanded()
                    }
                    IDEIconButton(systemImage: "xmark", help: "Close") {
                        workspace.terminal.hideTerminal()
                    }
                }
            }
            .ideIconButtonSize(.compact)
            .padding(.horizontal, IDEAppearance.Spacing.md)
            .padding(.vertical, IDEAppearance.Spacing.xs)

            ZStack {
                IDETerminalPanes()

                if workspace.bottomTabs.isSelected(.docker) {
                    IDEDockerPanel()
                        .environment(\.ideBottomTabFocus, focusRequest(for: .docker))
                }

                if workspace.bottomTabs.isAvailable(.problems) {
                    IDEProblemsPanel()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .opacity(workspace.bottomTabs.isSelected(.problems) ? 1 : 0)
                        .allowsHitTesting(workspace.bottomTabs.isSelected(.problems))
                        .accessibilityHidden(!workspace.bottomTabs.isSelected(.problems))
                        .disabled(!workspace.bottomTabs.isSelected(.problems))
                        .environment(\.ideBottomTabFocus, focusRequest(for: .problems))
                }

                if workspace.bottomTabs.isAvailable(.usages) {
                    IDEUsagesPanel()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .opacity(workspace.bottomTabs.isSelected(.usages) ? 1 : 0)
                        .allowsHitTesting(workspace.bottomTabs.isSelected(.usages))
                        .accessibilityHidden(!workspace.bottomTabs.isSelected(.usages))
                        .disabled(!workspace.bottomTabs.isSelected(.usages))
                        .environment(\.ideBottomTabFocus, focusRequest(for: .usages))
                }

                if workspace.bottomTabs.isAvailable(.sourceControl) {
                    IDESourceControlPanel(gitStatus: workspace.gitStatus)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .opacity(workspace.bottomTabs.isSelected(.sourceControl) ? 1 : 0)
                        .allowsHitTesting(workspace.bottomTabs.isSelected(.sourceControl))
                        .accessibilityHidden(!workspace.bottomTabs.isSelected(.sourceControl))
                        .disabled(!workspace.bottomTabs.isSelected(.sourceControl))
                        .environment(\.ideBottomTabFocus, focusRequest(for: .sourceControl))
                }

                // The language modules' tabs (Run, Gradle, HTTP, hierarchies, tests, debugger).
                ForEach(workspace.languageModuleBottomTabs(), id: \.tab) { contribution in
                    let isSelected = workspace.bottomPanel.selectedTab == contribution.tab
                    IDEBottomTabContributionView(build: contribution.content)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .opacity(isSelected ? 1 : 0)
                        .allowsHitTesting(isSelected)
                        .accessibilityHidden(!isSelected)
                        .disabled(!isSelected)
                        .environment(\.ideBottomTabFocus, focusRequest(for: contribution.tab))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
        }
        .background(IDEAppearance.ColorToken.panel)
        // The tabs behind the selected one, and the whole panel while it is hidden, stay mounted.
        // Disabled, they leave the Tab loop and their key equivalents (⌘R in an inspection's
        // toolbar) stop answering for a view nobody can see.
        .disabled(!workspace.bottomPanel.isVisible)
        .onExitCommand { workspace.terminal.hideTerminal() }
    }

    private func focusRequest(for tab: IDEBottomPanelTab) -> IDEBottomTabFocusRequest {
        IDEBottomTabFocusRequest(tab: tab, id: workspace.bottomPanel.focusRequestID, panel: workspace.bottomPanel)
    }
}

/// Draws one part of a module's tab in a body of its own. The contribution's closures read what the tab shows
/// (a console's log, a tree), and called from the panel's body those reads would be the panel's: every batch
/// of build output would evaluate the terminals, Problems and History along with the console.
struct IDEBottomTabContributionView: View {
    let build: @MainActor (IDEWorkspace) -> AnyView
    @Environment(IDEWorkspace.self) private var workspace

    var body: some View {
        // A view builder needs the `let`.
        // swiftlint:disable:next redundant_discardable_let
        let _ = IDEBodyDiagnostics.note("IDEBottomTabContributionView")
        build(workspace)
    }
}

/// The shells' panes: every tab stays mounted (an unmounted view ends its shell) and is placed at
/// the rectangle `IDETerminalTiling` gives it; tabs without a pane wait invisible. Dividers between
/// panes drag, and a tab dropped on a pane's edge splits it.
struct IDETerminalPanes: View {
    @Environment(IDEWorkspace.self) private var workspace
    @State private var dropPreview: DropPreview?

    private let headerHeight: CGFloat = 24
    private let coordinateSpaceName = "terminalPanes"
    /// Marks the drag payload as a terminal tab, so other text dropped here is ignored.
    nonisolated static let dragPrefix = "umbra-terminal-tab:"

    struct DropPreview: Equatable {
        var target: UUID
        var zone: IDEBottomPanelModel.DropZone
    }

    var body: some View {
        GeometryReader { proxy in
            let bounds = CGRect(origin: .zero, size: proxy.size)
            let panel = workspace.bottomPanel
            let layout = panel.layout
            let rects = layout.rects(in: bounds)
            let showsHeaders = panel.isShellSelected && panel.tiling.paneCount > 1
            let inset = showsHeaders ? headerHeight : 0
            ZStack(alignment: .topLeading) {
                ForEach(workspace.bottomPanel.tabs) { tab in
                    let rect = rects[tab.id]
                    let frame = rect ?? bounds
                    let isShown = rect != nil
                    let isSelected = isShown && tab.id == workspace.bottomPanel.selectedTabID
                    IDETerminalHostRepresentable(
                        tabID: tab.id,
                        workingDirectory: tab.workingDirectory,
                        commandLaunch: tab.commandLaunch,
                        isActive: workspace.bottomPanel.isVisible && isSelected,
                        isColumnVisible: workspace.bottomPanel.isVisible && isShown,
                        terminalSettings: workspace.preferences.terminal,
                        editorFontName: workspace.preferences.fontName,
                        editorFontSize: workspace.preferences.fontSize,
                        uiColorSchemeID: workspace.preferences.uiColorSchemeID,
                        focusRequestID: workspace.bottomPanel.focusRequestID,
                        takeFocusRequest: { [panel = workspace.bottomPanel] in panel.consumeFocusRequest(for: .terminal) },
                        restartRequestID: tab.restartRequestID,
                        clearRequestID: tab.clearRequestID,
                        mirrorsOutput: tab.agentCommandID != nil,
                        agentFeedGeneration: tab.agentFeedGeneration,
                        takeAgentFeed: { [weak workspace = workspace] in workspace?.takeAgentCommandFeed(tabID: tab.id) ?? "" },
                        // Weak: a running shell keeps its terminal view alive, and a strong capture
                        // here would keep the whole workspace alive through it after the window closes.
                        onTitleUpdate: { [weak workspace = workspace] in workspace?.terminal.updateTerminalTabTitle(tab.id, title: $0) },
                        onDirectoryUpdate: { [weak workspace = workspace] in workspace?.terminal.updateTerminalTabDirectory(tab.id, url: $0) },
                        onDesktopNotification: { [weak workspace = workspace] title, body in
                            workspace?.notifications.post(
                                title.isEmpty ? "Terminal" : title,
                                detail: body.isEmpty ? nil : body,
                                category: .terminal)
                        },
                        onHostCreated: { [weak workspace = workspace] in workspace?.terminal.registerTerminalHost($0, tabID: tab.id) }
                    )
                    .id(tab.id)
                    .frame(width: frame.width, height: max(frame.height - (isShown ? inset : 0), 0))
                    .offset(x: frame.minX, y: frame.minY + (isShown ? inset : 0))
                    .opacity(isShown ? 1 : 0)
                    .allowsHitTesting(isShown)
                    .accessibilityHidden(!isShown)
                }

                if showsHeaders {
                    ForEach(layout.paneIDs, id: \.self) { id in
                        if let rect = rects[id], let tab = workspace.bottomPanel.tabs.first(where: { $0.id == id }) {
                            IDETerminalPaneHeader(tab: tab, isFocused: id == workspace.bottomPanel.selectedTabID)
                                .frame(width: rect.width, height: headerHeight)
                                .offset(x: rect.minX, y: rect.minY)
                        }
                    }
                }

                ForEach(layout.dividers(in: bounds)) { divider in
                    dividerView(divider)
                }

                if panel.draggedTabID != nil, let dropPreview, let rect = rects[dropPreview.target] {
                    let area = Self.highlight(for: dropPreview.zone, in: rect)
                    RoundedRectangle(cornerRadius: IDEAppearance.Radius.control, style: .continuous)
                        .fill(IDEAppearance.ColorToken.accent.opacity(0.22))
                        .overlay(
                            RoundedRectangle(cornerRadius: IDEAppearance.Radius.control, style: .continuous)
                                .strokeBorder(IDEAppearance.ColorToken.accent, lineWidth: 2))
                        .frame(width: area.width, height: area.height)
                        .offset(x: area.minX, y: area.minY)
                        .allowsHitTesting(false)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
            .coordinateSpace(name: coordinateSpaceName)
            // A cancelled drag (Esc, or a release where nothing accepts it) never tells the drop
            // delegate it ended, so the highlight is also dropped as soon as the pointer moves
            // normally again, which it cannot while the drag session runs.
            .onContinuousHover { _ in
                if dropPreview != nil { dropPreview = nil }
            }
            .onChange(of: panel.draggedTabID) { _, id in
                if id == nil { dropPreview = nil }
            }
            .onDrop(of: [.plainText], delegate: IDETerminalDropDelegate(
                workspace: workspace, rects: rects, preview: $dropPreview))
        }
    }

    private func dividerView(_ divider: IDETerminalTiling.Divider) -> some View {
        IDETerminalDividerHandle(divider: divider, coordinateSpaceName: coordinateSpaceName)
    }

    /// The part of a pane the drop would take: the half on that edge, or all of it.
    static func highlight(for zone: IDEBottomPanelModel.DropZone, in rect: CGRect) -> CGRect {
        guard case .edge(let edge) = zone else { return rect }
        switch edge {
        case .leading: return CGRect(x: rect.minX, y: rect.minY, width: rect.width / 2, height: rect.height)
        case .trailing: return CGRect(x: rect.midX, y: rect.minY, width: rect.width / 2, height: rect.height)
        case .top: return CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height / 2)
        case .bottom: return CGRect(x: rect.minX, y: rect.midY, width: rect.width, height: rect.height / 2)
        }
    }
}

private struct IDETerminalDropDelegate: DropDelegate {
    let workspace: IDEWorkspace
    let rects: [UUID: CGRect]
    @Binding var preview: IDETerminalPanes.DropPreview?

    func validateDrop(info: DropInfo) -> Bool {
        workspace.bottomPanel.draggedTabID != nil && info.hasItemsConforming(to: [.plainText])
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        // A late update after the drop (or a foreign text drag) must not bring the highlight back.
        preview = workspace.bottomPanel.draggedTabID == nil ? nil : target(at: info.location)
        return DropProposal(operation: preview == nil ? .cancel : .move)
    }

    func dropExited(info: DropInfo) {
        preview = nil
    }

    func performDrop(info: DropInfo) -> Bool {
        let drop = target(at: info.location)
        preview = nil
        workspace.bottomPanel.draggedTabID = nil
        guard let drop, let provider = info.itemProviders(for: [.plainText]).first else { return false }
        _ = provider.loadObject(ofClass: NSString.self) { [weak workspace] item, _ in
            guard let text = item as? String, text.hasPrefix(IDETerminalPanes.dragPrefix),
                  let id = UUID(uuidString: String(text.dropFirst(IDETerminalPanes.dragPrefix.count))) else { return }
            Task { @MainActor in
                workspace?.terminal.dropTerminalTab(id, onto: drop.target, at: drop.zone)
            }
        }
        return true
    }

    private func target(at point: CGPoint) -> IDETerminalPanes.DropPreview? {
        guard let (id, rect) = rects.first(where: { $0.value.contains(point) }),
              id != workspace.bottomPanel.draggedTabID else { return nil }
        let zone = IDETerminalTiling.dropZone(
            at: CGPoint(x: point.x - rect.minX, y: point.y - rect.minY), in: rect.size)
        return IDETerminalPanes.DropPreview(target: id, zone: zone)
    }
}

/// A pane's tab when the panel is split: the shell's title, its close ×, and which pane has the
/// keyboard. Dragging it moves the shell to another pane and a double-click zooms it. Splitting and
/// the other controls are the panel's own (its toolbar, the right-click menu and the keys), not repeated.
private struct IDETerminalPaneHeader: View {
    @Environment(IDEWorkspace.self) private var workspace
    let tab: IDETerminalTab
    let isFocused: Bool

    var body: some View {
        HStack(spacing: IDEAppearance.Spacing.sm) {
            Image(systemName: "terminal")
                .font(.system(size: IDEAppearance.IconSize.smallGlyph))
                .foregroundStyle(IDEAppearance.ColorToken.muted)
            Text(tab.title)
                .font(IDEAppearance.Typography.tabLabel.weight(isFocused ? .medium : .regular))
                .foregroundStyle(isFocused ? IDEAppearance.ColorToken.foreground : IDEAppearance.ColorToken.muted)
                .lineLimit(1)
            Spacer(minLength: 0)
            // The tab's own close control, so a shell closes where it sits.
            IDEChromeTabCloseButton(side: 14) { workspace.terminal.closeTerminalTab(tab.id) }
        }
        .padding(.horizontal, IDEAppearance.Spacing.sm)
        .background(isFocused ? IDEAppearance.ColorToken.tabActive : IDEAppearance.ColorToken.tabBar)
        .overlay(alignment: .top) {
            if isFocused {
                Rectangle().fill(IDEAppearance.ColorToken.accent).frame(height: 2)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            workspace.terminal.selectTerminalTab(tab.id)
            workspace.terminal.toggleTerminalPaneZoom()
        }
        .onTapGesture { workspace.terminal.selectTerminalTab(tab.id) }
        .onDrag {
            workspace.bottomPanel.draggedTabID = tab.id
            return NSItemProvider(object: (IDETerminalPanes.dragPrefix + tab.id.uuidString) as NSString)
        }
        .contextMenu { IDETerminalTabMenu(tabID: tab.id) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Terminal pane, \(tab.title)")
        .accessibilityAddTraits(isFocused ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { workspace.terminal.selectTerminalTab(tab.id) }
        .accessibilityAction(named: "Zoom Pane") {
            workspace.terminal.selectTerminalTab(tab.id)
            workspace.terminal.toggleTerminalPaneZoom()
        }
    }
}

/// The right-click menu of a terminal tab or pane title: where to put the shell, and how to arrange
/// the panel.
struct IDETerminalTabMenu: View {
    @Environment(IDEWorkspace.self) private var workspace
    let tabID: UUID

    var body: some View {
        Button("Split Right") { workspace.terminal.splitTerminal(.trailing, with: tabID) }
        Button("Split Down") { workspace.terminal.splitTerminal(.bottom, with: tabID) }
        Button("Split Left") { workspace.terminal.splitTerminal(.leading, with: tabID) }
        Button("Split Up") { workspace.terminal.splitTerminal(.top, with: tabID) }
        Divider()
        Button("Show Only This Tab") { workspace.terminal.showOnlyTerminalTab(tabID) }
            .disabled(workspace.bottomPanel.tiling.paneCount < 2 && workspace.bottomPanel.selectedTabID == tabID)
        Menu("Layout") {
            ForEach(IDETerminalTiling.Preset.allCases, id: \.self) { preset in
                Button(preset.title) { workspace.terminal.applyTerminalLayout(preset) }
            }
        }
        Divider()
        Button("Close Tab") { workspace.terminal.closeTerminalTab(tabID) }
    }
}

/// The header menu that lays the terminal out: splits, halves, thirds and quarters, and how much of
/// the editor the panel takes.
private struct IDETerminalLayoutMenu: View {
    @Environment(IDEWorkspace.self) private var workspace

    var body: some View {
        IDEIconMenu(systemImage: "rectangle.split.3x1", help: "Terminal Layout") {
            Section("Split") {
                Button("Split Right") { workspace.terminal.splitTerminal(.trailing) }
                Button("Split Down") { workspace.terminal.splitTerminal(.bottom) }
                Button("Zoom Pane") { workspace.terminal.toggleTerminalPaneZoom() }
                    .disabled(workspace.bottomPanel.tiling.paneCount < 2)
            }
            Section("Arrange") {
                ForEach(IDETerminalTiling.Preset.allCases, id: \.self) { preset in
                    Button(preset.title) { workspace.terminal.applyTerminalLayout(preset) }
                }
            }
            // The window is the panel in Terminal mode: its size is not a choice there.
            if !workspace.mode.isTerminalMode {
                Section("Size") {
                    Toggle("Fullscreen", isOn: Binding(
                        get: { workspace.bottomPanel.isExpanded },
                        set: { _ in workspace.terminal.toggleBottomPanelExpanded() }
                    ))
                    ForEach(IDEBottomPanelSize.allCases, id: \.self) { preset in
                        Toggle(preset.title, isOn: Binding(
                            get: { !workspace.bottomPanel.isExpanded && workspace.bottomPanel.sizePreset == preset },
                            set: { _ in workspace.terminal.applyTerminalSize(preset) }
                        ))
                    }
                }
            }
        }
    }
}

/// Header controls shown in place of the shell's restart button while the Gradle console tab is
/// selected: elapsed time, Cancel (syncing) or Reload (idle), and Copy.
struct IDEHTTPConsoleControls: View {
    @Environment(IDEWorkspace.self) private var workspace
    @State private var webSocketDraft = ""

    var body: some View {
        HStack(spacing: IDEAppearance.Spacing.sm) {
            if workspace.httpSupport.isWebSocketOpen {
                TextField("Send text frame", text: $webSocketDraft)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 180)
                    .onSubmit(sendWebSocketFrame)
                    .help("Send a WebSocket text frame")
                IDEIconButton(
                    systemImage: "paperplane",
                    help: "Send WebSocket Frame",
                    isDisabled: webSocketDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ) {
                    sendWebSocketFrame()
                }
            }
            if let statusCode = workspace.httpSupport.lastStatusCode {
                Text("HTTP \(statusCode)")
                    .font(IDEAppearance.Typography.monoSmall)
                    .foregroundStyle(Color.httpStatus(statusCode) ?? IDEAppearance.ColorToken.muted)
            } else if workspace.httpSupport.isSending {
                Text(workspace.httpSupport.showsBenchmark ? "Benchmarking…" : "Sending…")
                    .font(IDEAppearance.Typography.monoSmall)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
            }
            if let metric = workspace.httpSupport.headerMetricText {
                Text(metric)
                    .font(IDEAppearance.Typography.monoSmall)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
            }
            if !workspace.httpSupport.environmentNames.isEmpty {
                Picker("Environment", selection: environmentSelection) {
                    ForEach(workspace.httpSupport.environmentNames, id: \.self) { name in
                        Text(name).tag(Optional(name))
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 120)
                .help("HTTP Environment")
            }
            IDEIconButton(
                systemImage: "stop.fill",
                help: "Stop HTTP Request",
                isDisabled: !workspace.httpSupport.isSending
            ) {
                workspace.httpSupport.cancel()
            }
            IDEIconButton(
                systemImage: "arrow.clockwise",
                help: workspace.httpSupport.resendHelp,
                isDisabled: !workspace.httpSupport.canResend
            ) {
                workspace.httpSupport.resend()
            }
            IDEIconButton(
                systemImage: workspace.httpSupport.showsPrettyBody ? "text.alignleft" : "curlybraces",
                help: workspace.httpSupport.showsPrettyBody ? "Show Raw Body" : "Show Pretty Body",
                isDisabled: !workspace.httpSupport.canTogglePretty
            ) {
                workspace.httpSupport.togglePrettyBody()
            }
            if !workspace.httpSupport.sendHistory.isEmpty {
                Menu {
                    ForEach(workspace.httpSupport.sendHistory.reversed()) { entry in
                        Button(entry.title) {
                            workspace.httpSupport.restoreHistory(entry.id)
                        }
                    }
                } label: {
                    Image(systemName: "clock.arrow.circlepath")
                }
                .menuStyle(.borderlessButton)
                .help("HTTP History")
                .accessibilityLabel("HTTP History")
            }
            IDEIconButton(
                systemImage: "terminal",
                help: "Copy as cURL",
                isDisabled: !workspace.httpSupport.canCopyAsCurl
            ) {
                workspace.copyLastHTTPRequestAsCurl()
            }
            IDEIconButton(
                systemImage: "arrow.left.arrow.right",
                help: "Compare with Previous",
                isDisabled: !workspace.httpSupport.canCompareWithPrevious
            ) {
                workspace.compareHTTPResponseWithPrevious()
            }
            IDEIconButton(
                systemImage: "doc.badge.ellipsis",
                help: "Compare with Saved File",
                isDisabled: !workspace.httpSupport.canCompareWithSavedFile
            ) {
                workspace.compareHTTPResponseWithSavedFile()
            }
            IDEIconButton(systemImage: "doc.on.doc", help: "Copy HTTP Response", action: copyOutput)
        }
    }

    private var environmentSelection: Binding<String?> {
        Binding(
            get: { workspace.httpSupport.selectedEnvironmentName },
            set: { workspace.httpSupport.selectEnvironment($0) }
        )
    }

    private func copyOutput() {
        let text: String
        if workspace.httpSupport.showsBenchmark, let summary = workspace.httpSupport.benchmarkSummary {
            text = summary.text
        } else {
            text = workspace.httpSupport.responseLog.lines.map(\.text).joined(separator: "\n")
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    private func sendWebSocketFrame() {
        let text = webSocketDraft
        webSocketDraft = ""
        workspace.httpSupport.sendWebSocketText(text)
    }
}

private extension NSColor {
    /// `0xRRGGBB` in sRGB, for the terminal's configuration.
    var terminalHex: UInt32 {
        guard let rgb = usingColorSpace(.sRGB) else { return 0 }
        func byte(_ value: CGFloat) -> UInt32 { UInt32((min(max(value, 0), 1) * 255).rounded()) }
        return (byte(rgb.redComponent) << 16) | (byte(rgb.greenComponent) << 8) | byte(rgb.blueComponent)
    }
}

/// The draggable line between two terminal panes. Drag to resize, double-click (or Return when
/// focused) to share the two panes evenly, arrow keys or VoiceOver's adjust action to nudge it.
private struct IDETerminalDividerHandle: View {
    let divider: IDETerminalTiling.Divider
    let coordinateSpaceName: String

    @Environment(IDEWorkspace.self) private var workspace
    @FocusState private var isFocused: Bool

    /// One keyboard or VoiceOver step, as a fraction of the split.
    private static let step = 0.05
    private let grab: CGFloat = 8

    private var isHorizontal: Bool { divider.axis == .horizontal }

    var body: some View {
        let container = divider.container
        Rectangle()
            .fill(isFocused ? IDEAppearance.ColorToken.accent : IDEAppearance.ColorToken.border)
            .frame(
                width: isHorizontal ? (isFocused ? 2 : 1) : container.width,
                height: isHorizontal ? container.height : (isFocused ? 2 : 1))
            .frame(width: isHorizontal ? grab : container.width, height: isHorizontal ? container.height : grab)
            .contentShape(Rectangle())
            .pointerStyle(isHorizontal ? .columnResize : .rowResize)
            .offset(
                x: isHorizontal ? divider.position - grab / 2 : container.minX,
                y: isHorizontal ? container.minY : divider.position - grab / 2)
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .named(coordinateSpaceName))
                    .onChanged { drag in
                        let origin = isHorizontal ? container.minX : container.minY
                        let length = isHorizontal ? container.width : container.height
                        guard length > 0 else { return }
                        let location = isHorizontal ? drag.location.x : drag.location.y
                        workspace.bottomPanel.moveDivider(divider, toFraction: Double((location - origin) / length))
                    })
            .onTapGesture(count: 2) { workspace.bottomPanel.resetDivider(divider) }
            .focusable()
            .focusEffectDisabled()
            .focused($isFocused)
            .onKeyPress(keys: [.leftArrow, .upArrow, .rightArrow, .downArrow]) { press in
                guard let direction = direction(of: press.key) else { return .ignored }
                workspace.bottomPanel.nudgeDivider(divider, by: direction * Self.step)
                return .handled
            }
            .onKeyPress(.return) {
                workspace.bottomPanel.resetDivider(divider)
                return .handled
            }
            .accessibilityElement()
            .accessibilityLabel("Terminal divider")
            .accessibilityHint("Adjust to resize the panes. Press Return to share them evenly.")
            .accessibilityValue("\(Int((IDETerminalTiling.fraction(of: divider) * 100).rounded())) percent")
            .accessibilityAdjustableAction { adjustment in
                switch adjustment {
                case .increment: workspace.bottomPanel.nudgeDivider(divider, by: Self.step)
                case .decrement: workspace.bottomPanel.nudgeDivider(divider, by: -Self.step)
                @unknown default: break
                }
            }
    }

    /// +1 toward the trailing or bottom edge, -1 toward the leading or top, nil for the other axis.
    private func direction(of key: KeyEquivalent) -> Double? {
        switch (isHorizontal, key) {
        case (true, .leftArrow), (false, .upArrow): -1
        case (true, .rightArrow), (false, .downArrow): 1
        default: nil
        }
    }
}
