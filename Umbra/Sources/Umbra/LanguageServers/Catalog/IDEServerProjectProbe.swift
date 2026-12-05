import Foundation

/// Decides, from a bounded look at the folder, whether a catalog server is worth starting. It never walks
/// the whole tree: markers are looked for at the root and in its direct children (a monorepo), source
/// files down to three levels, and both stop at fixed entry counts, so opening a huge folder costs the
/// same as opening a small one.
enum IDEServerProjectProbe {
    /// Directory listings shared by every server probed in one pass. Opening a folder used to
    /// walk it once per server, on the main thread; one pass off the main actor fills this and
    /// the rest read it.
    final class Listings: @unchecked Sendable {
        private let lock = NSLock()
        private var names: [String: [String]] = [:]
        private var directories: [String: Bool] = [:]

        func names(atPath path: String, fileManager: FileManager) -> [String]? {
            lock.lock()
            if let cached = names[path] {
                lock.unlock()
                return cached
            }
            lock.unlock()
            let listed = try? fileManager.contentsOfDirectory(atPath: path)
            lock.lock()
            defer { lock.unlock() }
            if let listed, names[path] == nil { names[path] = listed }
            return names[path] ?? listed
        }

        func isDirectory(_ path: String, fileManager: FileManager) -> Bool {
            lock.lock()
            if let cached = directories[path] {
                lock.unlock()
                return cached
            }
            lock.unlock()
            var isDirectory: ObjCBool = false
            let exists = fileManager.fileExists(atPath: path, isDirectory: &isDirectory)
            let value = exists && isDirectory.boolValue
            lock.lock()
            defer { lock.unlock() }
            if directories[path] == nil { directories[path] = value }
            return directories[path] ?? value
        }
    }

    @TaskLocal static var listings: Listings?

    static let maxMarkerEntries = 400
    static let maxSourceEntries = 1_500
    static let maxSourceDepth = 3
    private static let skipped: Set<String> = [
        "node_modules", ".git", ".build", "target", "build", "dist", "vendor", "Pods", ".gradle", ".venv", "venv",
    ]

    static func isRelevant(_ spec: IDELanguageServerSpec, root: URL, fileManager: FileManager = .default) -> Bool {
        switch spec.relevance {
        case .markerOrSources:
            return hasMarker(spec, root: root, fileManager: fileManager) || hasSource(spec, root: root, fileManager: fileManager)
        case .markerAndSources:
            return hasMarker(spec, root: root, fileManager: fileManager) && hasSource(spec, root: root, fileManager: fileManager)
        case .sources:
            return hasSource(spec, root: root, fileManager: fileManager)
        }
    }

    static func matches(marker: String, name: String) -> Bool {
        marker.hasPrefix("*") ? name.hasSuffix(marker.dropFirst()) : name == marker
    }

    static func hasMarker(_ spec: IDELanguageServerSpec, root: URL, fileManager: FileManager = .default) -> Bool {
        var visited = 0
        var queue: [(URL, Int)] = [(root, 0)]
        while !queue.isEmpty {
            let (directory, depth) = queue.removeFirst()
            guard let names = directoryNames(directory, fileManager: fileManager) else { continue }
            for name in names {
                visited += 1
                if visited > maxMarkerEntries { return false }
                if spec.projectMarkers.contains(where: { matches(marker: $0, name: name) }) { return true }
                if depth == 0, !skipped.contains(name), !name.hasPrefix(".") {
                    let child = directory.appendingPathComponent(name)
                    if isDirectory(child, fileManager: fileManager) {
                        queue.append((child, 1))
                    }
                }
            }
        }
        return false
    }

    static func hasSource(_ spec: IDELanguageServerSpec, root: URL, fileManager: FileManager = .default) -> Bool {
        guard !spec.sourceExtensions.isEmpty else { return false }
        let extensions = Set(spec.sourceExtensions)
        var visited = 0
        var queue: [(URL, Int)] = [(root, 0)]
        while !queue.isEmpty {
            let (directory, depth) = queue.removeFirst()
            guard let names = directoryNames(directory, fileManager: fileManager) else { continue }
            for name in names {
                visited += 1
                if visited > maxSourceEntries { return false }
                if extensions.contains((name as NSString).pathExtension.lowercased()) { return true }
                if depth < maxSourceDepth, !skipped.contains(name), !name.hasPrefix(".") {
                    let child = directory.appendingPathComponent(name)
                    if isDirectory(child, fileManager: fileManager) {
                        queue.append((child, depth + 1))
                    }
                }
            }
        }
        return false
    }

    private static func directoryNames(_ directory: URL, fileManager: FileManager) -> [String]? {
        if let listings {
            return listings.names(atPath: directory.path, fileManager: fileManager)
        }
        return try? fileManager.contentsOfDirectory(atPath: directory.path)
    }

    private static func isDirectory(_ url: URL, fileManager: FileManager) -> Bool {
        if let listings {
            return listings.isDirectory(url.path, fileManager: fileManager)
        }
        var isDirectory: ObjCBool = false
        return fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }
}
