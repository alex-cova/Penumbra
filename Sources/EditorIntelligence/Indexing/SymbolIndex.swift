import Foundation

/// Actor-isolated symbol database that is updated a document at a time.
///
/// A document's symbols are one array: every parse makes new `Symbol`s, so replacing the array is
/// the whole update and a closed document is gone at once. Lookups read all the names. They run on
/// the debounced completion path and for a click, never per keystroke, and comparing every name of
/// the open buffers costs less than keeping a second structure in step with each edit did.
public actor SymbolIndex {
    private var symbolsByDocument: [DocumentID: [Symbol]] = [:]

    public init() {}

    /// Replace the symbols for a single document.
    public func index(_ symbols: [Symbol], for documentID: DocumentID) {
        symbolsByDocument[documentID] = symbols
    }

    /// Remove all symbols associated with a document.
    public func remove(documentID: DocumentID) {
        symbolsByDocument[documentID] = nil
    }

    /// Find symbols whose name begins with the given prefix, shortest names first, then by name.
    ///
    /// `include` runs before `limit`, so filtered-out symbols never use up the cap.
    public func search(
        prefix: String,
        limit: Int? = nil,
        where include: @Sendable (Symbol) -> Bool = { _ in true }
    ) -> [Symbol] {
        EditorPerformanceTrace.shared.measure(.indexQuery) {
            namesStarting(with: prefix, limit: limit, where: include)
        }
    }

    private func namesStarting(
        with prefix: String, limit: Int?, where include: (Symbol) -> Bool
    ) -> [Symbol] {
        let limit = limit ?? .max
        guard limit > 0 else { return [] }
        // Grouped by length, so a limited search sorts only the lengths that make it in.
        var byLength: [Int: [Symbol]] = [:]
        for symbols in symbolsByDocument.values {
            for symbol in symbols where symbol.name.hasPrefix(prefix) && include(symbol) {
                byLength[symbol.name.count, default: []].append(symbol)
            }
        }
        var result: [Symbol] = []
        for length in byLength.keys.sorted() {
            let symbols = (byLength[length] ?? []).sorted { $0.name < $1.name }
            result.append(contentsOf: symbols.prefix(limit - result.count))
            if result.count == limit { break }
        }
        return result
    }

    /// Find symbols the ranker could accept for `query`: prefix, camel-hump (`gN` → `getName`)
    /// and later-word-start (`Name` → `getName`) matches, which a literal-prefix walk cannot serve.
    ///
    /// Every name goes through the same cheap `couldMatch` gate the ranker's exact match refines.
    /// Results come out tier-ordered (then by name, for determinism), so `limit` keeps what the
    /// ranker would prefer instead of whichever the dictionary happened to visit first. Providers
    /// call this on the debounced completion path, never per keystroke.
    public func search(
        matching query: String,
        limit: Int? = nil,
        where include: @Sendable (Symbol) -> Bool = { _ in true }
    ) -> [Symbol] {
        EditorPerformanceTrace.shared.measure(.indexQuery) {
            if query.isEmpty {
                return namesStarting(with: "", limit: limit, where: include)
            }
            let limit = max(0, limit ?? .max)
            var matched: [CompletionMatcher.Tier: [Symbol]] = [:]
            for symbols in symbolsByDocument.values {
                for symbol in symbols where include(symbol) {
                    guard CompletionMatcher.couldMatch(query, symbol.name),
                          let tier = CompletionMatcher.tier(query, in: symbol.name) else { continue }
                    matched[tier, default: []].append(symbol)
                }
            }
            var result: [Symbol] = []
            for tier in matched.keys.sorted(by: >) where result.count < limit {
                let symbols = (matched[tier] ?? []).sorted(by: Self.isOrderedByName)
                result.append(contentsOf: symbols.prefix(limit - result.count))
            }
            return result
        }
    }

    /// By name, then by place in the text. Two documents' words with one name are told apart by id.
    private static func isOrderedByName(_ lhs: Symbol, _ rhs: Symbol) -> Bool {
        if lhs.name != rhs.name { return lhs.name < rhs.name }
        let (left, right) = (lhs.range.start.utf16Offset, rhs.range.start.utf16Offset)
        if left != right { return left < right }
        return withUnsafeBytes(of: lhs.id.uuid) { left in
            withUnsafeBytes(of: rhs.id.uuid) { left.lexicographicallyPrecedes($0) }
        }
    }

    /// Find symbols whose name matches the query exactly.
    public func search(exact: String) -> [Symbol] {
        EditorPerformanceTrace.shared.measure(.indexQuery) {
            symbolsByDocument.values.flatMap { $0.filter { $0.name == exact } }
        }
    }

    /// All symbols currently stored in the index.
    public func allSymbols() -> [Symbol] {
        symbolsByDocument.values.flatMap { $0 }
    }

    /// Symbols from a specific document.
    public func symbols(in documentID: DocumentID) -> [Symbol] {
        symbolsByDocument[documentID] ?? []
    }
}
