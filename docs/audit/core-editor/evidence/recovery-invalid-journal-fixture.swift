// Compiles the unmodified production recovery store and journal with small unrelated-type stubs.
import Foundation

struct DiskSnapshot: Equatable, Sendable, Codable {}
struct IDESessionFiles { var directory: URL }
struct IDESessionWriteError: Error, LocalizedError, @unchecked Sendable {
    enum Stage { case directory, writing, encoding }
    var reason: String { "fixture error" }
    init(url: URL, stage: Stage, underlying: Error) {}
}
enum IDENotificationSeverity { case warning, error, success }

@main struct Probe {
    @MainActor static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("umbra-invalid-journal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = IDERecoveryStore(directory: root)
        let id = UUID()
        let manifest = IDERecoveryManifest(documentID: id, url: nil, displayName: "Untitled", encodingID: "utf8", languageIdentifier: nil, selectedRanges: [], diskBaseline: nil, hasDiskBaseline: false, savedAt: Date(), bodyFile: "", byteCount: 0, utf16Length: 0, sha256: "")
        let written = try store.write(manifest, text: "unsaved text\n")
        let body = root.appendingPathComponent(written.bodyFile)
        let metadata = store.manifestURL(for: id)
        // A body with the wrong hash is refused by load, but is intentionally retained there.
        try Data("damaged but possibly salvageable text\n".utf8).write(to: body)
        let loaded = store.load()
        print("after load: invalid=\(loaded.invalid.count) restored=\(loaded.documents.count) manifest=\(FileManager.default.fileExists(atPath: metadata.path)) body=\(FileManager.default.fileExists(atPath: body.path))")
        let journal = IDERecoveryJournal()
        journal.store = { store }
        journal.collect = { [] }
        journal.resume()
        let ok = await journal.flush()
        journal.stop()
        print("after empty journal pass: success=\(ok) manifest=\(FileManager.default.fileExists(atPath: metadata.path)) body=\(FileManager.default.fileExists(atPath: body.path))")
    }
}
