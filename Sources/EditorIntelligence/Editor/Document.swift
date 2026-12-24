import Foundation

/// Tab size and spaces-versus-tabs a formatter should use for this buffer.
public struct DocumentFormattingStyle: Hashable, Sendable {
    public var tabSize: Int
    public var insertSpaces: Bool

    public init(tabSize: Int, insertSpaces: Bool) {
        self.tabSize = max(tabSize, 1)
        self.insertSpaces = insertSpaces
    }
}

/// Immutable snapshot of a document exposed to the Editor Intelligence Platform.
public struct Document: Hashable, Sendable, Identifiable {
    public let id: DocumentID
    public let url: URL?
    public let displayName: String
    public let contentSnapshot: TextSnapshot
    public let selection: Selection
    public let cursor: Cursor
    public let viewport: Viewport
    public let languageIdentifier: String?
    /// Indent the editor is using for this buffer (EditorConfig, then the file, then preferences).
    /// A formatter sends it with the request. Nil keeps the client's stored default.
    public let formattingStyle: DocumentFormattingStyle?

    public init(
        id: DocumentID = DocumentID(),
        url: URL? = nil,
        displayName: String,
        contentSnapshot: TextSnapshot,
        selection: Selection,
        cursor: Cursor,
        viewport: Viewport,
        languageIdentifier: String? = nil,
        formattingStyle: DocumentFormattingStyle? = nil
    ) {
        self.id = id
        self.url = url
        self.displayName = displayName
        self.contentSnapshot = contentSnapshot
        self.selection = selection
        self.cursor = cursor
        self.viewport = viewport
        self.languageIdentifier = languageIdentifier
        self.formattingStyle = formattingStyle
    }

    /// This document with `text` in its snapshot; the id, URL and version stay the same.
    package func withText(_ text: String) -> Self {
        Self(
            id: id, url: url, displayName: displayName, contentSnapshot: TextSnapshot(version: version, text: text),
            selection: selection, cursor: cursor, viewport: viewport,
            languageIdentifier: languageIdentifier, formattingStyle: formattingStyle
        )
    }

    /// File-backed snapshots carry a ranged reader and no `text`. Reading it through `fullText()`
    /// shares one materialized copy across every provider inspecting the same snapshot.
    package var materialized: Self {
        guard contentSnapshot.isElided else {
            return self
        }
        let length = contentSnapshot.utf16Length
        guard length > 0 else {
            return self
        }
        let text = contentSnapshot.rangeReader?.fullText() ?? substring(utf16Offset: 0, length: length)
        return text.isEmpty ? self : withText(text)
    }

    public var text: String {
        contentSnapshot.text ?? ""
    }

    public var version: Int {
        contentSnapshot.version
    }

    /// UTF-16 slice that uses the snapshot's full text or its ranged reader.
    public func substring(utf16Offset: Int, length: Int) -> String {
        contentSnapshot.substring(utf16Offset: utf16Offset, length: length)
    }

    /// Text around the cursor, for prompts and word extraction on elided documents.
    public func textAroundCursor(radius: Int = 8_192) -> String {
        let offset = cursor.position.utf16Offset
        let start = max(0, offset - radius)
        let end = min(contentSnapshot.utf16Length, offset + radius)
        return substring(utf16Offset: start, length: max(0, end - start))
    }

    /// Word at the cursor using a bounded window so file-backed documents do not need full text.
    public func wordAtCursor(window: Int = 256) -> String {
        word(atUTF16Offset: cursor.position.utf16Offset, window: window)
    }

    public func word(atUTF16Offset offset: Int, window: Int = 256) -> String {
        let start = max(0, offset - window)
        let slice = substring(utf16Offset: start, length: min(window * 2, max(0, contentSnapshot.utf16Length - start)))
        return EditorIntelligence.word(at: offset - start, in: slice)
    }
}
