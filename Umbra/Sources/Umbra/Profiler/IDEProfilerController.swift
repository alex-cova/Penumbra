import AppKit
import JavaIntelligence
import Observation
import Penumbra
import UniformTypeIdentifiers

/// What the profiler asks of its window. `IDEWorkspace` conforms (`IDEWorkspace+ProfilerHost.swift`)
/// and the controller holds it weakly. The window owns the tabs, the editors and the settings.
@MainActor
protocol IDEProfilerHost: IDEProjectRoot, IDEProblemReporting, IDEEditorNavigation {
    var isDarkEditorTheme: Bool { get }
    /// Where a class's source file would be, in the order they are searched.
    func debugSourceRoots() -> [URL]
    /// The JDK the project resolves to (for `jfr`), if any.
    func projectJDK() async -> JDKInstallation?
    /// The source file of a project class the index knows, for a frame outside the source roots.
    func indexedSourceFile(ofClass qualifiedName: String) async -> URL?
    /// Opens recordings in a profile tab (or the run's live tab).
    func openProfile(recordings: [URL], title: String, runID: String?, project: URL?)
    func showJavaSettings()
    func focusActiveEditor()
    /// The profile tab of `documentID` shows the file's bytes instead.
    func reopenProfileTabAsHex(documentID: UUID)
    /// Repaints the annotation column (profile hints or Git blame) and the hot-line tint of every editor.
    func refreshAnnotationColumns()
}

/// Moves whenever the profiled runs on disk change. Shared, because every window on a project lists the same folder.
@MainActor
@Observable
final class IDEProfiledRuns {
    static let shared = IDEProfiledRuns()
    private(set) var revision = 0

    func didChange() { revision += 1 }
}

/// One window's profiler: the open profile sessions, the editor line hints that follow the tab the
/// user last touched, baselines to compare with, recent runs and what a frame opens.
///
/// Opening a tab (a recording, a live run, a Swift trace) is the window's: it owns the panes. This
/// owns what a session needs to be made and everything the editors read from a profile.
@MainActor
@Observable
final class IDEProfilerController {
    let sessions = IDEProfilerSessionStore()
    /// The line costs the editors draw (annotation column and hot-line tint).
    let hints = IDEProfileLineHints()
    /// The profile tab that feeds ``hints``.
    @ObservationIgnored weak var hintsSession: IDEProfilerSession?
    @ObservationIgnored private weak var host: (any IDEProfilerHost)?

    func attach(host: any IDEProfilerHost) {
        self.host = host
    }

    // MARK: - Recordings

    /// Whether `url` is a recording to open in the profiler: the `FLR\0` magic, or a `.jfr` name on
    /// bytes that are not text (so a notes file called `x.jfr` still opens as text).
    static func isFlightRecording(_ url: URL) -> Bool {
        guard url.isFileURL else {
            return false
        }
        if JavaFlightRecordingDetector.isRecording(at: url) {
            return true
        }
        guard JavaFlightRecordingDetector.hasRecordingExtension(url),
              FileManager.default.fileExists(atPath: url.path) else { return false }
        let head = IDEHexRouting.readHead(url)
        return !head.isEmpty && BinaryContentDetector.looksBinary(head)
    }

    /// Every `.jfr` beside `url` when that folder is a profiled run's (they all belong to one run),
    /// else just `url`; the largest first.
    static func recordings(sharingFolderWith url: URL) -> [URL] {
        let folder = url.deletingLastPathComponent()
        let isRunFolder = folder.path.contains("/Profiles/")
        guard isRunFolder else {
            return [url]
        }
        let siblings = JavaProfileGradleScript.recordings(in: folder)
        return siblings.isEmpty ? [url] : siblings
    }

    // MARK: - Sessions

    func makeSession(recordings: [URL], title: String, runID: String?) -> IDEProfilerSession {
        let session = IDEProfilerSession(recordings: recordings, title: title, runID: runID)
        session.confirmThresholdBytes = IDEPreferences.shared.javaProfileConfirmMegabytes * 1_024 * 1_024
        session.jfrCandidates = { [weak self] in
            await self?.jdkCandidates() ?? []
        }
        session.openFrame = { [weak self] className, line, _ in
            self?.openFrame(className: className, line: line)
        }
        let roots = IDEProfileSourceRoots()
        session.classifyClass = { [weak self, roots] className in
            self?.classOrigin(className, roots: roots) ?? .library
        }
        session.onQueryChanged = { [weak self, weak session] in
            guard let self, let session else {
                return
            }
            self.queryChanged(session)
        }
        session.makeBaselineSession = { [weak self] recordings, title in
            guard let self else {
                return IDEProfilerSession(recordings: recordings, title: title)
            }
            return self.makeSession(recordings: recordings, title: title, runID: nil)
        }
        session.baselineCandidates = { [weak self, weak session] in
            guard let self, let session else {
                return []
            }
            return self.baselineCandidates(excluding: session)
        }
        session.chooseBaselineFile = { [weak self, weak session] in
            guard let self, let session else {
                return
            }
            self.chooseBaselineRecording(for: session)
        }
        session.chooseJDK = { [weak self] in
            self?.host?.showJavaSettings()
        }
        session.focusEditor = { [weak self] in
            self?.host?.focusActiveEditor()
        }
        session.openAsHex = { [weak self, weak session] in
            guard let self, let session, let documentID = self.sessions.documentID(forSessionID: session.id) else {
                return
            }
            self.host?.reopenProfileTabAsHex(documentID: documentID)
        }
        return session
    }

