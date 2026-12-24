import CoreGraphics
import EditorIntelligence
import Foundation

/// How a ``WorkbenchDocument`` is presented in the editor pane.
public enum WorkbenchDocumentContentKind: String, Sendable, Equatable {
    case text
    case image
    /// A host-drawn comparison of two texts (Umbra's diff viewer). Not restored with the session.
    case diff
    /// A host-drawn class or dependency diagram (Umbra's diagram viewer). Not restored with the session.
    case diagram
    /// A host-drawn hex view of a file's bytes. Restored with the session.
    case binary
    /// A host-drawn Java Flight Recorder profile. Restored with the session when it has a file.
    case profile
    /// A host-drawn Java heap dump (`.hprof`) analysis. Restored with the session when it has a file.
    case heapDump
    /// A host-drawn, editable view of excerpts from many files (Umbra's multibuffer). Restored with
    /// the session when the document has ``WorkbenchDocument/hostData`` to rebuild it from.
    case multiBuffer
}

extension WorkbenchDocumentContentKind: Codable {
    /// An unknown raw value decodes as text, so a session from a newer build still opens.
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = Self(rawValue: raw) ?? .text
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// In-memory document tracked by an ``EditorPane``.
public final class WorkbenchDocument: Identifiable, @unchecked Sendable {
    public let id: UUID
    public let documentID: DocumentID
    public var url: URL?
    /// For a document with no file yet: where its first save writes it, without asking (Vim's
    /// `:e newfile`). nil asks with the save panel as usual.
    public var proposedURL: URL?
    public var displayName: String
    /// Document text for untitled / contiguous buffers.
    ///
    /// Empty when ``isFileBacked``. Do not write this to disk; use ``save(from:to:)``.
    public var text: String
    public var language: TreeSitterLanguage?
    public var languageIdentifier: String?
    public var isDirty: Bool
    /// The selection (with several carets, the primary one). Setting it on its own drops
    /// ``multipleSelectedRanges``, so code that moves a background tab's caret does not bring old
    /// carets back.
    public var selectedRange: NSRange {
        didSet { if !isSettingSelectedRanges { multipleSelectedRanges = [] } }
    }
    /// Every selection when the editor last had more than one (multiple carets), else empty.
    /// Set with ``setSelectedRanges(_:primary:)``.
    public private(set) var multipleSelectedRanges: [NSRange] = []
    private var isSettingSelectedRanges = false
    /// ``multipleSelectedRanges`` when there are several, else `[selectedRange]`.
    public var selectedRanges: [NSRange] {
        multipleSelectedRanges.count > 1 ? multipleSelectedRanges : [selectedRange]
    }
    public var scrollOffset: CGPoint
    /// One-shot `TextViewState` from ``load(contentsOf:language:languageIdentifier:parsePolicy:io:)``.
    /// Consumed on first apply so the workbench does not rebuild the line index from `text`.
    public var pendingState: TextViewState? {
        didSet {
            // A tab switch stores the live buffer here (`TextView.makeCapturedState()`). The
            // reader must follow it, or every snapshot of this background tab (`makeEIPDocument`,
            // what language services read) keeps serving the text the file had when it opened.
            // A piece-tree snapshot copies piece descriptors, not text.
            guard isFileBacked, let pendingState, let snapshot = pendingState.stringView.contentSnapshot() else { return }
            refreshRangeReader(from: snapshot)
        }
    }
    /// True when the document was loaded as a file-backed piece tree (no `text` copy).
    public var isFileBacked: Bool
    /// Ranged reader for file-backed buffers so EIP snapshots can substring without full text.
    public var rangeReader: TextRangeReader?
    /// Bumped whenever this document's content is written back from a `TextView` (e.g. on
    /// switching away from the pane showing it). Lets a second pane showing the same document
    /// (from a split) tell whether its own loaded content is stale and needs reloading, instead
    /// of relying on `loadedDocumentID` alone, which can't distinguish "same document, unchanged"
    /// from "same document, edited elsewhere."
    public var contentGeneration: UInt64 = 0
    public var contentKind: WorkbenchDocumentContentKind = .text
    /// Byte offsets bookmarked in a hex tab. Empty for every other kind.
    public var hexBookmarks: [Int64] = []
    /// What a host-drawn tab needs to be rebuilt after a relaunch, in a form only the host reads
    /// (Umbra's multibuffer stores the recipe for its excerpts here). The session stores it with
    /// the tab; the library never looks inside. Set it before the session is written.
    public var hostData: Data?
    /// The encoding of the file on disk. The buffer is always UTF-8; ``save(from:to:options:progress:)``
    /// converts to this on the way out.
    public var encoding: TextFileEncoding = .utf8
    /// Set when the file opened under a size tier above normal (``LargeFilePolicy``): the language
    /// was dropped, so it opened as plain text. The host shows this and offers "Enable anyway"
    /// (a reload with ``LargeFilePolicy/disabled``).
    public var largeFileNotice: LargeFileNotice?
    /// The restored tab's file is on disk but could not be read (permissions, an unreachable volume,
    /// undecodable bytes), so the buffer is not the file's text. Saving over that file is refused with
    /// ``DocumentWriteError/contentNotLoaded``; saving under another name is not. Whoever installs
    /// the file's text later clears it.
    public var isContentUnavailable = false
    /// One save at a time, whichever editor it is written from: two of them racing could leave the
    /// older text on disk with the document marked clean.
    private let saveLock = DocumentWriteLock()
    /// The language that language services, indexing and semantic highlighting should see: nil
    /// for a degraded large file (it is plain text there), else ``languageIdentifier``.
    public var intelligenceLanguageIdentifier: String? {
        largeFileNotice == nil ? languageIdentifier : nil
    }

