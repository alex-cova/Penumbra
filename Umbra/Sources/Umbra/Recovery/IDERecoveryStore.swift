import CryptoKit
import Foundation
import OSLog

/// A UTF-16 range of a recovered buffer's selection.
struct IDERecoveryRange: Codable, Equatable, Sendable {
    var location: Int
    var length: Int

    init(_ range: NSRange) {
        location = range.location
        length = range.length
    }

    var nsRange: NSRange { NSRange(location: location, length: length) }
}

/// What a recovery entry says about one unsaved buffer. The text itself is in `bodyFile`, next to
/// the manifest, and is accepted only when its size and SHA-256 match.
struct IDERecoveryManifest: Codable, Equatable, Sendable {
    static let currentVersion = 1

    var version = IDERecoveryManifest.currentVersion
    /// `WorkbenchDocument.id`: what the restored session's tab carries.
    var documentID: UUID
    /// The file the buffer belongs to; nil for an untitled buffer.
    var url: URL?
    var displayName: String
    /// `TextFileEncoding.id` the file is saved in. The body is always UTF-8.
    var encodingID: String
    var languageIdentifier: String?
    var selectedRanges: [IDERecoveryRange]
    /// The file on disk as the buffer last matched it (loaded, reloaded or saved). Nil when there
    /// was no file then, or it had not been read yet (`hasDiskBaseline` false).
    var diskBaseline: DiskSnapshot?
    var hasDiskBaseline: Bool
    var savedAt: Date
    var bodyFile: String
    var byteCount: Int
    var utf16Length: Int
    var sha256: String
}

/// One recovered buffer: its manifest and verified text.
struct IDERecoveredDocument: Equatable, Sendable {
    var manifest: IDERecoveryManifest
    var text: String
}

/// What reading a recovery folder found.
struct IDERecoveryLoadResult: Equatable, Sendable {
    var documents: [IDERecoveredDocument] = []
    /// Manifests that could not be used (unreadable, a newer format, a body missing or not matching
    /// its hash). They are left on disk: deleting the only copy of someone's edits is never safe.
    var invalid: [String] = []
}

/// The file operations the store uses, replaceable in tests to inject a failed or interrupted write.
struct IDERecoveryFileIO: Sendable {
    /// Writes `data` to `url` atomically: complete or not at all.
    var writeAtomically: @Sendable (_ data: Data, _ url: URL) throws -> Void = { data, url in
        try data.write(to: url, options: .atomic)
    }

    static let standard = IDERecoveryFileIO()
}

/// The recovery folder of one window: `<document id>.json` manifests and `<document id>-<uuid>.body`
/// texts. Written so an interruption at any point leaves the previous entry usable: the new body is
/// written first (atomically, under a new name), then the manifest is replaced atomically, and only
/// then is the old body deleted. A body no manifest names is what an interrupted write leaves, and
/// is removed when the folder is read. Synchronous and not main-actor: call it off the main actor.
struct IDERecoveryStore: Sendable, Hashable {
    let directory: URL
    var io: IDERecoveryFileIO = .standard

    static func == (lhs: IDERecoveryStore, rhs: IDERecoveryStore) -> Bool { lhs.directory == rhs.directory }
    func hash(into hasher: inout Hasher) { hasher.combine(directory) }

    /// `Recovery/` inside the session folder, so `--session-dir` (and a test's folder) moves it too.
    static func root(in sessionFiles: IDESessionFiles) -> URL {
        sessionFiles.directory.appendingPathComponent("Recovery", isDirectory: true)
    }

    static func forWindow(_ windowID: UUID, in sessionFiles: IDESessionFiles) -> IDERecoveryStore {
        IDERecoveryStore(directory: root(in: sessionFiles).appendingPathComponent(windowID.uuidString, isDirectory: true))
    }

    /// Recovery folders of windows that `knownWindowIDs` does not list: a window whose session entry
    /// was never written or was lost, but whose unsaved text was journaled.
    static func orphanedStores(in sessionFiles: IDESessionFiles, knownWindowIDs: Set<UUID>) -> [IDERecoveryStore] {
        let root = root(in: sessionFiles)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return names.sorted().compactMap { name in
            guard let id = UUID(uuidString: name), !knownWindowIDs.contains(id) else { return nil }
            return IDERecoveryStore(directory: root.appendingPathComponent(name, isDirectory: true))
        }
    }

