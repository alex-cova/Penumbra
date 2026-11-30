// Production store/journal, with a stub export paused before the store write begins.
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
func waitForExport() -> Bool { auditExportStarted.wait(timeout: .now() + 5) == .success }

@main struct Probe {
    @MainActor static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("umbra-discard-race-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = IDERecoveryStore(directory: root.appendingPathComponent("Recovery"))
        let id = UUID()
        let manifest = IDERecoveryManifest(documentID: id, url: nil, displayName: "Untitled", encodingID: "utf8", languageIdentifier: nil, selectedRanges: [], diskBaseline: nil, hasDiskBaseline: false, savedAt: Date(), bodyFile: "", byteCount: 0, utf16Length: 0, sha256: "")
        try store.write(manifest, text: "previous copy\n")
        let fingerprint = IDERecoveryJournal.Candidate.Fingerprint(buffer: nil, generation: 1, url: nil, encodingID: "utf8", selection: [])
        let candidate = IDERecoveryJournal.Candidate(manifest: manifest, export: DocumentTextExport(block: true), fingerprint: fingerprint, utf16Length: 23)
        let journal = IDERecoveryJournal()
        journal.store = { store }
        journal.collect = { [candidate] }
        journal.resume()
        let flush = Task { await journal.flush() }
        let began = await Task.detached { waitForExport() }.value
        guard began else { auditExportContinue.signal(); fatalError("export did not begin") }
        journal.discardAllNow()
        print("after discard: recovery_directory_exists=\(FileManager.default.fileExists(atPath: store.directory.path))")
        auditExportContinue.signal()
        let success = await flush.value
        let loaded = store.load()
        print("after in-flight pass completes: success=\(success) recovered=\(loaded.documents.map(\.text).debugDescription) directory_exists=\(FileManager.default.fileExists(atPath: store.directory.path))")
    }
}
