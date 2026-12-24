import Foundation
import Penumbra

/// What restoring the previous run's recovery copies did, for tests and the full-app harness.
struct IDERecoveryRestoreReport: Equatable, Sendable {
    /// Tabs of the restored session whose unsaved text came back.
    var restoredIntoTabs: [UUID] = []
    /// Copies with no tab in the restored session, opened as new tabs.
    var reopened: [UUID] = []
    /// Restored buffers whose file changed or went away since the edits were made (the banner shows).
    var conflicts: [String] = []
    /// Copies that could not be used and were left on disk.
    var invalid: [String] = []
    /// Where those were moved (`IDERecoveryStore.quarantine`), out of reach of every window.
    var quarantined: [String] = []
    /// Copies that were read but could not be applied (the text could not be loaded). They stay
    /// where they are and are offered again at the next launch.
    var failed: [UUID] = []
    /// Copies from another folder (or under another tab's id) whose source entry was removed after
    /// this window's folder held their text.
    var movedIntoWindow: [UUID] = []
}

/// Recovery copies of unsaved buffers (`IDERecoveryJournal`): wiring, what each pass copies, and
/// putting the copies back after a launch.
extension IDEWorkspace {
    /// The session files the recovery folder belongs to, or nil when nothing may be written.
    var recoverySessionFilesInUse: IDESessionFiles? {
        if let recoverySessionFiles { return recoverySessionFiles }
        return Self.isSessionPersistenceEnabled ? IDESessionFiles.standard : nil
    }

    /// This window's recovery folder (it follows the window id it adopts on restore).
    var recoveryStore: IDERecoveryStore? {
        recoverySessionFilesInUse.map { IDERecoveryStore.forWindow(windowID, in: $0) }
    }

    func configureRecoveryJournal() {
        recoveryJournal.store = { [weak self] in
            guard let self, !self.isTornDown else { return nil }
            return self.recoveryStore
        }
        recoveryJournal.collect = { [weak self] in self?.recoveryCandidates() ?? [] }
        // The session names the tabs the copies go back into; without it a crash before any other
        // session write brings the copies back as new tabs, not in their places.
        recoveryJournal.didWrite = { [weak self] in self?.persistence.save() }
        recoveryJournal.post = { [weak self] title, detail, severity in
            self?.notifications.post(title, detail: detail, category: .general, severity: severity)
        }
    }

    /// Every unsaved text buffer, as a snapshot cheap enough to take on the main actor: a live
    /// editor's piece tree, or a background tab's captured buffer.
    func recoveryCandidates() -> [IDERecoveryJournal.Candidate] {
        var candidates: [IDERecoveryJournal.Candidate] = []
        let drafts = multiBuffers.all.compactMap { entry -> (WorkbenchDocument, UInt64)? in
            guard let draft = entry.session.recoveryDraft() else { return nil }
            return (draft, entry.session.recoveryGeneration)
        }
        let documents = workbench.allDocuments().filter { $0.contentKind == .text && $0.isDirty }
        for (document, generation) in documents.map({ ($0, $0.contentGeneration) }) + drafts {
            let export: DocumentTextExport
            let fingerprint: IDERecoveryJournal.Candidate.Fingerprint
            let length: Int
            var selection = document.selectedRanges
            if let live = livePane(for: document) {
                let textView = live.host.textView
                export = textView.exportDocumentText()
                selection = textView.selectedRanges.isEmpty ? [textView.selectedRange] : textView.selectedRanges
                length = textView.documentLength
                fingerprint = .init(
                    buffer: textView.stringViewObjectIdentifier,
                    generation: textView.contentGeneration,
                    url: document.url,
                    encodingID: document.encoding.id,
                    selection: selection.flatMap { [$0.location, $0.length] }
                )
            } else if let background = document.exportBufferText() {
                export = background
                length = document.rangeReader?.utf16Length ?? (document.text as NSString).length
                fingerprint = .init(
                    buffer: document.pendingState.map(ObjectIdentifier.init),
                    generation: generation,
                    url: document.url,
                    encodingID: document.encoding.id,
                    selection: selection.flatMap { [$0.location, $0.length] }
                )
            } else {
                continue
            }
            let baseline = document.url.map { diskSync.recoveryBaseline(for: $0.standardizedFileURL.path) }
            let manifest = IDERecoveryManifest(
                documentID: document.id,
                url: document.url,
                displayName: document.displayName,
                encodingID: document.encoding.id,
                languageIdentifier: document.languageIdentifier,
                selectedRanges: selection.map(IDERecoveryRange.init),
                diskBaseline: baseline?.snapshot,
                hasDiskBaseline: baseline?.known ?? false,
                savedAt: Date(),
                bodyFile: "",
                byteCount: 0,
                utf16Length: length,
                sha256: ""
            )
            candidates.append(.init(manifest: manifest, export: export, fingerprint: fingerprint, utf16Length: length))
        }
        return candidates
    }

