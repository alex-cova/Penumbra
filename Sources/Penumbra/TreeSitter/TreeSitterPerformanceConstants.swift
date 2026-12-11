import Foundation

/// Performance guardrails for tree-sitter parsing and highlighting, adapted from CodeEditSourceEditor.
enum TreeSitterPerformanceConstants {
    /// Maximum query matches per tree-sitter cursor invocation.
    nonisolated(unsafe) static var matchLimit = 256

    /// Main-thread parse abort deadline (seconds). Background parses ignore this and only stop
    /// when the parse operation is cancelled. A parser starts with this and a test sets
    /// ``TreeSitterParser/mainThreadTimeout`` on its own parser.
    static let parserTimeout: TimeInterval = 0.05

    /// UTF-16 units of inserted or deleted text above which `textDidChange` skips the
    /// synchronous incremental parse. The edit is applied to the tree (`ts_tree_edit`) and a
    /// background parse is restarted, same as an in-flight parse being invalidated.
    static let maxSyncEditLength = 1024

    /// Maximum document length for synchronous operations.
    ///
    /// Also the cutoff for ``SyntaxParsePolicy/viewport``: documents at or below this UTF-16
    /// length are parsed in full so indent/outline/`syntaxNode(at:)` work everywhere.
    static let maxSyncContentLength = 1_000_000

    /// Cap on UTF-16 units included in a viewport parse of a larger document.
    static let maxViewportParseUTF16Length = 262_144

    /// Extra viewport heights parsed above and below the visible rect in viewport mode.
    nonisolated(unsafe) static var viewportOverscanScreens: CGFloat = 2

    /// Maximum query length for synchronous highlight queries.
    nonisolated(unsafe) static var maxSyncQueryLength = 4096

    /// UTF-16 window queried and cached for highlight captures so adjacent lines share one
    /// tree-sitter query instead of each walking the tree from the root.
    nonisolated(unsafe) static var highlightQueryWindowUTF16Length = 32_768

    /// Concurrent operations `TreeSitterInternalLanguageMode.highlightQueue` runs at once. Visible
    /// lines are each highlighted on this queue while scrolling, so this many lines' capture
    /// windows can be in flight simultaneously — see ``captureWindowCacheSize``.
    nonisolated(unsafe) static var highlightQueueConcurrency = 4

    /// Number of recent capture windows `TreeSitterInternalLanguageMode` keeps cached at once.
    /// Sized above ``highlightQueueConcurrency`` so concurrent lines highlighting nearby-but-distinct
    /// windows don't evict each other's cache entry before it can be reused — a single shared slot
    /// was measured to make every concurrent line recompute its own window from scratch.
    static let captureWindowCacheSize = 6

    /// Duration before a long parse is considered noteworthy (seconds).
    /// A parser starts with this; see ``TreeSitterParser/longParseTimeout``.
    static let longParseTimeout: TimeInterval = 0.5

    static let longParseNotification = Notification.Name("Penumbra.longParseNotification")
    static let longParseFinishedNotification = Notification.Name("Penumbra.longParseFinishedNotification")
}

/// The sizes one document's tree-sitter work uses. Production keeps ``standard``; a test sets
/// smaller ones on the `tuning` of the language mode it built, so it forces a viewport parse, a
/// deferred reparse or cache eviction without a huge fixture and without touching any other test.
struct TreeSitterTuning: Sendable {
    /// ``TreeSitterPerformanceConstants/maxSyncEditLength``.
    var maxSyncEditLength = TreeSitterPerformanceConstants.maxSyncEditLength
    /// ``TreeSitterPerformanceConstants/maxSyncContentLength``.
    var maxSyncContentLength = TreeSitterPerformanceConstants.maxSyncContentLength
    /// ``TreeSitterPerformanceConstants/maxViewportParseUTF16Length``.
    var maxViewportParseUTF16Length = TreeSitterPerformanceConstants.maxViewportParseUTF16Length
    /// ``TreeSitterPerformanceConstants/captureWindowCacheSize``.
    var captureWindowCacheSize = TreeSitterPerformanceConstants.captureWindowCacheSize

    static let standard = TreeSitterTuning()
}
