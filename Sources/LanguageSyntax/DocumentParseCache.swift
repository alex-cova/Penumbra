import EditorIntelligence
import Foundation

/// Per-document incremental parse cache. Applies tree-sitter ``ts_tree_edit`` for the edits the
/// caller passes, or for the single diff between the cached source and the new text, and falls
/// back to a full parse when that fails.
///
/// The grammar is chosen by the caller. Java's no-argument initializer lives on
/// `JavaDocumentParseCache` in JavaIntelligence. Only documents with ``languageIdentifier`` are parsed.
public actor DocumentParseCache {
    private struct Entry {
        var source: String
        var version: Int
        var tree: SyntaxTree
        let parser: SyntaxParser
    }

    private var entries: [URL: Entry] = [:]
    /// Least-recently-used first. Every parsed document pins its full source text plus a native
    /// syntax tree, so without a bound opening files would grow the cache for the process lifetime.
    private var order: [URL] = []
    private var sourceBytes = 0
    /// Past this many documents the least recently parsed one is re-parsed on demand.
    nonisolated(unsafe) static var maxEntries = 256
    /// Past this many cached source bytes the least recently parsed documents go, even under the entry cap.
    /// A native tree costs about 26x its source (19x to 30x on real Java; 41x on dense generated code),
    /// so 16 MB of source bounds the trees near 420 MB. One document over the cap always stays.
    nonisolated(unsafe) static var maxSourceBytes = 16 * 1024 * 1024
    private let languageIdentifier: String
    private let language: OpaquePointer
    private let entryLimit: Int
    private let byteLimit: Int

    /// What the cache has done since it was made (F27): `hits` found the same text, `incremental`
    /// reparsed an edited document against its old tree, `fullParses` started from nothing (a new
    /// document, or one whose entry was evicted), and `evictions` counts entries pushed out.
    public struct Statistics: Sendable, Equatable {
        public var hits = 0
        public var incremental = 0
        public var fullParses = 0
        public var evictions = 0
    }

    public private(set) var statistics = Statistics()

    /// `language` is a `tree_sitter_*()` pointer and must stay valid for the cache's lifetime.
    /// The caps default to ``maxEntries`` and ``maxSourceBytes``; a host (or a benchmark) can give one
    /// cache its own.
    public init(languageIdentifier: String, language: OpaquePointer, maxEntries: Int? = nil, maxSourceBytes: Int? = nil) {
        self.languageIdentifier = languageIdentifier
        self.language = language
        entryLimit = maxEntries ?? Self.maxEntries
        byteLimit = maxSourceBytes ?? Self.maxSourceBytes
    }

    /// Returns a syntax tree for `document`, incrementally when possible.
    public func tree(for document: Document, edits: [TextEdit]? = nil) -> SyntaxTree? {
        guard document.languageIdentifier == languageIdentifier, let url = document.url else { return nil }
        guard !document.contentSnapshot.isElided else { return nil }
        // Standardized: `invalidate(_:)` standardizes too, so both spellings of a path hit one entry.
        let key = url.standardizedFileURL
        let text = document.text
        // The text decides what is reused, not the version. Several producers build documents of
        // one file (the adapter's snapshot, the editor's live document, the completion request's)
        // and number them on their own, so a document can carry the same or a lower version than
        // the cached text while its text differs; treating that as a miss re-parsed the whole file
        // and replaced the entry, and the next producer missed in turn.
        if var entry = entries[key] {
            if entry.source == text {
                entry.version = max(entry.version, document.version)
                entries[key] = entry
                touch(key)
                statistics.hits += 1
                return entry.tree
            }
            // Edits describe a change from the text of an older version, so they only apply to a
            // newer document; `applyIncremental` checks that the result is `text` and declines otherwise.
            if document.version > entry.version, let edits, !edits.isEmpty,
               let updated = applyIncremental(entry: &entry, text: text, version: document.version, edits: edits) {
                store(key: key, entry: entry)
                statistics.incremental += 1
                return updated
            }
            // Any other difference: one diff from the cached text to this one, reparsed against the
            // cached tree. It holds whatever the versions say.
            if let updated = applyDiff(entry: &entry, text: text, version: document.version) {
                store(key: key, entry: entry)
                statistics.incremental += 1
                return updated
            }
        }
        let parser = SyntaxParser(language: language)
        guard let tree = parser.parse(text) else { return nil }
        statistics.fullParses += 1
        store(key: key, entry: Entry(source: text, version: document.version, tree: tree, parser: parser))
        return tree
    }

    /// Stores `entry`, evicting least-recently-used entries past the bounds.
    private func store(key: URL, entry: Entry) {
        if let old = entries[key] {
            sourceBytes -= old.source.utf8.count
            order.removeAll { $0 == key }
        }
        entries[key] = entry
        sourceBytes += entry.source.utf8.count
        order.append(key)
        // The entry just stored is exempt: a single document larger than a cap stays cached
        // (re-parsing it on every request would cost more than keeping it) and only pushes
        // out older entries.
        while entries.count > entryLimit || sourceBytes > byteLimit, order.count > 1 {
            guard let oldest = order.first else { break }
            order.removeFirst()
            if let removed = entries.removeValue(forKey: oldest) {
                sourceBytes -= removed.source.utf8.count
                statistics.evictions += 1
            }
        }
    }

    /// Marks a cache hit as most recently used.
    private func touch(_ key: URL) {
        guard order.last != key else { return }
        order.removeAll { $0 == key }
        order.append(key)
    }

    /// Rebuilds recency after an out-of-band removal. Order among survivors is not preserved.
    private func rebuildOrder() {
        sourceBytes = entries.values.reduce(0) { $0 + $1.source.utf8.count }
        order = Array(entries.keys)
    }

    var entryCount: Int { entries.count }
    var cachedSourceBytes: Int { sourceBytes }
    func contains(_ url: URL) -> Bool { entries[url.standardizedFileURL] != nil }

    public func invalidate(_ url: URL) {
        if entries.removeValue(forKey: url.standardizedFileURL) != nil {
            rebuildOrder()
        }
    }

    public func invalidateAll() {
        entries.removeAll()
        order.removeAll()
        sourceBytes = 0
    }

    private func applyIncremental(
        entry: inout Entry,
        text: String,
        version: Int,
        edits: [TextEdit]
    ) -> SyntaxTree? {
        var source = entry.source
        let editedTree = entry.tree.copy()
        for edit in edits {
            guard let step = ParseEdit.make(edit: edit, in: source) else { return nil }
            editedTree.apply(step.edit)
            source = step.newSource
        }
        guard source == text else { return nil }
        guard let reparsed = entry.parser.parseIncremental(oldTree: editedTree, source: source) else { return nil }
        entry.source = source
        entry.version = version
        entry.tree = reparsed
        return reparsed
    }

    /// One diff from the cached bytes to `text`, then an incremental reparse. The cached tree is
    /// copied first so a failed reparse leaves it intact.
    private func applyDiff(entry: inout Entry, text: String, version: Int) -> SyntaxTree? {
        let newBytes = Array(text.utf8)
        guard let edit = ParseEdit.diff(from: entry.tree.sourceBytes, to: newBytes) else { return nil }
        let edited = entry.tree.copy()
        edited.apply(edit)
        guard let reparsed = entry.parser.parseIncremental(oldTree: edited, source: text) else { return nil }
        entry.source = text
        entry.version = version
        entry.tree = reparsed
        return reparsed
    }
}
