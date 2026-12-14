import Foundation
import os
import Penumbra

/// Queries read from a folder the host names, in place of the bundled ones.
/// See ``BundledLanguages/setQueryOverrides(directory:onProblem:)``.
enum QueryOverrides {
    private struct State {
        var directory: URL?
        var onProblem: (@Sendable (String) -> Void)?
    }

    /// Query files larger than this are refused rather than read.
    static let maximumFileSize = 1024 * 1024

    private static let state = OSAllocatedUnfairLock(initialState: State())

    static func set(directory: URL?, onProblem: (@Sendable (String) -> Void)?) {
        state.withLock { $0 = State(directory: directory, onProblem: onProblem) }
    }

    /// `language` with this identifier's override files applied, each on its own so that one broken
    /// file does not discard the other.
    static func apply(to language: TreeSitterLanguage, identifier: String) -> TreeSitterLanguage {
        let current = state.withLock { $0 }
        guard let folder = current.directory?.appendingPathComponent(identifier, isDirectory: true) else {
            return language
        }
        var result = language
        for name in ["highlights.scm", "injections.scm"] {
            let file = folder.appendingPathComponent(name).resolvingSymlinksInPath()
            guard FileManager.default.fileExists(atPath: file.path) else { continue }
            do {
                let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                guard size <= maximumFileSize else {
                    current.onProblem?("\(identifier)/\(name): file is too large")
                    continue
                }
                let query = TreeSitterLanguage.Query(string: try String(contentsOf: file, encoding: .utf8))
                result = name == "highlights.scm"
                    ? try result.replacingQueries(highlights: query)
                    : try result.replacingQueries(injections: query)
            } catch {
                current.onProblem?("\(identifier)/\(name): \(error)")
            }
        }
        return result
    }
}
