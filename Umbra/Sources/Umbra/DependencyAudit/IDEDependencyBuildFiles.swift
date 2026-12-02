import Foundation

/// Reads the build files under a project folder that `IDEDependencyVersionEditor` knows how to change.
enum IDEDependencyBuildFiles {
    /// Folders that hold build output or tools, never a project's own build files.
    private static let skippedFolders: Set<String> = [
        ".git", ".gradle", ".idea", ".build", "build", "target", "out", "node_modules", "Pods", ".svn", ".hg"
    ]
    private static let maximumFiles = 400
    private static let maximumBytes = 1_000_000

    static func isBuildFile(named name: String) -> Bool {
        name == "pom.xml" || name == "gradle.properties" || name.hasSuffix(".gradle") || name.hasSuffix(".gradle.kts")
            || name.hasSuffix(".versions.toml")
    }

    /// The files as they are on disk, in path order. Callers put an open buffer's text over a file's.
    static func read(under root: URL) -> [IDEDependencyBuildFile] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey]
        guard let walker = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: keys, options: [.skipsPackageDescendants]
        ) else { return [] }
        var files: [IDEDependencyBuildFile] = []
        for case let url as URL in walker {
            let values = try? url.resourceValues(forKeys: Set(keys))
            if values?.isDirectory == true {
                if skippedFolders.contains(url.lastPathComponent) { walker.skipDescendants() }
                continue
            }
            guard isBuildFile(named: url.lastPathComponent), (values?.fileSize ?? 0) <= maximumBytes,
                  let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            files.append(IDEDependencyBuildFile(url: url.standardizedFileURL, text: text))
            if files.count >= maximumFiles { break }
        }
        return files.sorted { $0.url.path < $1.url.path }
    }
}