    public init(
        id: UUID = UUID(),
        documentID: DocumentID = DocumentID(),
        url: URL? = nil,
        displayName: String = "Untitled",
        text: String = "",
        language: TreeSitterLanguage? = nil,
        languageIdentifier: String? = nil,
        isDirty: Bool = false,
        selectedRange: NSRange = NSRange(location: 0, length: 0),
        scrollOffset: CGPoint = .zero
    ) {
        self.id = id
        self.documentID = documentID
        self.url = url
        self.displayName = displayName
        self.text = text
        self.language = language
        self.languageIdentifier = languageIdentifier
        self.isDirty = isDirty
        self.selectedRange = selectedRange
        self.scrollOffset = scrollOffset
        self.isFileBacked = false
        self.rangeReader = nil
    }

    /// Records every selection of the editor: `ranges` (kept only when there are several) and the
    /// primary one, which becomes ``selectedRange``.
    public func setSelectedRanges(_ ranges: [NSRange], primary: NSRange) {
        isSettingSelectedRanges = true
        selectedRange = primary
        isSettingSelectedRanges = false
        multipleSelectedRanges = ranges.count > 1 ? ranges : []
    }

    /// Loads a document from disk via mmap ingest (falling back to streamed reads).
    ///
    /// The returned document carries ``pendingState`` so the first ``TextView/setState`` can reuse
    /// the line index built during load instead of scanning `text` again.
    public static func load(
        contentsOf url: URL,
        theme: Theme = DefaultTheme(),
        lineHeightMultiplier: CGFloat = TextView.defaultLineHeightMultiplier,
        language: TreeSitterLanguage? = nil,
        languageIdentifier: String? = nil,
        languageProvider: TreeSitterLanguageProvider? = nil,
        parsePolicy: SyntaxParsePolicy = .viewport,
        io: DocumentLoadIO = .memoryMapped,
        encoding requested: TextFileEncoding? = nil,
        largeFilePolicy: LargeFilePolicy = .disabled
    ) async throws -> WorkbenchDocument {
        // The default is `.disabled`: a host opts in with `.standard` once it shows the notice
        // (`largeFileNotice`), because degrading silently is what F25 is about.
        // A file over the policy's size opens as plain text: no tree-sitter language, so no parse,
        // no highlight queries and no fold scan. The identifier stays, for the host's own use.
        let byteCount = LargeFilePolicy.byteCount(of: url) ?? 0
        let tier = largeFilePolicy.tier(forByteCount: byteCount)
        let language = tier == .normal ? language : nil
        let languageProvider = tier == .normal ? languageProvider : nil
        func prepare(_ encoding: TextFileEncoding) async throws -> PenumbraStateBuilder.PreparedState {
            try await PenumbraStateBuilder.load(
                contentsOf: url,
                theme: theme,
                lineHeightMultiplier: lineHeightMultiplier,
                language: language,
                languageProvider: languageProvider,
                parsePolicy: parsePolicy,
                encoding: encoding.encoding,
                io: io
            )
        }
        let prepared: PenumbraStateBuilder.PreparedState
        let resolved: TextFileEncoding
        if let requested {
            // The caller chose: bytes that do not decode are an error, not a reason to guess.
            resolved = requested
            prepared = try await prepare(requested)
        } else {
            let head = Self.readHead(of: url, byteCount: 4)
            if let mark = TextFileEncoding.detect(byteOrderMarkIn: head) {
                resolved = mark
                prepared = try await prepare(mark)
            } else if let charset = EditorConfig.settings(for: url).charset {
                // The project names an encoding and the file has no BOM. A charset that cannot
                // hold the bytes falls through to detection, which is what opening used to do.
                do {
                    prepared = try await prepare(charset)
                    resolved = charset
                } catch DocumentLoadError.invalidEncoding {
                    (resolved, prepared) = try await Self.detectEncoding(of: url, prepare: prepare)
                }
            } else {
                (resolved, prepared) = try await Self.detectEncoding(of: url, prepare: prepare)
            }
        }
        let document = WorkbenchDocument(
            url: url,
            displayName: url.lastPathComponent,
            text: "",
            language: language,
            languageIdentifier: languageIdentifier
        )
        document.encoding = resolved
        if tier != .normal { document.largeFileNotice = LargeFileNotice(tier: tier, byteCount: byteCount) }
        document.pendingState = prepared.state
        document.isFileBacked = prepared.state.stringView.isFileBacked
        if document.isFileBacked, let snapshot = prepared.state.stringView.contentSnapshot() {
            document.rangeReader = TextRangeReader(utf16Length: snapshot.utf16Length) { offset, length in
                snapshot.substring(utf16Offset: offset, length: length)
            }
        }
        return document
    }

