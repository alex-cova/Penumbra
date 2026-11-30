import Foundation
import Penumbra

/// Keeps a copy of every unsaved text buffer of one window in its recovery folder
/// (``IDERecoveryStore``), so edits survive Umbra being killed, crashing or the Mac losing power
/// before they are saved. The original file is never written.
///
/// Typing costs one counter bump (`noteEdit()`): one task sleeps for `idleDelay`, then copies the
/// buffers that changed since their last copy. The copy is a piece-tree snapshot taken on the main
/// actor; the string, the hash and the write happen off it. An entry goes when its buffer is no
/// longer unsaved (saved, reverted, closed); a write that fails leaves the previous entry as it was
/// and is reported once until writing works again.
@MainActor
final class IDERecoveryJournal {
    typealias Sleeper = @Sendable (Duration) async throws -> Void

    /// One unsaved buffer, as the workspace hands it over.
    struct Candidate {
        struct Fingerprint: Hashable {
            var buffer: ObjectIdentifier?
            var generation: UInt64
            var url: URL?
            var encodingID: String
            var selection: [Int]
        }

        var manifest: IDERecoveryManifest
        var export: DocumentTextExport
        /// What the text and its metadata were when this was taken; an unchanged fingerprint is
        /// not written again.
        var fingerprint: Fingerprint
        var utf16Length: Int
    }

    /// The buffers to keep, gathered on the main actor at each pass. Set by the workspace.
    var collect: @MainActor () -> [Candidate] = { [] }
    /// The folder of this window, or nil while it has none (session persistence off).
    var store: @MainActor () -> IDERecoveryStore? = { nil }
    /// Runs after a pass wrote copies: the workspace stores its window session then, so the tabs a
    /// copy belongs to are on disk too and a crash restores them in place.
    var didWrite: @MainActor () -> Void = {}
    /// How a failure (or the recovery after one) is told to the user.
    var post: @MainActor (_ title: String, _ detail: String, _ severity: IDENotificationSeverity) -> Void = { _, _, _ in }

    /// A buffer larger than this is not copied (its copy would be slower than typing allows and
    /// as large as the file); the user is told once.
    var maximumUTF16Length = 32 * 1024 * 1024
    var idleDelay: Duration = .seconds(1)
    /// A buffer this large is copied at most once per ``largeBufferInterval``: its copy is a write
    /// of tens of megabytes, which every idle second would be too much.
    var largeBufferUTF16Length = 4 * 1024 * 1024
    var largeBufferInterval: TimeInterval = 10

    /// While true, nothing is written or removed: the window has not yet applied what the previous
    /// run left, and a pass now would delete it.
    private(set) var isSuspended = true
    /// The failure being reported, until a pass writes everything it wanted.
    private(set) var currentFailure: IDESessionWriteError?
    /// Completed passes, for tests and the harness.
    private(set) var passCount = 0

    private let sleeper: Sleeper
    private var generation: UInt64 = 0
    private var task: Task<Void, Never>?
    private var running: Task<Bool, Never>?
    private var needsAnotherPass = false
    private var written: [UUID: Candidate.Fingerprint] = [:]
    private var lastWrite: [UUID: Date] = [:]
    private var warnedTooLarge: Set<UUID> = []
    /// A large buffer was left for a later pass; the idle task keeps going until it is written.
    private var hasDeferredWrites = false

    init(sleeper: @escaping Sleeper = { try await Task.sleep(for: $0) }) {
        self.sleeper = sleeper
    }

    /// A buffer changed, or a dirty flag flipped. Cheap: it runs for every keystroke.
    func noteEdit() {
        generation &+= 1
        guard !isSuspended, task == nil else { return }
        task = Task { [weak self] in
            while let self, !Task.isCancelled {
                let seen = self.generation
                do { try await self.sleeper(self.idleDelay) } catch { break }
                guard !Task.isCancelled else { break }
                // Still typing: wait another period, but never longer than a few periods in a row.
                if self.generation != seen, self.deferrals < 4 {
                    self.deferrals += 1
                    continue
                }
                self.deferrals = 0
                _ = await self.flush()
                if self.generation == seen, !self.hasDeferredWrites { break }
            }
            self?.task = nil
        }
    }

    private var deferrals = 0

    /// Starts journaling once the restored session's recovered text has been applied.
    func resume() {
        guard isSuspended else { return }
        isSuspended = false
        noteEdit()
    }

    /// Stops the idle task; nothing is deleted.
    func stop() {
        task?.cancel()
        task = nil
        isSuspended = true
    }

    /// Writes every changed unsaved buffer and removes entries whose buffer is no longer unsaved.
    /// Returns whether everything wanted was written. One pass at a time; a call during a pass
    /// waits for it and runs another.
    @discardableResult
    func flush() async -> Bool {
        guard !isSuspended else { return false }
        if let running {
            // The pass in progress runs once more and answers for both.
            needsAnotherPass = true
            return await running.value
        }
        let pass = Task { await self.runPasses() }
        running = pass
        let ok = await pass.value
        running = nil
        return ok
    }