    /// Takes a closed tab's session out of the registry; the editors stop following it. The caller
    /// detaches the viewer and cancels the session.
    func removeSession(for documentID: UUID) -> IDEProfilerSession? {
        guard let session = sessions.removeSession(for: documentID) else {
            return nil
        }
        if hintsSession === session {
            hintsSession = nil
            refreshHints()
        }
        return session
    }

    // MARK: - Line hints in the editor

    /// A tab's query changed or its recording arrived: it is the profile the hints follow.
    func queryChanged(_ session: IDEProfilerSession) {
        // A baseline being read for a comparison is in no tab, and must not drive the editor.
        guard session.phase == .ready, sessions.contains(session) else {
            return
        }
        hintsSession = session
        refreshHints()
    }

    /// Looking at a recording makes it the one the editors' line hints follow.
    func follow(_ session: IDEProfilerSession) {
        guard session.phase == .ready, hintsSession !== session else {
            return
        }
        hintsSession = session
        refreshHints()
    }

    /// Rebuilds the line costs from the followed tab (off the main actor) and repaints the editors.
    func refreshHints() {
        guard IDEPreferences.shared.javaProfileLineHints, let session = hintsSession,
              session.phase == .ready, session.kind != .gc,
              let tree = session.tree, let symbols = session.symbols else {
            hints.clear()
            host?.refreshAnnotationColumns()
            return
        }
        let ticket = hints.beginUpdate()
        let title = session.title
        Task.detached(priority: .userInitiated) { [weak self] in
            let lines = JavaLineProfile.build(from: tree, symbols: symbols)
            await MainActor.run { [weak self] in
                guard let self, self.hints.finishUpdate(ticket: ticket, profile: lines, title: title) else {
                    return
                }
                self.host?.refreshAnnotationColumns()
            }
        }
    }

    /// Settings or the Run menu turned the hints on or off.
    func lineHintsPreferenceChanged() {
        refreshHints()
    }

    /// Whether the profiler's hints, and not git blame, fill the annotation column of `url`.
    func hintsOwnAnnotations(of url: URL?) -> Bool {
        guard let url, IDEPreferences.shared.javaProfileLineHints, hints.isActive else {
            return false
        }
        return hints.lines(forFile: url, roots: host?.debugSourceRoots() ?? []) != nil
    }

    /// Fills the annotation column of `textView` when the hints own it for `url`.
    func applyLineHints(to textView: TextView, url: URL?) {
        guard let url, hintsOwnAnnotations(of: url),
              let annotations = hints.annotations(
                forFile: url, roots: host?.debugSourceRoots() ?? [], lineCount: textView.lineCount
              ) else { return }
        textView.setGutterAnnotations(annotations, edited: nil)
    }

    /// The hot lines of `url`, tinted where no other band is.
    func heatBackgrounds(forFile url: URL?, avoiding existing: [LineBackground]) -> [LineBackground] {
        guard IDEPreferences.shared.javaProfileLineHints, hints.isActive, let url else {
            return []
        }
        let heat = hints.heat(forFile: url, roots: host?.debugSourceRoots() ?? [])
        guard !heat.isEmpty else {
            return []
        }
        var taken = Set<Int>()
        for band in existing {
            for line in band.line..<(band.line + max(band.lineCount, 1)) { taken.insert(line) }
        }
        let base: CGFloat = (host?.isDarkEditorTheme ?? false) ? 0.10 : 0.13
        return heat.compactMap { entry in
            guard !taken.contains(entry.line) else {
                return nil
            }
            let alpha = base + 0.22 * CGFloat(entry.intensity)
            return LineBackground(line: entry.line, lineCount: 1, color: NSColor.systemOrange.withAlphaComponent(alpha).cgColor)
        }
    }

    // MARK: - Baselines

    /// What a profile tab can be compared with: the other open profile tabs (already read), then the
    /// newest recorded runs of this project.
    func baselineCandidates(excluding session: IDEProfilerSession) -> [IDEProfilerSession.BaselineCandidate] {
        var result: [IDEProfilerSession.BaselineCandidate] = []
        var seen = Set(session.recordings.map(\.standardizedFileURL))
        for other in sessions.allSessions where other.id != session.id && other.profile != nil {
            result.append(IDEProfilerSession.BaselineCandidate(
                id: "tab-\(other.id)", title: other.title, subtitle: "open", recordings: other.recordings, profile: other.profile
            ))
            seen.formUnion(other.recordings.map(\.standardizedFileURL))
        }
        for recent in recentProfiles() {
            guard let first = recent.recordings.first, !seen.contains(first.standardizedFileURL) else { continue }
            result.append(IDEProfilerSession.BaselineCandidate(
                id: "run-\(recent.run.id)", title: recent.title, subtitle: recent.detail,
                recordings: recent.recordings, profile: nil
            ))
        }
        return result
    }

