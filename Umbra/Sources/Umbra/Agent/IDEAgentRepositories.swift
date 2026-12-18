import AgentKit
import Foundation
import Synchronization

/// Additional folders are addressed by stable names. Never recycle a name: a checkpoint
/// recorded before revocation must not restore a file into a later, unrelated grant.
struct IDEAgentRepository: Codable, Hashable, Sendable, Identifiable {
    enum Access: String, Codable, Sendable {
        case read, edit, revoked
    }

    let id: String
    let path: String
    let device: UInt64
    let inode: UInt64
    var access: Access
    var bookmark: Data?

    var prefix: String { "@repos/\(id)" }
    var root: URL { URL(fileURLWithPath: path, isDirectory: true) }

    static func identity(_ url: URL) throws -> (UInt64, UInt64) {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              let device = attributes[.systemNumber] as? NSNumber,
              let inode = attributes[.systemFileNumber] as? NSNumber else {
            throw AgentWorkspaceError.notADirectory(url.path)
        }
        return (device.uint64Value, inode.uint64Value)
    }

    static func make(_ url: URL, primary: URL, existing: [Self]) throws -> Self {
        let root = url.standardizedFileURL.resolvingSymlinksInPath()
        let main = primary.standardizedFileURL.resolvingSymlinksInPath()
        let (device, inode) = try identity(root)
        let otherRoots = [main] + existing.filter { $0.access != .revoked }.map(\.root)
        guard main.path != "/", root.path != "/", !otherRoots.contains(where: {
            let a = $0.path.lowercased() + "/"
            let b = root.path.lowercased() + "/"
            return a.hasPrefix(b) || b.hasPrefix(a)
        }) else { throw ToolError("Choose a folder that does not overlap another root in this thread.") }
        guard !FileManager.default.fileExists(atPath: main.appendingPathComponent("@repos").path) else {
            throw ToolError("The primary folder already contains @repos, which is reserved for linked folders.")
        }
        let slug = root.lastPathComponent.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: "-")
        let base = slug.isEmpty ? "repo" : String(slug.prefix(40))
        var name = base
        var suffix = 2
        while existing.contains(where: { $0.id == name }) {
            name = "\(base)-\(suffix)"
            suffix += 1
        }
        return Self(id: name, path: root.path, device: device, inode: inode, access: .read,
                    bookmark: try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil))
    }

    func validate() throws {
        guard access != .revoked, root.resolvingSymlinksInPath().path == path,
              let identity = try? Self.identity(root), identity == (device, inode) else {
            throw ToolError("\(prefix) is unavailable or has changed. Remove it and choose the folder again.")
        }
    }

    func beginAccess() -> IDESecurityScopedAccess {
        let grant = IDESecurityScopedAccess()
        var stale = false
        if let bookmark, let url = try? URL(resolvingBookmarkData: bookmark,
                                             options: [.withSecurityScope, .withoutUI, .withoutMounting],
                                             relativeTo: nil, bookmarkDataIsStale: &stale),
           url.resolvingSymlinksInPath().path == path {
            grant.begin(url)
        } else {
            grant.begin(root)
        }
        return grant
    }
}

/// Immutable for a turn. Closing the thread or changing access also invalidates old
/// workspaces retained by a session, including its checkpoint writer.
final class IDEAgentRepositoryScope: Sendable {
    let repositories: [IDEAgentRepository]
    private let valid = Mutex(true)

    init(_ repositories: [IDEAgentRepository]) { self.repositories = repositories }

    func invalidate() { valid.withLock { $0 = false } }

    var active: [IDEAgentRepository] { repositories.filter { $0.access != .revoked } }

    func validate(primary: URL) throws {
        let main = primary.standardizedFileURL.resolvingSymlinksInPath()
        _ = try IDEAgentRepository.identity(main)
        var paths = [main.path.lowercased() + "/"]
        guard main.path != "/", !FileManager.default.fileExists(atPath: main.appendingPathComponent("@repos").path) else {
            throw ToolError("The primary folder cannot use the linked folder namespace.")
        }
        for repo in active {
            try repo.validate()
            let candidate = repo.path.lowercased() + "/"
            guard !paths.contains(where: { $0.hasPrefix(candidate) || candidate.hasPrefix($0) }) else {
                throw ToolError("Linked folders cannot overlap. Remove the overlapping folder.")
            }
            paths.append(candidate)
        }
    }

    var instructions: String {
        let roots = active.map { "\($0.prefix)/ (\($0.access == .edit ? "read and edit" : "read only"))" }
        return """

        This is a file-only thread. Use relative paths for the primary project. Additional roots:
        \(roots.joined(separator: "\n"))
        Keep the @repos/name/ prefix in every tool call and citation for an additional root.
        Never use absolute paths or .. components. Commands and external tools are unavailable.
        """
    }

    func route(_ path: String, writing: Bool = false) throws -> (repository: IDEAgentRepository?, path: String) {
        guard valid.withLock({ $0 }), !path.hasPrefix("/"), !path.contains("\0"),
              !path.split(separator: "/").contains("..") else { throw AgentWorkspaceError.outsideProject(path) }
        let parts = path.split(separator: "/").filter { $0 != "." }
        guard parts.first == "@repos" else { return (nil, path) }
        guard parts.count >= 2, let repo = active.first(where: { $0.id == parts[1] }) else {
            throw AgentWorkspaceError.outsideProject(path)
        }
        try repo.validate()
        if writing && repo.access != .edit { throw AgentWorkspaceError.readOnly }
        let relative = parts.dropFirst(2).joined(separator: "/")
        // PathJail resolves existing ancestors. Also block dangling links before creating files.
        var candidate = repo.root
        for component in parts.dropFirst(2) {
            candidate.appendPathComponent(String(component))
            if (try? FileManager.default.destinationOfSymbolicLink(atPath: candidate.path)) != nil {
                throw AgentWorkspaceError.outsideProject(path)
            }
        }
        let jail = PathJail(root: repo.root)
        let url = try jail.resolve(relative)
        guard jail.relativePath(of: url) == relative else { throw AgentWorkspaceError.outsideProject(path) }
        return (repo, relative)
    }

    func file(_ path: String, primary: URL) throws -> (root: URL, path: String) {
        let target = try route(path)
        return (target.repository?.root ?? primary, target.path)
    }
}