    /// BOM-less detection: UTF-8, then a guess from the first megabyte.
    private static func detectEncoding(
        of url: URL,
        prepare: (TextFileEncoding) async throws -> PenumbraStateBuilder.PreparedState
    ) async throws -> (TextFileEncoding, PenumbraStateBuilder.PreparedState) {
        do {
            return (.utf8, try await prepare(.utf8))
        } catch DocumentLoadError.invalidEncoding {
            return try await prepareGuessing(url: url, prepare: prepare)
        }
    }

    /// A file that is not valid UTF-8 and has no byte-order mark: guess its encoding from its first
    /// megabyte. Binary data is not guessed at; it stays an error. Windows-1252 leaves a few bytes
    /// undefined, so ISO 8859-1, which accepts every byte, is the last resort.
    private static func prepareGuessing(
        url: URL,
        prepare: (TextFileEncoding) async throws -> PenumbraStateBuilder.PreparedState
    ) async throws -> (TextFileEncoding, PenumbraStateBuilder.PreparedState) {
        guard let guess = TextFileEncoding.guess(from: readHead(of: url, byteCount: 1 << 20)), guess != .utf8 else {
            throw DocumentLoadError.invalidEncoding
        }
        do {
            return (guess, try await prepare(guess))
        } catch DocumentLoadError.invalidEncoding where guess == .windows1252 {
            let latin1 = TextFileEncoding.named("latin1") ?? guess
            return (latin1, try await prepare(latin1))
        }
    }

