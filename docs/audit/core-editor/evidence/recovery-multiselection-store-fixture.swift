// Tests selection serialization in the unmodified production recovery store.
import Foundation
struct DiskSnapshot: Equatable, Sendable, Codable {}
struct IDESessionFiles { var directory: URL }
struct IDESessionWriteError: Error {
    enum Stage { case directory, writing, encoding }
    init(url: URL, stage: Stage, underlying: Error) {}
}
@main struct Probe {
    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("umbra-selection-store-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = IDERecoveryStore(directory: root)
        let selections = [IDERecoveryRange(NSRange(location: 1, length: 0)), IDERecoveryRange(NSRange(location: 4, length: 2))]
        let manifest = IDERecoveryManifest(documentID: UUID(), url: nil, displayName: "Untitled", encodingID: "utf8", languageIdentifier: nil, selectedRanges: selections, diskBaseline: nil, hasDiskBaseline: false, savedAt: Date(), bodyFile: "", byteCount: 0, utf16Length: 0, sha256: "")
        try store.write(manifest, text: "0123456789")
        let result = store.load()
        guard let restored = result.documents.first else { fatalError("missing recovery document") }
        print("saved_ranges=\(selections.map { "\($0.location):\($0.length)" }.joined(separator: ",")) loaded_ranges=\(restored.manifest.selectedRanges.map { "\($0.location):\($0.length)" }.joined(separator: ",")) invalid=\(result.invalid.count)")
    }
}
