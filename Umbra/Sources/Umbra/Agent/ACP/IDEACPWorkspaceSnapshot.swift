import AgentKit
import Darwin
import Foundation
import os

/// Texts under a workspace before an ACP turn. External agents write files themselves and often
/// emit no `fs/write_text_file` and no diff, so the diff card is filled by comparing this snapshot
/// with the tree after the turn. The walk is capped and skips dependency and build directories.
struct IDEACPWorkspaceSnapshot: Sendable {
    static let maxFileBytes = 256 * 1_024
    static let maxFiles = 4_000
    static let maxTextBytes = 32 * 1_024 * 1_024
    static let skippedDirectories: Set<String> = [
        ".git", "node_modules", ".build", "DerivedData", ".swiftpm", "build"
    ]

    var texts: [String: String]
    /// Includes files whose contents could not be read for a text diff.
    var paths: Set<String>
    /// True when the walk stopped at `maxFiles`. Deletions are ignored in that case: a file the
    /// second walk did not reach must not look deleted.
    var hitCap: Bool
    struct FileIdentity: Hashable, Sendable {
        let device: dev_t
        let inode: ino_t
        let birthSeconds: Int
        let birthNanoseconds: Int
    }
    var identities: [String: FileIdentity] = [:]
    var isLimited: Bool { hitCap || paths.count > texts.count }

    static func capture(root: URL) -> Self {
        let root = root.resolvingSymlinksInPath()
        let rootPath = root.path
        let enumerationFailed = OSAllocatedUnfairLock(initialState: false)
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsPackageDescendants],
            errorHandler: { _, _ in
                enumerationFailed.withLock { $0 = true }
                return true
            }
        ) else { return Self(texts: [:], paths: [], hitCap: true) }

        var texts: [String: String] = [:]
        var paths = Set<String>()
        var hitCap = false
        var textBytes = 0
        var identities: [String: FileIdentity] = [:]
        while let item = enumerator.nextObject() as? URL {
            let values = try? item.resourceValues(forKeys: [.isDirectoryKey])
            if values?.isDirectory == true {
                if skippedDirectories.contains(item.lastPathComponent) { enumerator.skipDescendants() }
                continue
            }
            if Task.isCancelled || paths.count >= maxFiles {
                hitCap = true
                break
            }
            let resolved = item.resolvingSymlinksInPath()
            let path = resolved.path
            guard path.hasPrefix(rootPath + "/") else { continue }
            let relative = String(path.dropFirst(rootPath.count + 1))
            paths.insert(relative)
            let limit = min(maxFileBytes, maxTextBytes - textBytes)
            guard let file = readText(at: path, maximumBytes: limit) else { continue }
            texts[relative] = file.text
            textBytes += file.byteCount
            identities[relative] = file.identity
        }
        return Self(
            texts: texts,
            paths: paths,
            hitCap: hitCap || enumerationFailed.withLock { $0 },
            identities: identities)
    }

    private struct ReadText {
        var text: String
        var byteCount: Int
        var identity: FileIdentity?
    }

    private static func readText(at path: String, maximumBytes: Int) -> ReadText? {
        // Nonblocking open keeps generated pipes and sockets from stalling the workspace scan.
        let descriptor = Darwin.open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW)
        guard descriptor >= 0 else {
            return nil
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var attributes = stat()
        guard fstat(descriptor, &attributes) == 0, attributes.st_mode & S_IFMT == S_IFREG,
              attributes.st_size <= maximumBytes else { return nil }
        let data: Data
        do { data = try handle.read(upToCount: maximumBytes + 1) ?? Data() } catch { return nil }
        guard data.count <= maximumBytes, let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        let identity = attributes.st_nlink == 1
            ? FileIdentity(device: attributes.st_dev, inode: attributes.st_ino, birthSeconds: attributes.st_birthtimespec.tv_sec,
                           birthNanoseconds: attributes.st_birthtimespec.tv_nsec)
            : nil
        return ReadText(text: text, byteCount: data.count, identity: identity)
    }

    func changes(since before: Self, reported: [String: ACPClientSession.ReportedFileEdit] = [:]) -> [IDEAgentFileChange] {
        var changes = Set(texts.keys).union(before.texts.keys).sorted().compactMap { path -> IDEAgentFileChange? in
            let original = before.texts[path]
            let current = texts[path]
            guard original != current else {
                return nil
            }
            // Missing text is not proof that a file was created or deleted.
            if original == nil, before.hitCap || before.paths.contains(path) {
                return nil
            }
            if current == nil, hitCap || paths.contains(path) {
                return nil
            }
            let report = reported[path]
            let verified = current != nil && report?.original == original && report?.written == current
            return IDEAgentFileChange(path: path, original: original, observedHash: current.map(CheckpointLog.hash),
                                      inferredFromDisk: !verified, isDeletion: current == nil)
        }
        let additions = Dictionary(grouping: changes.indices.filter { changes[$0].isCreation }) { texts[changes[$0].path] ?? "" }
        let deletions = Dictionary(grouping: changes.filter(\.isDeletion)) { $0.original ?? "" }
        let deletedIdentities = Dictionary(
            grouping: changes.filter { $0.isDeletion && before.identities[$0.path] != nil }
        ) { before.identities[$0.path] }
        for index in changes.indices where changes[index].isCreation {
            guard let identity = identities[changes[index].path], let sources = deletedIdentities[identity], sources.count == 1 else { continue }
            changes[index].renamedFrom = sources.first?.path
        }
        for (text, destinations) in additions where !text.isEmpty && destinations.count == 1 {
            guard let sources = deletions[text], sources.count == 1, let destination = destinations.first,
                  changes[destination].renamedFrom == nil else { continue }
            changes[destination].possibleRenameFrom = sources.first?.path
        }
        return changes
    }

    @discardableResult
    static func record(
        before: Self, after: Self,
        run: RunID, checkpoints: CheckpointLog,
        reported: [String: ACPClientSession.ReportedFileEdit] = [:], excludeUnconfirmed: Bool = false
    ) async -> [IDEAgentFileChange] {
        let tracked = await Set(checkpoints.changes(in: run).filter { $0.lastWrittenHash != nil || $0.isDeletion }.map(\.path))
        let observed = after.changes(since: before, reported: reported)
        for change in observed {
            // A snapshot can see a later edit from the user or another chat. Keep the hash of
            // the confirmed agent write so Revert can detect that conflict.
            guard !tracked.contains(change.path), !excludeUnconfirmed || !change.inferredFromDisk else { continue }
            await checkpoints.willChange(run: run, path: change.path, original: change.original)
            if let written = after.texts[change.path] {
                await checkpoints.didChange(run: run, path: change.path, written: written)
            } else {
                await checkpoints.didDelete(run: run, path: change.path)
            }
        }
        return observed.filter { !tracked.contains($0.path) }
    }
}