    private static func readHead(of url: URL, byteCount: Int) -> Data {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return Data() }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: byteCount)) ?? Data()
    }

    /// Creates a read-only image tab backed by a file URL.
    public static func loadImage(from url: URL) -> WorkbenchDocument {
        let document = WorkbenchDocument(
            url: url,
            displayName: url.lastPathComponent,
            text: "",
            language: nil,
            languageIdentifier: nil
        )
        document.contentKind = .image
        return document
    }

    /// Creates a hex tab backed by a file URL. The bytes stay on disk until a hex session reads them.
    public static func loadBinary(from url: URL) -> WorkbenchDocument {
        let document = WorkbenchDocument(
            url: url,
            displayName: url.lastPathComponent,
            text: "",
            language: nil,
            languageIdentifier: nil
        )
        document.contentKind = .binary
        return document
    }

    /// The text of a document that no editor is showing: the buffer captured when its tab was left
    /// (or loaded), else ``text``. Sendable; call ``DocumentTextExport/materializeUTF16Text()`` off
    /// the main actor. Nil for a file-backed document whose buffer is not here (it is live in a
    /// `TextView`; export from that instead with ``TextView/exportDocumentText()``).
    public func exportBufferText() -> DocumentTextExport? {
        if let pendingState {
            if let snapshot = pendingState.stringView.contentSnapshot() {
                return DocumentTextExport(snapshot: snapshot, fallback: "")
            }
            return DocumentTextExport(snapshot: nil, fallback: pendingState.stringView.string as String)
        }
        guard !isFileBacked else { return nil }
        return DocumentTextExport(snapshot: nil, fallback: text)
    }

    public func makeEIPDocument(version: Int = 0) -> Document {
        let snapshot: TextSnapshot
        if isFileBacked || rangeReader != nil {
            let length = rangeReader?.utf16Length ?? pendingState?.stringView.length ?? (text as NSString).length
            snapshot = TextSnapshot(version: version, utf16Length: length, text: nil, rangeReader: rangeReader)
        } else {
            snapshot = TextSnapshot(version: version, text: text)
        }
        let start = TextPosition(
            line: 0,
            column: selectedRange.location,
            utf16Offset: selectedRange.location
        )
        let end = TextPosition(
            line: 0,
            column: selectedRange.location + selectedRange.length,
            utf16Offset: selectedRange.location + selectedRange.length
        )
        let selection = Selection(range: EditorIntelligence.TextRange(start: start, end: end))
        return Document(
            id: documentID,
            url: url,
            displayName: displayName,
            contentSnapshot: snapshot,
            selection: selection,
            cursor: Cursor(position: start),
            viewport: Viewport(x: Double(scrollOffset.x), y: Double(scrollOffset.y), width: 0, height: 0),
            languageIdentifier: intelligenceLanguageIdentifier
        )
    }

    /// Save-in-place (`to: nil` uses ``url``) or save-as.
    /// File-backed documents must pass the live ``TextView`` (or still-unconsumed ``pendingState``).
    /// Never writes ``text`` when ``isFileBacked`` is true.
    ///
    /// Does **not** compact. When `textView` is provided, compact happens inside ``TextView/write(to:options:beforeCommit:progress:)``.
    ///
    /// Saves of one document run one after the other. When the document is given another file while
    /// its own is being written (a rename in the Explorer), it keeps the new one and stays modified.
    ///
    /// `beforeCommit` runs off the main actor just before the file is replaced; see
    /// ``DocumentWriteCommitCheck``.
    @MainActor
    public func save(
        from textView: TextView? = nil,
        to url: URL? = nil,
        options: DocumentWriteOptions = .init(),
        beforeCommit: DocumentWriteCommitCheck? = nil,
        progress: (@Sendable (Int64, Int64) -> Void)? = nil
    ) async throws -> DocumentWriteResult {
        let savesInPlace = url == nil || url == self.url
        try await saveLock.acquire()
        defer { saveLock.release() }
        // After the wait: an earlier save or a rename may have moved the document.
        let urlAtStart = self.url
        guard let dest = savesInPlace ? urlAtStart : url else {
            throw DocumentWriteError.noDestination
        }
        if isContentUnavailable, dest.standardizedFileURL == urlAtStart?.standardizedFileURL,
           FileManager.default.fileExists(atPath: dest.path) {
            throw DocumentWriteError.contentNotLoaded
        }
        // Encoding options left at their defaults write the file in the encoding it was opened in.
        var options = options
        let callerLeftEncoding = options.hasDefaultEncoding
        if callerLeftEncoding {
            options.encoding = encoding.encoding
            options.byteOrderMark = encoding.byteOrderMark
        }
        if contentKind == .text {
            let config = EditorConfig.settings(for: dest)
            // Only a document that has never been on disk takes the project's charset. A file that
            // was opened already resolved its encoding (a BOM wins, then the charset, then detection
            // in `load`), and saving it in another one would silently convert it.
            if callerLeftEncoding, self.url == nil, let charset = config.charset {
                options.encoding = charset.encoding
                options.byteOrderMark = charset.byteOrderMark
            }
            options.trimTrailingWhitespace = config.trimTrailingWhitespace ?? false
            options.insertFinalNewline = config.insertFinalNewline ?? false
            options.lineEndingOverride = config.endOfLine
        }
        var result: DocumentWriteResult
        if let textView {
            // The on-save rules become an edit of the buffer (one undo step) before the write, so
            // the file and the buffer are the same text and the buffer can be re-based on the file.
            if options.hasSaveTransforms {
                await applySaveTransforms(options, to: textView)
                options = options.withoutSaveTransforms()
            }
            let identity = textView.stringViewObjectIdentifier
            result = try await textView.write(to: dest, options: options, beforeCommit: beforeCommit, progress: progress)
            if textView.stringViewObjectIdentifier == identity {
                isDirty = !result.generationMatched || result.savedTextDiffersFromBuffer
                refreshRangeReader(from: textView.pieceTreeContentSnapshot() ?? pendingState?.stringView.contentSnapshot())
            } else {
                isDirty = true
            }
        } else if let pendingState {
            let buffer = pendingState.stringView
            let bufferGeneration = buffer.contentGenerationSnapshot
            let documentGeneration = contentGeneration
            result = try await writePendingOrContiguous(
                buffer,
                to: dest,
                options: options,
                beforeCommit: beforeCommit,
                progress: progress
            )
            let currentBuffer = self.pendingState?.stringView
            result.generationMatched = contentGeneration == documentGeneration
                && buffer.contentGenerationSnapshot == bufferGeneration
                && (currentBuffer == nil || currentBuffer === buffer)
            // With no editor to edit, an on-save rule that changed the text leaves the buffer
            // different from the file, so the document stays modified.
            isDirty = !result.generationMatched || result.savedTextDiffersFromBuffer
            if currentBuffer === buffer {
                refreshRangeReader(from: buffer.contentSnapshot())
            }
        } else if !isFileBacked {
            let savedText = text
            let documentGeneration = contentGeneration
            // A contiguous document has no undo of its own: the on-save rules rewrite `text`.
            let writtenText = options.hasSaveTransforms
                ? EditorConfig.transformForSave(
                    savedText,
                    trimTrailingWhitespace: options.trimTrailingWhitespace,
                    insertFinalNewline: options.insertFinalNewline,
                    lineEnding: options.lineEndingOverride
                )
                : savedText
            options = options.withoutSaveTransforms()
            result = try await writeSource(
                .contiguous(writtenText), to: dest, options: options, beforeCommit: beforeCommit, progress: progress
            )
            result.generationMatched = contentGeneration == documentGeneration
                && pendingState == nil
                && text.utf8.elementsEqual(savedText.utf8)
            if result.generationMatched, writtenText != savedText {
                text = writtenText
                contentGeneration &+= 1
            }
            isDirty = !result.generationMatched
            if result.generationMatched { rangeReader = nil }
        } else {
            throw DocumentWriteError.bufferUnavailable
        }
        isContentUnavailable = false
        // The file is now in the encoding it was written in (a new file that took the project's
        // charset, or an explicit Save with Encoding).
        if contentKind == .text,
           let written = TextFileEncoding.all.first(where: { $0.encoding == options.encoding && $0.byteOrderMark == options.byteOrderMark }) {
            encoding = written
        }
        if savesInPlace, self.url != urlAtStart {
            // Renamed or detached during the write. What was just written is not that file.
            isDirty = true
            return result
        }
        self.url = dest
        displayName = dest.lastPathComponent
        if contentKind == .text {
            languageIdentifier = LanguageIdentifier.identifier(for: dest)
        }
        return result
    }

    /// Applies EditorConfig's on-save rules to the editor as one undo step. The edits are computed
    /// off the main actor from the materialized text and applied only if the buffer has not moved
    /// since; after three tries with the user still typing, the save goes ahead without them.
    @MainActor
    private func applySaveTransforms(_ options: DocumentWriteOptions, to textView: TextView) async {
        for _ in 0 ..< 3 {
            let identity = textView.stringViewObjectIdentifier
            guard let (text, generation) = await textView.materializedText(priority: .userInitiated) else {
                return
            }
            let trim = options.trimTrailingWhitespace
            let finalNewline = options.insertFinalNewline
            let ending = options.lineEndingOverride
            let edits = await Task.detached(priority: .userInitiated) {
                Self.collapsedIfMany(
                    EditorConfig.saveEdits(text, trimTrailingWhitespace: trim, insertFinalNewline: finalNewline, lineEnding: ending),
                    in: text
                )
            }.value
            guard textView.stringViewObjectIdentifier == identity, textView.contentGeneration == generation else {
                continue
            }
            // The edits would be refused; do not switch the editor's line ending without them.
            guard !textView.isComposingText else { return }
            // The editor converts inserted line breaks to its own ending, which would put back the
            // ones `end_of_line` rewrote. The project names the file's ending, so later typing uses it too.
            if let ending {
                textView.lineEndings = ending
            }
            if !edits.isEmpty {
                TextEditApplicator.apply(replacements: edits, in: textView)
            }
            return
        }
    }

    /// Past this many edits one replacement of the span they cover is applied instead: each edit
    /// is a separate replace with its own layout invalidation, and rewriting the line breaks of a
    /// large file would otherwise be hundreds of thousands of them.
    static let maximumSeparateSaveEdits = 512

    nonisolated static func collapsedIfMany(
        _ edits: [(range: NSRange, text: String)],
        in text: String
    ) -> [(range: NSRange, text: String)] {
        guard edits.count > maximumSeparateSaveEdits, let first = edits.first, let last = edits.last else {
            return edits
        }
        let span = NSRange(location: first.range.location, length: last.range.upperBound - first.range.location)
        let replacement = NSMutableString(string: (text as NSString).substring(with: span))
        for edit in edits.reversed() {
            replacement.replaceCharacters(
                in: NSRange(location: edit.range.location - span.location, length: edit.range.length),
                with: edit.text
            )
        }
        return [(span, replacement as String)]
    }

    /// The text of a file-backed document no pane is showing. The state a tab switch captured is newer
    /// than ``rangeReader``, which a pane showing the document never refreshes, so it comes first.
    public func storedFileBackedText() -> String? {
        if let snapshot = pendingState?.stringView.contentSnapshot() {
            return snapshot.substring(utf16Offset: 0, length: snapshot.utf16Length)
        }
        guard let rangeReader else { return nil }
        return rangeReader.substring(utf16Offset: 0, length: rangeReader.utf16Length)
    }

    private func refreshRangeReader(from snapshot: PieceTreeContentSnapshot?) {
        if let snapshot {
            rangeReader = TextRangeReader(utf16Length: snapshot.utf16Length) { offset, length in
                snapshot.substring(utf16Offset: offset, length: length)
            }
        } else {
            rangeReader = nil
        }
    }

    private func writePendingOrContiguous(
        _ stringView: StringView,
        to dest: URL,
        options: DocumentWriteOptions,
        beforeCommit: DocumentWriteCommitCheck?,
        progress: (@Sendable (Int64, Int64) -> Void)?
    ) async throws -> DocumentWriteResult {
        let integrity = stringView.documentTextIntegrity()
        if integrity.blocksSave {
            throw DocumentWriteError.corruptText
        }
        let source: DocumentWriteSource
        if let snapshot = stringView.contentSnapshot() {
            source = .pieceTree(snapshot)
        } else {
            source = .contiguous(stringView.string as String)
        }
        return try await writeSource(
            source, to: dest, options: options, integrity: integrity, beforeCommit: beforeCommit, progress: progress
        )
    }

    private func writeSource(
        _ source: DocumentWriteSource,
        to dest: URL,
        options: DocumentWriteOptions,
        integrity: DocumentTextIntegrity = .clean,
        beforeCommit: DocumentWriteCommitCheck?,
        progress: (@Sendable (Int64, Int64) -> Void)?
    ) async throws -> DocumentWriteResult {
        let footer = try await DocumentWriter.writeCooperatively(
            source,
            to: dest,
            options: options,
            integrity: integrity,
            beforeCommit: beforeCommit,
            progress: progress
        )
        return DocumentWriteResult(
            wroteBytes: Int64(footer.utf8Length),
            generationMatched: true,
            compacted: false
        )
    }
}
