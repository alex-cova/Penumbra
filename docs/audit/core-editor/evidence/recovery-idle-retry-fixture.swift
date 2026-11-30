// Production recovery store and journal; only the export and file-error injection are stand-ins.
import Foundation
import Penumbra

struct DiskSnapshot: Equatable, Sendable, Codable {}
struct IDESessionFiles { var directory: URL }
struct IDESessionWriteError: Error, LocalizedError, @unchecked Sendable {
    enum Stage { case directory, writing, encoding }
    var reason: String { "fixture error" }
    init(url: URL, stage: Stage, underlying: Error) {}
}
enum IDENotificationSeverity { case warning, error, success }
final class WriteGate: @unchecked Sendable {
    private let lock = NSLock()
    private var shouldFail = true
    private var count = 0
    func attempt(_ data: Data, _ url: URL) throws {
        lock.lock()
        count += 1
        let fails = shouldFail
        lock.unlock()
        if fails { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)) }
        try data.write(to: url, options: .atomic)
    }
    func allow() { lock.lock(); shouldFail = false; lock.unlock() }
    func attempts() -> Int { lock.lock(); defer { lock.unlock() }; return count }
}

@main struct Probe {
    @MainActor static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("umbra-retry-probe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let gate = WriteGate()
        var store = IDERecoveryStore(directory: root)
        store.io.writeAtomically = { data, url in try gate.attempt(data, url) }
        let capturedStore = store
        let id = UUID()
        let manifest = IDERecoveryManifest(documentID: id, url: nil, displayName: "Untitled", encodingID: "utf8", languageIdentifier: nil, selectedRanges: [], diskBaseline: nil, hasDiskBaseline: false, savedAt: Date(), bodyFile: "", byteCount: 0, utf16Length: 0, sha256: "")
        let fingerprint = IDERecoveryJournal.Candidate.Fingerprint(buffer: nil, generation: 1, url: nil, encodingID: "utf8", selection: [])
        let candidate = IDERecoveryJournal.Candidate(manifest: manifest, export: DocumentTextExport(), fingerprint: fingerprint, utf16Length: 23)
        let journal = IDERecoveryJournal()
        journal.idleDelay = .milliseconds(50)
        journal.store = { capturedStore }
        journal.collect = { [candidate] }
        var notices: [String] = []
        journal.post = { title, _, _ in notices.append(title) }
        journal.resume()
        try await Task.sleep(for: .milliseconds(400))
        print("initial_failure: attempts=\(gate.attempts()) entries=\(capturedStore.documentIDs().count) failure=\(journal.currentFailure != nil)")
        gate.allow()
        try await Task.sleep(for: .milliseconds(500))
        print("storage_available_idle: attempts=\(gate.attempts()) entries=\(capturedStore.documentIDs().count) failure=\(journal.currentFailure != nil)")
        journal.noteEdit()
        try await Task.sleep(for: .milliseconds(400))
        print("after_new_edit_signal: attempts=\(gate.attempts()) entries=\(capturedStore.documentIDs().count) failure=\(journal.currentFailure != nil) success_notice=\(notices.contains("Unsaved changes are being backed up again"))")
        journal.stop()
    }
}