    func chooseBaselineRecording(for session: IDEProfilerSession) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = "Choose the recording to compare this one with."
        if let type = UTType(filenameExtension: "jfr") { panel.allowedContentTypes = [type] }
        panel.allowsOtherFileTypes = true
        guard panel.runModal() == .OK, let url = panel.url else {
            return
        }
        session.setBaseline(IDEProfilerSession.BaselineCandidate(
            id: "file-\(url.path)", title: url.lastPathComponent, subtitle: "file",
            recordings: Self.recordings(sharingFolderWith: url), profile: nil
        ))
    }

    // MARK: - Recent profiles

    /// This project's newest profiled runs (Run ▸ Recent Profiles). Reads their folders, so a view
    /// calls it from a body of its own; ``IDEProfiledRuns`` tells that body when to ask again.
    func recentProfiles(limit: Int = 10) -> [JavaRecentProfile] {
        _ = IDEProfiledRuns.shared.revision
        guard let root = host?.projectRootURL else {
            return []
        }
        return JavaRecentProfile.list(
            artifacts: IDEJavaRunProvider.artifacts, projectHash: JavaRunArtifacts.projectHash(for: root), limit: limit
        )
    }

    func deleteRecentProfile(_ profile: JavaRecentProfile) {
        IDEJavaRunProvider.artifacts.delete(profile.run)
        IDEProfiledRuns.shared.didChange()
    }

    // MARK: - A frame's source

    /// `app.Outer$Inner` and `app.Cart$$Lambda/0x…` both live in `app.Outer` / `app.Cart`.
    static func topLevelClassName(of className: String) -> String {
        className.split(separator: "$", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? className
    }

    /// `app/Outer.java` for a class of that file, relative to a source root.
    static func sourcePath(ofClass className: String) -> String {
        topLevelClassName(of: className).replacing(".", with: "/") + ".java"
    }

    /// Opens the source of `className` (a binary name: `app.Spin$Worker`, `app.Cart$$Lambda/0x…`) at
    /// `line`. Project sources are found by the declaring file's name; a class that is only in a
    /// library says so (its decompiled source is Go to Definition's, which needs a place in a file).
    func openFrame(className: String, line: Int) {
        guard let host else {
            return
        }
        let topLevel = Self.topLevelClassName(of: className)
        let relative = Self.sourcePath(ofClass: className)
        for root in host.debugSourceRoots() {
            let candidate = root.appendingPathComponent(relative)
            if FileManager.default.fileExists(atPath: candidate.path) {
                if line > 0 {
                    host.revealSource(file: candidate, line: line)
                } else {
                    Task { await host.openSource(file: candidate) }
                }
                return
            }
        }
        // A source the index knows but the roots above do not cover (a generated or attached root).
        Task { @MainActor [weak self] in
            if let url = await self?.host?.indexedSourceFile(ofClass: topLevel) {
                if line > 0 { self?.host?.revealSource(file: url, line: line) } else { await self?.host?.openSource(file: url) }
                return
            }
            self?.host?.reportRunProblem("\(topLevel) is not in the project's sources, so there is no file to open.")
        }
    }
}

extension IDEProfilerController {
    private func jdkCandidates() async -> [JDKInstallation] {
        var candidates: [JDKInstallation] = []
        if let project = await host?.projectJDK() {
            candidates.append(project)
        }
        // A newer JDK's tool reads older recordings, so the rest come newest first.
        let installed = JDKLocator().discoverAll().sorted { $0.featureVersion > $1.featureVersion }
        for jdk in installed where !candidates.contains(where: { $0.home == jdk.home }) { candidates.append(jdk) }
        return candidates
    }

    private func classOrigin(_ className: String, roots: IDEProfileSourceRoots) -> IDEProfilerSession.FrameOrigin {
        let candidates = roots.value ?? host?.debugSourceRoots() ?? []
        roots.value = candidates
        let relative = Self.sourcePath(ofClass: className)
        for root in candidates where FileManager.default.fileExists(atPath: root.appendingPathComponent(relative).path) {
            return .project
        }
        return .library
    }
}

/// The source roots of a window's project, looked up once for a profile tab's colouring.
private final class IDEProfileSourceRoots {
    var value: [URL]?
}

extension JavaRecentProfile {
    /// `2 hours ago · 14 MB · profile · depth 128`.
    var detail: String {
        var parts = [run.modified.formatted(.relative(presentation: .named))]
        parts.append(ByteCountFormatter.string(fromByteCount: Int64(run.bytes), countStyle: .file))
        if let settings = info?.settings { parts.append(settings) }
        return parts.joined(separator: " · ")
    }
}
