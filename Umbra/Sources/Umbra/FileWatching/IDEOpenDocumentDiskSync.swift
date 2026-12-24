import Foundation
import Observation

/// What Umbra does when a file open in a text tab changes on disk (Settings ▸ Editor ▸ External
/// Changes). A buffer with unsaved edits is never replaced without asking, whatever the policy.
enum IDEExternalChangePolicy: String, CaseIterable, Identifiable, Sendable {
    /// A clean tab reloads silently; a dirty one gets the banner.
    case always
    /// Every changed tab gets the banner and reloads only when asked.
    case prompt
    /// Nothing reloads and no banner appears; a notification says the file changed. Saving over
    /// the newer file still asks first.
    case never

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .always: "Reload Automatically"
        case .prompt: "Ask"
        case .never: "Never Reload"
        }
    }
}

/// The banner a text tab shows for its file.
enum IDEExternalChangeState: Equatable, Sendable {
    case none
    /// The disk holds other bytes than the buffer was loaded or saved from.
    case changedOnDisk
    case deletedOnDisk
}

/// Keeps open text buffers in step with their files. It watches nothing itself: the window's
/// ``IDEProjectWatcher`` reports paths and ``handle(paths:)`` judges them by content against the
/// snapshot taken when the buffer was loaded, reloaded or saved. Language-agnostic: it sees paths
/// and asks the workspace, through closures, whether a buffer is dirty and how to reload it.
@MainActor
@Observable
final class IDEOpenDocumentDiskSync {
    private(set) var states: [String: IDEExternalChangeState] = [:]

    /// The policy in force, read at each change.
    @ObservationIgnored var policy: () -> IDEExternalChangePolicy = { .always }
    /// Whether the open text buffer for a path has unsaved edits; nil when none is open.
    @ObservationIgnored var isDirty: (String) -> Bool? = { _ in nil }
    /// Replaces a clean buffer with the disk's text. Must end in ``noteReloaded(path:)``.
    @ObservationIgnored var reload: (String) async -> Void = { _ in }
    /// Tells the user a file changed (`deleted: false`) or went away, under ``IDEExternalChangePolicy/never``.
    @ObservationIgnored var notify: (_ path: String, _ deleted: Bool) -> Void = { _, _ in }

    private struct Entry {
        /// The disk as the buffer last matched it. Nil when the file did not exist.
        var baseline: DiskSnapshot?
        /// A baseline being read (on open, after a save or a reload). Judging waits for it, so
        /// the event of Umbra's own save compares against what that save wrote.
        var pendingBaseline: Task<DiskSnapshot?, Never>?
        /// Disk bytes the user chose to keep their buffer over (Keep Mine), or was told about under
        /// `never`. The same bytes don't raise anything again.
        var dismissed: DiskSnapshot?
        /// Keep Mine's read of the disk, still running. The save check and judging wait for it.
        var pendingDismissal: Task<DiskSnapshot?, Never>?
        var isReconciling = false
        var needsAnotherPass = false
    }

    /// What the disk must still be when a baseline is read, or the buffer is already behind it.
    private enum Expectation: Sendable {
        /// The file as it was just before the buffer was loaded from it.
        case loaded(DiskStamp)
        /// The bytes Umbra wrote.
        case written(DiskSnapshot)
    }

    @ObservationIgnored private var entries: [String: Entry] = [:]
    /// Files being loaded, or loaded and not registered yet, as they were just before.
    @ObservationIgnored private var loadStamps: [String: DiskStamp] = [:]

    var openPaths: Set<String> { Set(entries.keys) }

    func state(for path: String?) -> IDEExternalChangeState {
        path.flatMap { states[$0] } ?? .none
    }

    // MARK: Registration

    /// The standardized paths of the text tabs that have a file. New paths get a baseline read
    /// from disk; closed ones are forgotten.
    func setOpenFiles(_ paths: Set<String>) {
        guard paths.count != entries.count || !paths.allSatisfy({ entries[$0] != nil }) else { return }
        for path in entries.keys where !paths.contains(path) {
            entries[path]?.pendingBaseline?.cancel()
            entries[path] = nil
            states[path] = nil
        }
        for path in paths where entries[path] == nil {
            entries[path] = Entry()
            refreshBaseline(path, expecting: loadStamps.removeValue(forKey: path).map(Expectation.loaded))
        }
    }

