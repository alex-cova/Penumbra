import Foundation
import Penumbra

/// Thread-safe resolver for every ``TreeSitterLanguage`` shipped in ``PenumbraLanguages``.
///
/// Identifiers follow ``LanguageIdentifier`` (`"javascript"`, `"shell"`, `"xml"`, …). Callers
/// that already have an app-specific language enum can map to these strings and use this type
/// instead of re-implementing the grammar switch.
public enum BundledLanguages {
    private static let cache = TreeSitterLanguageCache<String>()
    private static let tsxCache = TreeSitterLanguageCache<String>()

    /// Lets files in `directory` replace the queries of bundled grammars:
    /// `<directory>/<identifier>/highlights.scm` and `injections.scm`. A file that does not compile
    /// is ignored, the bundled query is used, and `onProblem` is told (on the thread that asked for
    /// the grammar). Pass `nil` to go back to the bundled queries only.
    ///
    /// Grammars are prepared once and cached, so call this before the first document is opened.
    public static func setQueryOverrides(directory: URL?, onProblem: (@Sendable (String) -> Void)? = nil) {
        QueryOverrides.set(directory: directory, onProblem: onProblem)
        cache.reset()
        tsxCache.reset()
    }

    /// Returns a prepared language for `identifier`, or `nil` when no bundled grammar exists.
    public static func language(forIdentifier identifier: String?) -> TreeSitterLanguage? {
        guard let identifier else { return nil }
        return cache.language(for: identifier) {
            TreeSitterLanguage.bundled(forIdentifier: identifier)
        }
    }

    /// The grammar a `.tsx` or `.jsx` file highlights with. Not registered under the identifier
    /// `"tsx"`: that identifier stays grammar-less, and the file's own identifier stays
    /// `typescript` or `javascript`.
    public static func tsxHighlighting() -> TreeSitterLanguage? {
        tsxCache.language(for: "tsx") { QueryOverrides.apply(to: .tsx, identifier: "tsx") }
    }

    /// Clears the cache. Useful in tests that want to measure prepare cost again.
    public static func resetCacheForTesting() {
        cache.reset()
        tsxCache.reset()
    }
}
