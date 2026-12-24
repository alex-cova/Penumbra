import EditorIntelligence
import Foundation
import LanguageSyntax
import TreeSitterTypeScript

/// Parses one TypeScript or JavaScript buffer. `.tsx` and `.jsx` use `tree_sitter_tsx()`; everything
/// else uses `tree_sitter_typescript()`.
public enum TypeScriptAnalysis {
    public static let languageIdentifier = "typescript"
    public static let javaScriptIdentifier = "javascript"
    public static let providerName = "TypeScript"

    public static func accepts(_ languageIdentifier: String?) -> Bool {
        languageIdentifier == Self.languageIdentifier || languageIdentifier == javaScriptIdentifier
    }

    public static func usesTSX(_ url: URL?) -> Bool {
        switch url?.pathExtension.lowercased() {
        case "tsx", "jsx": return true
        default: return false
        }
    }

    public static func makeCache() -> DocumentParseCache {
        DocumentParseCache(languageIdentifier: languageIdentifier, language: language)
    }

    /// Umbra sees a completed `TSLanguage`, so the grammar pointer is not an `OpaquePointer` here.
    public static var language: OpaquePointer {
        guard let pointer = tree_sitter_typescript() else {
            fatalError("tree_sitter_typescript() returned nil")
        }
        return OpaquePointer(UnsafeRawPointer(pointer))
    }

    public static var tsxLanguage: OpaquePointer {
        guard let pointer = tree_sitter_tsx() else {
            fatalError("tree_sitter_tsx() returned nil")
        }
        return OpaquePointer(UnsafeRawPointer(pointer))
    }

    public static func grammar(for url: URL?) -> OpaquePointer {
        usesTSX(url) ? tsxLanguage : language
    }

    public static func parse(_ source: String, fileURL: URL? = nil) -> TypeScriptParsed? {
        let parser = SyntaxParser(language: grammar(for: fileURL))
        guard let tree = parser.parse(source) else { return nil }
        let text = SourceTextMap(source)
        return TypeScriptParsed(tree: tree, text: text, model: TypeScriptFileModel.build(tree: tree, text: text))
    }

    /// ``parse(_:fileURL:)`` for the providers that get the edited buffer as a bare string (colours, the
    /// outline, the breadcrumbs): after an edit each asks for the same text.
    static func parseShared(_ source: String) -> TypeScriptParsed? {
        if let cached = TypeScriptParseMemo.shared.cached(for: source, usesTSX: false) { return cached }
        guard let parsed = parse(source) else { return nil }
        TypeScriptParseMemo.shared.store(parsed, for: source, usesTSX: false)
        return parsed
    }

    /// The cache serves TypeScript files that have a URL. JSX and TSX are parsed with the TSX grammar.
    /// An untitled buffer is parsed directly.
    public static func parse(document: Document, cache: DocumentParseCache) async -> TypeScriptParsed? {
        guard accepts(document.languageIdentifier) else { return nil }
        let document = materialized(document)
        guard !document.contentSnapshot.isElided else { return nil }
        let source = document.text
        let tsx = usesTSX(document.url)
        if let cached = TypeScriptParseMemo.shared.cached(for: source, usesTSX: tsx) {
            return cached
        }
        let tree: LanguageSyntax.SyntaxTree?
        if tsx {
            tree = SyntaxParser(language: tsxLanguage).parse(source)
        } else if document.url != nil, document.languageIdentifier == languageIdentifier {
            tree = await cache.tree(for: document)
        } else {
            tree = SyntaxParser(language: language).parse(source)
        }
        guard let tree else { return nil }
        let text = SourceTextMap(source)
        let parsed = TypeScriptParsed(tree: tree, text: text, model: TypeScriptFileModel.build(tree: tree, text: text))
        TypeScriptParseMemo.shared.store(parsed, for: source, usesTSX: tsx)
        return parsed
    }

    /// No editor shows the file at `url` any more: `cache` and the shared memo let go of its text and tree.
    public static func forget(_ url: URL, cache: DocumentParseCache) async {
        await cache.invalidate(url)
        TypeScriptParseMemo.shared.removeAll()
    }

    /// File-backed snapshots carry a ranged reader and no `text`. Reading it through `fullText()`
    /// shares one materialized copy across every provider inspecting the same snapshot.
    private static func materialized(_ document: Document) -> Document {
        guard document.contentSnapshot.isElided else { return document }
        let length = document.contentSnapshot.utf16Length
        guard length > 0 else { return document }
        let text = document.contentSnapshot.rangeReader?.fullText() ?? document.substring(utf16Offset: 0, length: length)
        guard !text.isEmpty else { return document }
        return Document(
            id: document.id, url: document.url, displayName: document.displayName,
            contentSnapshot: TextSnapshot(version: document.version, text: text),
            selection: document.selection, cursor: document.cursor, viewport: document.viewport,
            languageIdentifier: document.languageIdentifier, formattingStyle: document.formattingStyle
        )
    }
}

/// The last two parsed TypeScript/TSX buffers, shared across providers inspecting unchanged text.
private final class TypeScriptParseMemo: @unchecked Sendable {
    static let shared = TypeScriptParseMemo()
    private let lock = NSLock()
    private var entries: [(source: String, usesTSX: Bool, parsed: TypeScriptParsed)] = []

    func cached(for source: String, usesTSX: Bool) -> TypeScriptParsed? {
        lock.lock()
        defer { lock.unlock() }
        return entries.first { $0.usesTSX == usesTSX && $0.source == source }?.parsed
    }

    func removeAll() {
        lock.lock()
        defer { lock.unlock() }
        entries.removeAll()
    }

    func store(_ parsed: TypeScriptParsed, for source: String, usesTSX: Bool) {
        lock.lock()
        defer { lock.unlock() }
        entries.removeAll { $0.usesTSX == usesTSX && $0.source == source }
        entries.append((source, usesTSX, parsed))
        if entries.count > 2 { entries.removeFirst() }
    }
}