    /// A buffer is about to be loaded from `path`. A change that lands between that read and the
    /// baseline's is then seen as a change, not taken for what the buffer holds.
    func noteLoading(path: String) {
        loadStamps[path] = DiskStamp(url: URL(fileURLWithPath: path))
    }

    /// Umbra wrote the file. `wrote` is what it wrote (``IDESaveCommitCheck/written``); when the disk
    /// already holds something else, that is an external change. Without it, what is on disk now is
    /// taken for what the buffer holds.
    func noteSaved(path: String, wrote: DiskSnapshot? = nil) {
        matchDisk(path, expecting: wrote.map(Expectation.written))
    }

    /// The buffer was replaced with the disk's text.
    func noteReloaded(path: String) {
        matchDisk(path, expecting: loadStamps.removeValue(forKey: path).map(Expectation.loaded))
    }

    private func matchDisk(_ path: String, expecting expectation: Expectation?) {
        guard entries[path] != nil else { return }
        entries[path]?.pendingDismissal?.cancel()
        entries[path]?.pendingDismissal = nil
        entries[path]?.dismissed = nil
        states[path] = nil
        refreshBaseline(path, expecting: expectation)
    }

    /// Keep Mine: the buffer stays, and these disk bytes raise nothing again. The next save still
    /// writes over them without asking, since the user has seen them.
    func keepMine(path: String) {
        guard entries[path] != nil else { return }
        states[path] = nil
        let task = Task.detached(priority: .userInitiated) { DiskSnapshot.captureNow(url: URL(fileURLWithPath: path)) }
        entries[path]?.pendingDismissal = task
        Task {
            let snapshot = await task.value
            guard entries[path]?.pendingDismissal == task else { return }
            entries[path]?.dismissed = snapshot
            entries[path]?.pendingDismissal = nil
        }
    }

    /// Keep Mine's snapshot, waiting for it when it is still being read.
    private func dismissedSnapshot(_ path: String) async -> DiskSnapshot? {
        if let pending = entries[path]?.pendingDismissal { return await pending.value }
        return entries[path]?.dismissed
    }

    /// A save refused because the disk is newer (the agent's saves never ask): show the banner.
    func noteConflict(path: String) {
        guard entries[path] != nil else { return }
        states[path] = .changedOnDisk
    }

    /// Keep Editing a deleted file: the banner goes, the buffer stays; a save recreates the file.
    func dismissDeleted(path: String) {
        states[path] = nil
    }

    /// A restored tab whose file was already gone before Umbra opened it: no watcher event will
    /// ever arrive for it, and its baseline reads as missing too, so ``judge(_:)`` stays silent.
    /// Raises the same deleted-on-disk banner (or the notification under `never`) as a file
    /// deleted while open. Dirty and clean tabs both qualify; the banner's actions fit either.
    func noteRestoredMissing(path: String) {
        if entries[path] == nil {
            entries[path] = Entry()
            refreshBaseline(path)
        }
        guard states[path] != .deletedOnDisk else { return }
        if policy() == .never {
            notify(path, true)
            entries[path]?.baseline = nil
        } else {
            states[path] = .deletedOnDisk
        }
    }

    // MARK: Recovery

    /// The disk as the buffer for `path` last matched it, for a recovery copy. `known` is false
    /// while the first read is still running (or the path is not open).
    func recoveryBaseline(for path: String) -> (known: Bool, snapshot: DiskSnapshot?) {
        guard let entry = entries[path], entry.pendingBaseline == nil else { return (false, nil) }
        return (true, entry.baseline)
    }

    /// A buffer came back from a recovery copy: what the disk held when those edits were made is
    /// the baseline, not what it holds now, so a file changed since (by another editor, git, a
    /// sync) raises the banner, and a deleted one the deleted banner, instead of being taken as
    /// the starting point. Judged at once.
    func adoptRecoveredBaseline(path: String, snapshot: DiskSnapshot?) {
        if entries[path] == nil { entries[path] = Entry() }
        entries[path]?.pendingBaseline?.cancel()
        entries[path]?.pendingBaseline = nil
        entries[path]?.baseline = snapshot
        reconcile(path)
    }

    // MARK: Changes

