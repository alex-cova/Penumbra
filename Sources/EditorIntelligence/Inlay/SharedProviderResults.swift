import CryptoKit
import Foundation

/// The text a result was computed from: the document, and a digest of its content. Two views of one file
/// (a split) build their documents separately and number their versions on their own, so only the content
/// can say they are asking about the same text.
struct SharedContentKey: Hashable, Sendable {
    let documentID: DocumentID
    let url: URL?
    let language: String?
    let digest: Data

    /// Longer texts are not shared: reading and hashing them again would cost what sharing saves.
    static let maximumUTF16Length = 4_000_000

    init?(_ document: Document) {
        let length = document.contentSnapshot.utf16Length
        guard length <= Self.maximumUTF16Length else { return nil }
        let text = (document.contentSnapshot.text ?? document.substring(utf16Offset: 0, length: length)) as NSString
        // A reader that cannot give the whole text would make different documents look alike.
        guard text.length == length else { return nil }
        documentID = document.id
        url = document.url
        language = document.languageIdentifier
        // The UTF-16 units, copied in one call: the text is often `NSString`-backed, where asking Swift for its
        // UTF-8 walks it a character at a time once it holds anything outside ASCII.
        var units = [unichar](repeating: 0, count: length)
        text.getCharacters(&units, range: NSRange(location: 0, length: length))
        digest = units.withUnsafeBytes { Data(SHA256.hash(data: $0)) }
    }
}

/// Results of a provider, shared by every editor that asks it about the same text.
///
/// A request that is already running for the same text and covers what is asked is joined instead of
/// repeated; it is cancelled only when everyone waiting for it has been. A finished, non-empty result is
/// reused for ``lifetime``. Both are dropped by ``invalidate()`` (what the answers depend on besides the
/// text changed: settings, an index, a server), and when any document's text changes, since one file's
/// hints can depend on another's declarations.
final class SharedProviderResults<Coverage: Sendable, Value: Sendable>: @unchecked Sendable {
    private struct Entry {
        let key: SharedContentKey
        let coverage: Coverage
        let value: Value
        let stored: ContinuousClock.Instant
    }

    private struct Flight {
        let id: UUID
        let key: SharedContentKey
        let coverage: Coverage
        let task: Task<Value, Never>
        var waiters: Int
        /// Invalidated while running: nobody new joins it and its result is not kept.
        var isStale = false
    }

    private let lock = NSLock()
    private let capacity: Int
    private let lifetime: Duration
    private var entries: [Entry] = []
    private var flights: [Flight] = []
    private var digests: [DocumentID: Data] = [:]

    init(capacity: Int = 8, lifetime: Duration = .seconds(10)) {
        self.capacity = capacity
        self.lifetime = lifetime
    }

    func invalidate() {
        lock.withLock {
            entries.removeAll()
            // Running requests stay listed: whoever waits on one can still give it up, and that has to cancel it.
            for index in flights.indices { flights[index].isStale = true }
        }
    }

    /// - Parameters:
    ///   - serves: the answer for what is asked, cut from one computed for `Coverage`; nil when it does not cover it.
    ///   - joins: whether a request still running for `Coverage` will cover what is asked.
    ///   - keep: whether a finished value is worth reusing.
    func value(
        for key: SharedContentKey,
        coverage: Coverage,
        serves: (Coverage, Value) -> Value?,
        joins: (Coverage) -> Bool,
        keep: @escaping @Sendable (Value) -> Bool,
        compute: @escaping @Sendable () async -> Value
    ) async -> Value {
        let (cached, joined) = lock.withLock { () -> (Value?, Flight?) in
            noteContent(of: key)
            let now = ContinuousClock.now
            entries.removeAll { $0.stored.duration(to: now) > lifetime }
            for entry in entries.reversed() where entry.key == key {
                if let value = serves(entry.coverage, entry.value) { return (value, nil) }
            }
            if let index = flights.firstIndex(where: { !$0.isStale && $0.key == key && joins($0.coverage) }) {
                flights[index].waiters += 1
                return (nil, flights[index])
            }
            let flight = Flight(id: UUID(), key: key, coverage: coverage, task: Task { await compute() }, waiters: 1)
            flights.append(flight)
            return (nil, flight)
        }
        if let cached { return cached }
        guard let joined else { return await compute() }
        let flightID = joined.id
        let task = joined.task
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            self.abandon(flightID, task)
        }
        // The first to resume files the result; the flight may be gone for the others.
        lock.withLock {
            guard let index = flights.firstIndex(where: { $0.id == flightID }) else { return }
            let flight = flights.remove(at: index)
            if keep(result), !flight.isStale, !flight.task.isCancelled {
                entries.removeAll { $0.key == flight.key && joins($0.coverage) }
                entries.append(Entry(key: flight.key, coverage: flight.coverage, value: result, stored: .now))
                if entries.count > capacity { entries.removeFirst(entries.count - capacity) }
            }
        }
        // A joined request may cover more than was asked.
        return serves(joined.coverage, result) ?? result
    }

    private func abandon(_ flightID: UUID, _ task: Task<Value, Never>) {
        lock.withLock {
            guard let index = flights.firstIndex(where: { $0.id == flightID }) else { return }
            flights[index].waiters -= 1
            if flights[index].waiters <= 0 {
                flights.remove(at: index)
                task.cancel()
            }
        }
    }

    /// Called with the lock held.
    private func noteContent(of key: SharedContentKey) {
        if let previous = digests[key.documentID], previous != key.digest {
            entries.removeAll()
        }
        if digests.count > 64 { digests.removeAll() }
        digests[key.documentID] = key.digest
    }
}

/// The offsets a hint request covered.
struct SharedHintCoverage: Sendable {
    let lower: Int
    let upper: Int

    func contains(_ other: SharedHintCoverage) -> Bool { lower <= other.lower && upper >= other.upper }

    /// Providers bound their work per request (the Java one types at most this many declarations), so a
    /// longer answer may be cut short somewhere inside its range: it serves only the very same request.
    static let completeHintCount = 60

    func serve(_ asked: SharedHintCoverage, from hints: [InlayHint]) -> [InlayHint]? {
        if lower == asked.lower, upper == asked.upper { return hints }
        guard contains(asked), hints.count < Self.completeHintCount else { return nil }
        return hints.filter { $0.utf16Offset >= asked.lower && $0.utf16Offset <= asked.upper }
    }
}

/// The two stores a registry's routed providers share between editors.
final class SharedLanguageResults: Sendable {
    let inlayHints = SharedProviderResults<SharedHintCoverage, [InlayHint]>()
    let codeVision = SharedProviderResults<[Int], [CodeVisionLens]>()
}
