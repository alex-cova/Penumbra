import Foundation
import CryptoKit

/// Resolves where index shards live on disk: `~/Library/Caches/<bundleID>/JavaIndex/v<formatVersion>/`,
/// with JDK and JAR shards shared across every project (like IntelliJ's shared indexes) and one
/// subdirectory per project root for source-file stamps.
public struct JavaIndexPaths: Sendable {
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    /// The default location, versioned by ``JavaIndexShardWriter/formatVersion`` so a format change
    /// starts from an empty cache instead of trying (and failing) to read stale shards.
    public static func `default`(bundleIdentifier: String = Bundle.main.bundleIdentifier ?? "com.penumbra.umbra") -> JavaIndexPaths {
        let base = (try? FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        let root = base
            .appendingPathComponent(bundleIdentifier)
            .appendingPathComponent("JavaIndex")
            .appendingPathComponent("v\(JavaIndexShardWriter.formatVersion)")
        return JavaIndexPaths(root: root)
    }

    public func jdkShard(_ installation: JDKInstallation, kind: String) -> URL {
        root.appendingPathComponent("jdk-\(sha256(installation.cacheKey))-\(kind).idx")
    }

    public func jarShard(_ jarURL: URL) -> URL {
        root.appendingPathComponent("jar-\(sha256(jarURL.path)).idx")
    }

    public func projectDirectory(rootHash: String) -> URL {
        root.appendingPathComponent("projects").appendingPathComponent(rootHash)
    }

    /// The shard for a project's `.java` source tree (a ``SourceRoot`` rooted at `directory`).
    public func projectSourcesShard(for directory: URL) -> URL {
        projectDirectory(rootHash: sha256(directory.path)).appendingPathComponent("sources.idx")
    }

    /// The identifier index (`refs.idx`) beside a source root's `sources.idx`.
    public func projectNameIndexShard(for directory: URL) -> URL {
        projectDirectory(rootHash: sha256(directory.path)).appendingPathComponent("refs.idx")
    }

    /// The identifier-role index (`roles.idx`) beside a source root's `sources.idx`.
    public func projectRoleIndexShard(for directory: URL) -> URL {
        projectDirectory(rootHash: sha256(directory.path)).appendingPathComponent("roles.idx")
    }

    /// The resolved-reference graph (`xrefs.idx`) beside a source root's `sources.idx`.
    public func projectReferenceGraphShard(for directory: URL) -> URL {
        projectDirectory(rootHash: sha256(directory.path)).appendingPathComponent("xrefs.idx")
    }

    /// Removes the index folders of older format versions beside this one (`JavaIndex/v3` when this is `JavaIndex/v5`).
    /// A format change gives the new version an empty folder and nothing reads the old one again, so it would sit in the
    /// Caches folder for good; every file in it is derived and rebuilt on demand. The host calls this once at startup:
    /// it is never done as a side effect of resolving paths.
    ///
    /// Only a sibling named exactly `v<number>` below that is smaller than this version's, and only when this root is itself
    /// `JavaIndex/v<number>` (a root somebody chose elsewhere is left alone). Returns the names it removed.
    @discardableResult
    public func removeObsoleteVersions() -> [String] {
        let parent = root.deletingLastPathComponent()
        guard parent.lastPathComponent == "JavaIndex", let current = Self.version(of: root.lastPathComponent),
              let siblings = try? FileManager.default.contentsOfDirectory(atPath: parent.path) else { return [] }
        var removed: [String] = []
        for name in siblings.sorted() {
            guard let version = Self.version(of: name), version < current else { continue }
            if (try? FileManager.default.removeItem(at: parent.appendingPathComponent(name, isDirectory: true))) != nil {
                removed.append(name)
            }
        }
        return removed
    }

    private static func version(of name: String) -> Int? {
        guard name.hasPrefix("v"), name.count > 1, name.dropFirst().allSatisfy(\.isNumber) else { return nil }
        return Int(name.dropFirst())
    }

    public func ensureDirectoryExists() {
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    private func sha256(_ string: String) -> String {
        let digest = SHA256.hash(data: Data(string.utf8))
        // Lower-case hex, the same text `String(format: "%02x", $0)` per byte gave (it names the shard
        // files, so it must not change), without 32 `String(format:)` calls: completion names every
        // dependency jar's shard on every request (5 ms for 93 jars, about 18 ms for 337).
        var hex: [UInt8] = []
        hex.reserveCapacity(64)
        for byte in digest {
            hex.append(Self.hexDigits[Int(byte >> 4)])
            hex.append(Self.hexDigits[Int(byte & 0x0F)])
        }
        return String(decoding: hex, as: UTF8.self)
    }

    private static let hexDigits = Array("0123456789abcdef".utf8)
}
