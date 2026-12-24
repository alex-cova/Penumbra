import Foundation

/// Batches document edits and forwards them to language-server sync handlers.
public actor LSPDocumentSyncService {
    public struct DocumentChange: Sendable {
        public let documentID: DocumentID
        public let range: LSPRange
        public let text: String
        public let version: Int
        /// UTF-16 length of the replaced range (LSP `rangeLength`, optional for older servers).
        public let rangeLength: Int

        public init(
            documentID: DocumentID,
            range: LSPRange,
            text: String,
            version: Int = 0,
            rangeLength: Int = 0
        ) {
            self.documentID = documentID
            self.range = range
            self.text = text
            self.version = version
            self.rangeLength = rangeLength
        }
    }

    public typealias SyncHandler = @Sendable ([DocumentChange]) async -> Void

    private let batchIntervalNanoseconds: UInt64
    private let handlers: LSPDocumentSyncHandlers
    private var pending: [DocumentChange] = []
    private var task: Task<Void, Never>?

    public init(batchInterval: TimeInterval = 0.25, handlers: LSPDocumentSyncHandlers = LSPDocumentSyncHandlers()) {
        self.batchIntervalNanoseconds = UInt64(batchInterval * 1_000_000_000)
        self.handlers = handlers
    }

    public init(batchInterval: TimeInterval = 0.25, onSync: @escaping SyncHandler) {
        self.batchIntervalNanoseconds = UInt64(batchInterval * 1_000_000_000)
        self.handlers = LSPDocumentSyncHandlers(onIncrementalChanges: onSync)
    }

    public func notifyOpened(_ document: Document, languageID: String, version: Int) async {
        await handlers.onOpen(document, languageID, version)
    }

    public func notifyFullChange(_ document: Document, version: Int) async {
        // Edits still waiting describe the text before this one, so they go first.
        await flush()
        await handlers.onFullChange(document, version)
    }

    public func documentOpened(_ document: Document, languageID: String, version: Int = 0) async {
        await notifyOpened(document, languageID: languageID, version: version)
    }

    public func enqueueChange(
        documentID: DocumentID,
        range: LSPRange,
        text: String,
        version: Int = 0,
        rangeLength: Int = 0
    ) {
        pending.append(DocumentChange(
            documentID: documentID,
            range: range,
            text: text,
            version: version,
            rangeLength: rangeLength
        ))
        scheduleFlush()
    }

    public func documentClosed(documentID: DocumentID) async {
        await flush()
        await handlers.onClose(documentID)
    }

    /// The first edit starts the interval and the ones after it join its batch, so typing without a
    /// pause still reaches the server once per interval.
    private func scheduleFlush() {
        guard task == nil else { return }
        let interval = batchIntervalNanoseconds
        task = Task { [weak self] in
            try? await Task.sleep(nanoseconds: interval)
            await self?.flush()
        }
    }

    private func flush() async {
        task = nil
        guard !pending.isEmpty else {
            return
        }
        let batch = pending
        pending = []
        await handlers.onIncrementalChanges(batch)
    }
}
