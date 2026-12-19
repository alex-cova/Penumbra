import Foundation

/// How the history list asks git for more commits.
///
/// An ordered `git log` (`--date-order`, which the graph needs so children come before parents) cannot
/// start until git has walked all of history, so a page costs one full walk whatever its size or how
/// deep it starts (measured: ~240 ms for 100,000 commits without a commit-graph file, at any depth).
/// Pages of a fixed size would therefore pay that walk once per 300 commits; instead each request asks
/// for three times what is already loaded, so the list quadruples per walk.
public enum GitHistoryPaging {
    public static let firstPageSize = 300
    /// What one request asks for at most, so a single page's parse and layout stay bounded.
    public static let maximumPageSize = 25_000

    /// How many commits to ask for next, when `loaded` are already in the list.
    public static func nextPageSize(loaded: Int) -> Int {
        guard loaded > 0 else { return firstPageSize }
        return min(maximumPageSize, max(firstPageSize, loaded * 3))
    }

    /// A page shorter than it was asked to be means history ended.
    public static func isComplete(received: Int, requested: Int) -> Bool {
        received < requested
    }
}