    /// Puts the previous run's unsaved text back: into the restored tab it belongs to, or into a new
    /// tab when the session did not list it. A buffer whose file changed since the edits keeps the
    /// edits, the file is not touched, and the External Changes banner offers Reload, Keep Mine and
    /// Compare. Copies are deleted only once the journal has written them for this window (or the
    /// buffer is no longer unsaved); a copy that could not be applied stays for the next launch,
    /// and one that could not be read is moved to `Recovery/Unreadable/`. Then journaling starts.
    func restoreRecoveredDocuments() async {
        defer { recoveryJournal.resume() }
        guard let ownStore = recoveryStore, let sessionFiles = recoverySessionFilesInUse else { return }
        var stores = [ownStore]
        if let known = adoptsOrphanedRecovery {
            stores += IDERecoveryStore.orphanedStores(in: sessionFiles, knownWindowIDs: known.union([windowID]))
        }
        adoptsOrphanedRecovery = nil
        let loaded = await Task.detached(priority: .userInitiated) {
            stores.map { store -> (IDERecoveryStore, IDERecoveryLoadResult, URL?) in
                let result = store.load()
                // Before the journal runs: a later copy of the same document would otherwise
                // replace the unreadable manifest and remove its bodies.
                return (store, result, store.quarantine(result.invalid))
            }
        }.value
        var report = IDERecoveryRestoreReport()
        /// Entries whose text now lives in a buffer under another id or came from another folder:
        /// removed from their source only once this window's folder holds that buffer.
        var moves: [(source: IDERecoveryStore, sourceID: UUID, targetID: UUID)] = []
        var restoredNames: [String] = []
        for (store, result, quarantine) in loaded {
            report.invalid += result.invalid.map { "\(store.directory.lastPathComponent)/\($0)" }
            if let quarantine { report.quarantined.append(quarantine.path) }
            for recovered in result.documents {
                let documents = workbench.allDocuments()
                let target = documents.first { $0.id == recovered.manifest.documentID }
                    ?? recovered.manifest.url.flatMap { url in
                        documents.first { $0.contentKind == .text && $0.url?.standardizedFileURL == url.standardizedFileURL }
                    }
                let applied: WorkbenchDocument?
                if let target {
                    applied = await applyRecovered(recovered, onto: target) ? target : nil
                    if applied != nil { report.restoredIntoTabs.append(target.id) }
                } else {
                    applied = openRecovered(recovered)
                    if let applied { report.reopened.append(applied.id) }
                }
                guard let applied else {
                    report.failed.append(recovered.manifest.documentID)
                    continue
                }
                if store == ownStore, applied.id == recovered.manifest.documentID {
                    // Same folder, same id: the journal's next copy replaces it in place.
                    recoveryJournal.adopt([applied.id])
                } else {
                    moves.append((store, recovered.manifest.documentID, applied.id))
                }
                restoredNames.append(applied.displayName)
                if let url = applied.url, recovered.manifest.hasDiskBaseline {
                    let path = url.standardizedFileURL.path
                    let current = await DiskSnapshot.capture(url: url)
                    let unchanged: Bool
                    switch (recovered.manifest.diskBaseline, current) {
                    case let (baseline?, current?): unchanged = baseline.sameContent(as: current)
                    case (nil, nil): unchanged = true
                    default: unchanged = false
                    }
                    if !unchanged { report.conflicts.append(path) }
                    diskSync.adoptRecoveredBaseline(path: path, snapshot: recovered.manifest.diskBaseline)
                }
            }
        }
        lastRecoveryRestore = report
        if !restoredNames.isEmpty {
            let names = restoredNames.prefix(5).joined(separator: ", ") + (restoredNames.count > 5 ? "…" : "")
            notifications.post(
                "Recovered unsaved changes in \(restoredNames.count) file\(restoredNames.count == 1 ? "" : "s")",
                detail: report.conflicts.isEmpty
                    ? "\(names). They are not saved yet; the files on disk were not changed."
                    : "\(names). \(report.conflicts.count) of them changed on disk since: both versions are kept, and the banner offers Compare.",
                category: .general,
                severity: report.conflicts.isEmpty ? .info : .warning
            )
        }
        if !report.invalid.isEmpty {
            let place = report.quarantined.first ?? IDERecoveryStore.root(in: sessionFiles).path
            notifications.post(
                "Some recovery data could not be read",
                detail: "It was not opened and was kept in \(place).",
                category: .general,
                severity: .warning
            )
        }
        if !report.failed.isEmpty {
            notifications.post(
                "Some unsaved changes could not be reopened",
                detail: "\(report.failed.count) recovery cop\(report.failed.count == 1 ? "y was" : "ies were") kept and will be offered again at the next launch.",
                category: .general,
                severity: .warning
            )
        }
        // Copies now held by this window's buffers under another id or from another folder: write
        // them here first, then remove each source entry whose buffer this folder now holds. The
        // rest of a source folder (an entry that was not applied or not written) stays.
        lastRecoveryRestore = report
        guard !moves.isEmpty else { return }
        recoveryJournal.resume()
        _ = await recoveryJournal.flush()
        var removals: [IDERecoveryStore: Set<UUID>] = [:]
        for move in moves where recoveryJournal.hasWrittenCopy(of: move.targetID) {
            removals[move.source, default: []].insert(move.sourceID)
            report.movedIntoWindow.append(move.sourceID)
        }
        for (store, ids) in removals {
            if store == ownStore {
                // The old entry under another id is now the journal's to remove (next pass).
                recoveryJournal.adopt(ids)
            } else {
                try? store.remove(documentIDs: ids)
            }
        }
        lastRecoveryRestore = report
        if removals[ownStore] != nil { _ = await recoveryJournal.flush() }
    }

