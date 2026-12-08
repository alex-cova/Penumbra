import Foundation

/// A file read from GitHub, written under the cache so an editor tab can show it. The
/// `github-blobs` component is what makes `JavaAttachedSources.isInCache` keep the tab read-only
/// and away from analysis.
///
/// `<cache>/github-blobs/<owner>/<repository>/<commit>/<path>`
enum IDEGitHubBlobFiles {
    static var defaultCacheRoot: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
            .appendingPathComponent("com.umbra.editor", isDirectory: true)
            .appendingPathComponent("github-blobs", isDirectory: true)
    }

    /// Nil when the commit or a path component is not safe to use as a file name.
    static func write(
        _ data: Data, remote: GitHubRemote, commit: String, path: [String], cacheRoot: URL = defaultCacheRoot
    ) -> URL? {
        guard (40...64).contains(commit.count), commit.allSatisfy(\.isHexDigit), !path.isEmpty,
              path.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("/") && !$0.contains("\0") })
        else { return nil }
        var url = cacheRoot
        for component in [remote.owner, remote.repository, commit] + path { url.appendPathComponent(component) }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }
}