    /// A batch of paths the watcher reported. Only open files are looked at.
    func handle(paths: Set<String>) {
        for path in entries.keys where paths.contains(path) {
            reconcile(path)
        }
    }

    /// Whether the file differs from what the buffer was loaded from, ignoring bytes the user
    /// already kept their buffer over. A missing file is not a conflict: saving recreates it.
    ///
    /// `honoringKeepMine: false` also counts bytes the user already kept their buffer over: an
    /// explicit Reload All from Disk answers to the disk, not to an earlier dismissal.
    func diskChangedSinceLoad(path: String, honoringKeepMine: Bool = true) async -> Bool {
        await saveCheck(path: path, honoringKeepMine: honoringKeepMine).changed
    }

    /// ``diskChangedSinceLoad(path:honoringKeepMine:)`` with the disk it judged, so the write can
    /// make sure it replaces those bytes and no others (``IDESaveCommitCheck``).
    func saveCheck(path: String, honoringKeepMine: Bool = true) async -> (changed: Bool, disk: DiskSnapshot?) {
        let entry = entries[path]
        let baseline = await entry?.pendingBaseline?.value ?? entry?.baseline
        guard let current = await DiskSnapshot.capture(url: URL(fileURLWithPath: path)) else { return (false, nil) }
        guard entry != nil else { return (false, current) }
        if honoringKeepMine, let dismissed = await dismissedSnapshot(path), dismissed.sameContent(as: current) {
            return (false, current)
        }
        guard let baseline else { return (true, current) }
        return (!baseline.sameContent(as: current), current)
    }

    private func refreshBaseline(_ path: String, expecting expectation: Expectation? = nil) {
        entries[path]?.pendingBaseline?.cancel()
        let task = Task.detached(priority: .utility) {
            Self.baseline(DiskSnapshot.captureNow(url: URL(fileURLWithPath: path)), expecting: expectation)
        }
        entries[path]?.pendingBaseline = task
        Task {
            let snapshot = await task.value
            guard entries[path]?.pendingBaseline == task else { return }
            entries[path]?.baseline = snapshot
            entries[path]?.pendingBaseline = nil
            // The file may have changed before this read, and its event may have come and gone.
            if expectation != nil { reconcile(path) }
        }
    }

    /// What the buffer matches: the disk as it is now, unless that is not what was loaded or written.
    nonisolated private static func baseline(_ current: DiskSnapshot?, expecting expectation: Expectation?) -> DiskSnapshot? {
        switch expectation {
        case nil:
            current
        case .loaded(let stamp):
            current.map(stamp.matches) == true ? current : stamp.unknownContent
        case .written(let written):
            current?.looksLikeCopy(of: written) == true ? current : written
        }
    }

    /// One pass at a time per path; events during a pass run one more after it.
    private func reconcile(_ path: String) {
        guard entries[path] != nil else { return }
        if entries[path]?.isReconciling == true {
            entries[path]?.needsAnotherPass = true
            return
        }
        entries[path]?.isReconciling = true
        Task {
            repeat {
                entries[path]?.needsAnotherPass = false
                await judge(path)
            } while entries[path]?.needsAnotherPass == true
            entries[path]?.isReconciling = false
        }
    }

    private func judge(_ path: String) async {
        guard let entry = entries[path] else { return }
        let baseline: DiskSnapshot?
        if let pending = entry.pendingBaseline {
            baseline = await pending.value
        } else {
            baseline = entry.baseline
        }
        let current = await DiskSnapshot.capture(url: URL(fileURLWithPath: path))
        guard entries[path] != nil, let dirty = isDirty(path) else { return }

        guard let current else {
            guard baseline != nil, states[path] != .deletedOnDisk else { return }
            if policy() == .never {
                notify(path, true)
                entries[path]?.baseline = nil
            } else {
                states[path] = .deletedOnDisk
            }
            return
        }
        if let baseline, baseline.sameContent(as: current) {
            // Touched, or edited and put back: nothing to show.
            states[path] = nil
            return
        }
        if let dismissed = await dismissedSnapshot(path), dismissed.sameContent(as: current) { return }
        guard entries[path] != nil else { return }

        switch policy() {
        case .always where !dirty:
            await reload(path)
        case .always, .prompt:
            states[path] = .changedOnDisk
        case .never:
            entries[path]?.dismissed = current
            states[path] = nil
            notify(path, false)
        }
    }
}
