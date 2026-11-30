// Compile with the unmodified IDERecoveryStore.swift; stand-ins supply its unrelated app types.
import Foundation

struct DiskSnapshot: Equatable, Sendable, Codable {}
struct IDESessionFiles { var directory: URL }
struct IDESessionWriteError: Error {
    enum Stage { case directory, writing, encoding }
    init(url: URL, stage: Stage, underlying: Error) {}
}

@main struct Probe {
    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("umbra-invalid-manifest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for scenario in ["malformed", "future-version"] {
            let directory = root.appendingPathComponent(scenario)
            let store = IDERecoveryStore(directory: directory)
            let id = UUID()
            let input = IDERecoveryManifest(documentID: id, url: nil, displayName: "Untitled", encodingID: "utf8", languageIdentifier: nil, selectedRanges: [], diskBaseline: nil, hasDiskBaseline: false, savedAt: Date(), bodyFile: "", byteCount: 0, utf16Length: 0, sha256: "")
            let written = try store.write(input, text: "irreplaceable unsaved text\n")
            let body = directory.appendingPathComponent(written.bodyFile)
            let manifest = store.manifestURL(for: id)
            if scenario == "malformed" {
                try Data("{".utf8).write(to: manifest)
            } else {
                var newer = written
                newer.version = IDERecoveryManifest.currentVersion + 1
                try JSONEncoder().encode(newer).write(to: manifest)
            }
            let before = FileManager.default.fileExists(atPath: body.path)
            let result = store.load()
            let after = FileManager.default.fileExists(atPath: body.path)
            print("\(scenario): body_before=\(before) invalid=\(result.invalid.count) restored=\(result.documents.count) manifest_after=\(FileManager.default.fileExists(atPath: manifest.path)) body_after=\(after)")
        }
    }
}