    func manifestURL(for documentID: UUID) -> URL {
        directory.appendingPathComponent("\(documentID.uuidString).json")
    }

    /// Stores `text` for a document, replacing its previous entry only once the new one is complete.
    @discardableResult
    func write(_ manifest: IDERecoveryManifest, text: String) throws -> IDERecoveryManifest {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw IDESessionWriteError(url: directory, stage: .directory, underlying: error)
        }
        let body = Data(text.utf8)
        var manifest = manifest
        manifest.version = IDERecoveryManifest.currentVersion
        manifest.bodyFile = "\(manifest.documentID.uuidString)-\(UUID().uuidString).body"
        manifest.byteCount = body.count
        manifest.utf16Length = (text as NSString).length
        manifest.sha256 = Self.hash(body)
        let bodyURL = directory.appendingPathComponent(manifest.bodyFile)
        do {
            try io.writeAtomically(body, bodyURL)
        } catch {
            try? FileManager.default.removeItem(at: bodyURL)
            throw IDESessionWriteError(url: bodyURL, stage: .writing, underlying: error)
        }
        let encoded: Data
        do {
            encoded = try JSONEncoder().encode(manifest)
        } catch {
            try? FileManager.default.removeItem(at: bodyURL)
            throw IDESessionWriteError(url: manifestURL(for: manifest.documentID), stage: .encoding, underlying: error)
        }
        do {
            try io.writeAtomically(encoded, manifestURL(for: manifest.documentID))
        } catch {
            // The previous manifest still names the previous body, which is still there.
            try? FileManager.default.removeItem(at: bodyURL)
            throw IDESessionWriteError(url: manifestURL(for: manifest.documentID), stage: .writing, underlying: error)
        }
        removeBodies(of: manifest.documentID, except: manifest.bodyFile)
        return manifest
    }

    /// Every usable entry, oldest first. Bodies no manifest names are deleted, except those of a
    /// document whose manifest could not be used: an unreadable or newer manifest cannot say which
    /// body is its own, so every body of that document is kept (audit CE-23).
    func load() -> IDERecoveryLoadResult {
        var result = IDERecoveryLoadResult()
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        var referenced = Set<String>()
        var protectedPrefixes = Set<String>()
        var keepsEveryStrayBody = false
        for name in names where name.hasSuffix(".json") {
            let url = directory.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: url),
                  let manifest = try? JSONDecoder().decode(IDERecoveryManifest.self, from: data),
                  manifest.version <= IDERecoveryManifest.currentVersion else {
                result.invalid.append(name)
                if let id = Self.documentID(ofManifestNamed: name) {
                    protectedPrefixes.insert("\(id.uuidString)-")
                } else {
                    keepsEveryStrayBody = true
                }
                continue
            }
            referenced.insert(manifest.bodyFile)
            let bodyURL = directory.appendingPathComponent(manifest.bodyFile)
            guard let body = try? Data(contentsOf: bodyURL),
                  body.count == manifest.byteCount,
                  Self.hash(body) == manifest.sha256,
                  let text = String(data: body, encoding: .utf8) else {
                result.invalid.append(name)
                protectedPrefixes.insert("\(manifest.documentID.uuidString)-")
                continue
            }
            result.documents.append(IDERecoveredDocument(manifest: manifest, text: text))
        }
        result.invalid.sort()
        for name in names where name.hasSuffix(".body") && !referenced.contains(name) && !keepsEveryStrayBody
            && !protectedPrefixes.contains(where: { name.hasPrefix($0) }) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
        for name in names where name.hasPrefix(".") && name.hasSuffix(".tmp") {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
        result.documents.sort { $0.manifest.savedAt < $1.manifest.savedAt }
        return result
    }

    /// The documents that have a manifest, read or not.
    func documentIDs() -> Set<UUID> {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return Set(names.compactMap { name in
            name.hasSuffix(".json") ? UUID(uuidString: String(name.dropLast(5))) : nil
        })
    }

    /// Drops a document's entry: the manifest first, so a failure part way leaves either the whole
    /// entry or a body that the next read removes.
    func remove(documentID: UUID) throws {
        let manifest = manifestURL(for: documentID)
        if FileManager.default.fileExists(atPath: manifest.path) {
            do {
                try FileManager.default.removeItem(at: manifest)
            } catch {
                throw IDESessionWriteError(url: manifest, stage: .writing, underlying: error)
            }
        }
        removeBodies(of: documentID, except: nil)
    }

    /// Moves entries `load()` could not use (manifest file names from `IDERecoveryLoadResult.invalid`)
    /// with every body of their documents into `Recovery/Unreadable/<folder>-<date>/`, where no
    /// window reads, writes or removes anything. Left where they were, a later copy of the same
    /// document would replace the manifest and remove the bodies. Returns the folder, or nil when
    /// nothing was moved. What cannot be moved stays where it is.
    @discardableResult
    func quarantine(_ manifestNames: [String], now: Date = Date()) -> URL? {
        guard !manifestNames.isEmpty else { return nil }
        let fileManager = FileManager.default
        let names = (try? fileManager.contentsOfDirectory(atPath: directory.path)) ?? []
        var moving = Set<String>()
        for manifestName in manifestNames where names.contains(manifestName) {
            moving.insert(manifestName)
            if let id = Self.documentID(ofManifestNamed: manifestName) {
                let prefix = "\(id.uuidString)-"
                moving.formUnion(names.filter { $0.hasPrefix(prefix) && $0.hasSuffix(".body") })
            }
        }
        guard !moving.isEmpty else { return nil }
        let stamp = ISO8601DateFormatter.string(from: now, timeZone: .current, formatOptions: [.withFullDate, .withTime])
        let target = Self.unreadableRoot(besides: directory)
            .appendingPathComponent("\(directory.lastPathComponent)-\(stamp)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        do {
            try fileManager.createDirectory(at: target, withIntermediateDirectories: true)
        } catch {
            return nil
        }
        var moved = 0
        for name in moving.sorted() {
            do {
                try fileManager.moveItem(at: directory.appendingPathComponent(name), to: target.appendingPathComponent(name))
                moved += 1
            } catch {
                Logger(subsystem: "com.umbra.editor", category: "recovery")
                    .error("Could not move unreadable recovery file \(name): \(error.localizedDescription)")
            }
        }
        if moved == 0 {
            try? fileManager.removeItem(at: target)
            return nil
        }
        return target
    }

    /// Where `quarantine` puts entries: next to the window folders, under a name no window id has.
    static func unreadableRoot(besides windowDirectory: URL) -> URL {
        windowDirectory.deletingLastPathComponent().appendingPathComponent("Unreadable", isDirectory: true)
    }

    /// Drops the entries of `documentIDs`, then the folder if nothing else is left in it. For
    /// entries copied elsewhere: anything else in the folder (an entry that was not applied) stays.
    func remove(documentIDs: Set<UUID>) throws {
        for id in documentIDs.sorted(by: { $0.uuidString < $1.uuidString }) {
            try remove(documentID: id)
        }
        let rest = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        if rest.allSatisfy({ $0.hasPrefix(".") }) {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    /// Drops the folder. Only for edits the user chose to discard, or entries already copied elsewhere.
    func removeAll() throws {
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        do {
            try FileManager.default.removeItem(at: directory)
        } catch {
            throw IDESessionWriteError(url: directory, stage: .writing, underlying: error)
        }
    }

    private func removeBodies(of documentID: UUID, except kept: String?) {
        let prefix = "\(documentID.uuidString)-"
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name.hasPrefix(prefix) && name.hasSuffix(".body") && name != kept {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    /// The document a manifest file is named after (`<uuid>.json`), or nil for any other name.
    static func documentID(ofManifestNamed name: String) -> UUID? {
        guard name.hasSuffix(".json") else { return nil }
        return UUID(uuidString: String(name.dropLast(5)))
    }

    static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