    private func runPasses() async -> Bool {
        var ok = true
        repeat {
            needsAnotherPass = false
            ok = await runOnePass()
        } while needsAnotherPass && !isSuspended
        return ok
    }

    private func runOnePass() async -> Bool {
        guard let store = store() else { return true }
        let candidates = collect()
        var wanted: [UUID: Candidate] = [:]
        for candidate in candidates { wanted[candidate.manifest.documentID] = candidate }
        var tooLarge: [String] = []
        var toWrite: [Candidate] = []
        hasDeferredWrites = false
        let now = Date()
        for candidate in wanted.values where written[candidate.manifest.documentID] != candidate.fingerprint {
            if candidate.utf16Length > largeBufferUTF16Length,
               let last = lastWrite[candidate.manifest.documentID], now.timeIntervalSince(last) < largeBufferInterval {
                hasDeferredWrites = true
                continue
            }
            if candidate.utf16Length > maximumUTF16Length {
                if warnedTooLarge.insert(candidate.manifest.documentID).inserted {
                    tooLarge.append(candidate.manifest.displayName)
                }
                continue
            }
            toWrite.append(candidate)
        }
        let keep = Set(wanted.keys)
        let jobs = toWrite.map { (manifest: $0.manifest, export: $0.export) }
        let outcome = await Task.detached(priority: .utility) { () -> (written: [UUID], removed: [UUID], failure: IDESessionWriteError?) in
            var writtenIDs: [UUID] = []
            var removedIDs: [UUID] = []
            var failure: IDESessionWriteError?
            for job in jobs {
                let text = job.export.materializeUTF16Text()
                var manifest = job.manifest
                manifest.savedAt = Date()
                do {
                    try store.write(manifest, text: text)
                    writtenIDs.append(manifest.documentID)
                } catch let error as IDESessionWriteError {
                    failure = failure ?? error
                } catch {
                    failure = failure ?? IDESessionWriteError(url: store.directory, stage: .writing, underlying: error)
                }
            }
            for id in store.documentIDs() where !keep.contains(id) {
                do {
                    try store.remove(documentID: id)
                    removedIDs.append(id)
                } catch let error as IDESessionWriteError {
                    failure = failure ?? error
                } catch {}
            }
            return (writtenIDs, removedIDs, failure)
        }.value
        for id in outcome.written {
            if let fingerprint = wanted[id]?.fingerprint { written[id] = fingerprint }
            lastWrite[id] = Date()
        }
        for id in written.keys where !keep.contains(id) { written[id] = nil }
        for id in lastWrite.keys where !keep.contains(id) { lastWrite[id] = nil }
        warnedTooLarge.formIntersection(keep)
        passCount += 1
        if !outcome.written.isEmpty { didWrite() }
        if !tooLarge.isEmpty {
            post(
                "No recovery copy for \(tooLarge.joined(separator: ", "))",
                "The file is too large to copy while you edit. Save it to keep your changes.",
                .warning
            )
        }
        if let failure = outcome.failure {
            reportFailure(failure)
            return false
        }
        if currentFailure != nil {
            currentFailure = nil
            post("Unsaved changes are being backed up again", "Umbra could write its recovery copies again.", .success)
        }
        return true
    }

    private func reportFailure(_ failure: IDESessionWriteError) {
        NSLog("Umbra: recovery write failed: %@", failure.localizedDescription)
        let isNew = currentFailure == nil
        currentFailure = failure
        guard isNew else { return }
        post(
            "Umbra couldn't back up unsaved changes",
            "\(failure.reason) The last recovery copy is kept, but edits since then would be lost if Umbra quit unexpectedly. Save your files to keep them.",
            .error
        )
    }

    /// The user discarded the window's unsaved edits (Don't Save, a confirmed quit): drop the folder.
    func discardAll() async {
        task?.cancel()
        task = nil
        isSuspended = true
        // A pass already writing finishes first, so nothing it writes outlives the removal.
        if let running { _ = await running.value }
        written = [:]
        guard let store = store() else { return }
        do {
            try store.removeAll()
        } catch let error as IDESessionWriteError {
            NSLog("Umbra: could not remove recovery data: %@", error.localizedDescription)
        } catch {}
    }

    /// Quitting was confirmed (every buffer saved, or the user agreed to lose what was not): drop
    /// the folder now, synchronously, since the process is about to end.
    func discardAllNow() {
        task?.cancel()
        task = nil
        isSuspended = true
        written = [:]
        guard let store = store() else { return }
        try? store.removeAll()
    }

    /// Forgets what was written so the next pass writes every buffer again (after the window
    /// adopted another folder).
    func forgetWritten() {
        written = [:]
    }
}