    /// Replaces a restored tab's text with its recovery copy. A file-backed tab gets a file-backed
    /// buffer again (the copy is mapped from a private temporary file), so a large file is not
    /// held as one string.
    private func applyRecovered(_ recovered: IDERecoveredDocument, onto document: WorkbenchDocument) async -> Bool {
        let manifest = recovered.manifest
        let encoding = TextFileEncoding.named(manifest.encodingID) ?? document.encoding
        if document.isFileBacked {
            guard let loaded = await loadRecoveredBuffer(recovered.text, like: document) else { return false }
            document.pendingState = loaded.pendingState
            document.isFileBacked = loaded.isFileBacked
            document.rangeReader = loaded.rangeReader
            document.text = loaded.text
        } else {
            document.pendingState = nil
            document.rangeReader = nil
            document.text = recovered.text
        }
        document.encoding = encoding
        // The edits are here even when the file was not readable; the baseline adopted for them
        // decides whether a save asks first.
        document.isContentUnavailable = false
        document.isDirty = true
        Self.applySelection(of: manifest, to: document)
        document.contentGeneration &+= 1
        return true
    }

    /// A recovery copy whose tab is not in the session: a new, unsaved tab with the copy's text.
    private func openRecovered(_ recovered: IDERecoveredDocument) -> WorkbenchDocument? {
        let manifest = recovered.manifest
        let identifier = manifest.languageIdentifier ?? manifest.url.flatMap { LanguageIdentifier.identifier(for: $0) }
        let document = WorkbenchDocument(
            id: manifest.documentID,
            url: manifest.url,
            displayName: manifest.displayName,
            text: recovered.text,
            language: nil,
            languageIdentifier: identifier,
            isDirty: true
        )
        Self.applySelection(of: manifest, to: document)
        document.language = IDELanguageSupport.fileBackedLanguageResolver(document: document)
        document.encoding = TextFileEncoding.named(manifest.encodingID) ?? .utf8
        workbench.openDocument(document)
        return document
    }

    /// Every saved selection (several carets come back as several), clamped to the copy's length.
    /// The manifest does not record which caret was primary: the first in document order is.
    private static func applySelection(of manifest: IDERecoveryManifest, to document: WorkbenchDocument) {
        let ranges = manifest.selectedRanges.map { clamped($0.nsRange, to: manifest.utf16Length) }
        let primary = ranges.first ?? NSRange(location: 0, length: 0)
        document.setSelectedRanges(ranges, primary: primary)
    }

    private static func clamped(_ range: NSRange?, to length: Int) -> NSRange {
        guard let range else { return NSRange(location: 0, length: 0) }
        let location = min(max(range.location, 0), length)
        return NSRange(location: location, length: min(max(range.length, 0), length - location))
    }

    /// Loads `text` as a file-backed buffer with `document`'s language and the editor's theme:
    /// written to a private temporary file that is unlinked once mapped (the mapping keeps the
    /// bytes, as for a file opened in another encoding).
    private func loadRecoveredBuffer(_ text: String, like document: WorkbenchDocument) async -> WorkbenchDocument? {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("umbra-recovered-\(UUID().uuidString).txt")
        do {
            try await Task.detached(priority: .userInitiated) {
                try Data(text.utf8).write(to: temp, options: [.atomic])
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temp.path)
            }.value
        } catch {
            return nil
        }
        defer { try? FileManager.default.removeItem(at: temp) }
        let identifier = document.languageIdentifier ?? document.url.flatMap { LanguageIdentifier.identifier(for: $0) }
        let language = document.largeFileNotice == nil
            ? IDELanguageSupport.language(forIdentifier: identifier, fileURL: document.url ?? temp)
            : nil
        return try? await WorkbenchDocument.load(
            contentsOf: temp,
            theme: IDEEditorTheme.shared.current,
            lineHeightMultiplier: CGFloat(preferences.lineHeightMultiplier),
            language: language,
            languageIdentifier: identifier,
            languageProvider: language == nil ? nil : Self.languageProvider,
            encoding: .utf8
        )
    }
}
