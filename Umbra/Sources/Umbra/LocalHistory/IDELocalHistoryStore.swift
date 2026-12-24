import CryptoKit
import Foundation
import OSLog

/// Why a revision of a file exists.
enum IDELocalHistorySource: Codable, Equatable {
    /// First seen when the file was opened; the starting point later changes are measured from.
    case baseline
    case save
    /// Written by an agent run in the chat named `tab`, asked `prompt`.
    case agent(tab: String, prompt: String)
    /// A rename, extract or other refactoring.
    case refactor(String)
    /// Restored from this history.
    case revert
    /// Changed on disk by something else while the file was open.
    case external
    /// Pinned with a name (`label` on the event).
    case label

    var isAgent: Bool { if case .agent = self { true } else { false } }
}

/// One change to one file: the content before and after, as hashes of stored texts.
struct IDELocalHistoryEvent: Codable, Identifiable, Equatable {
    var id = UUID()
    var time: Date
    /// Project-relative.
    var path: String
    /// `nil`: nothing was known before (the first revision, or the file did not exist).
    var before: String?
    /// `nil`: the file was deleted.
    var after: String?
    var source: IDELocalHistorySource
    /// Events made by one action (an agent run, one refactoring) share it, so they can be reverted together.
    var group: UUID?
    /// A name the user gave this revision. A named revision is kept past the usual age.
    var label: String?
}

/// Revisions of the files in one project, kept on disk: `index.jsonl` (one event a line, appended) and
/// `objects/<sha256>` (each distinct text once, compressed). Readable by the user alone, since it holds
/// file contents. Everything here is off the main thread; the window talks to it through
/// `IDELocalHistoryRecorder`.
actor IDELocalHistoryStore {
    static let maxFileBytes = 2_000_000
    static let defaultMaxAge: TimeInterval = 7 * 24 * 3_600
    static let defaultMaxBytes = 500_000_000

    let directory: URL
    private(set) var events: [IDELocalHistoryEvent] = []
    /// The newest known content hash of each path (`nil` once deleted).
    private var known: [String: String?] = [:]
    /// An event is in ``events`` that could not be written; the next write puts down all of them.
    private var indexIsBehind = false
    private let fileManager = FileManager.default

    private var indexURL: URL { directory.appendingPathComponent("index.jsonl") }
    private var objectsURL: URL { directory.appendingPathComponent("objects", isDirectory: true) }

    init(directory: URL) {
        self.directory = directory
        let loaded = Self.loadIndex(directory.appendingPathComponent("index.jsonl"))
        events = loaded
        for event in loaded { known[event.path] = .some(event.after) }
    }

    // MARK: - Recording

    /// Files that are not worth keeping revisions of: version control data and build output.
    static func isStorable(path: String, text: String?) -> Bool {
        let skipped: Set<String> = [".git", ".gradle", ".idea", ".build", "node_modules", "build", "target", "out", "DerivedData", ".svn", ".hg"]
        if path.split(separator: "/").dropLast().contains(where: { skipped.contains(String($0)) }) { return false }
        guard let text else { return true }
        return text.utf8.count <= maxFileBytes && !text.utf8.contains(0)
    }

    /// Records that `path` now has `text` (`nil`: it was deleted). Nothing is recorded when that is what
    /// is already known, so saving an unchanged file adds nothing. When the file has no history yet and the
    /// caller knows what it held just before (`assumingBefore`), that becomes its starting point first, so the
    /// change has a left side. Returns the event, if there was one.
    @discardableResult
    func record(
        path: String, text: String?, source: IDELocalHistorySource, group: UUID? = nil, label: String? = nil,
        assumingBefore prior: String? = nil, at time: Date = Date()
    ) -> IDELocalHistoryEvent? {
        guard Self.isStorable(path: path, text: text) else { return nil }
        if known[path] == nil, let prior, Self.isStorable(path: path, text: prior) {
            record(path: path, text: prior, source: .baseline, at: time.addingTimeInterval(-0.001))
        }
        // A revision whose text could not be written (a full disk) could never be opened or restored, so it is
        // not listed. Nothing is remembered about it either: the next save tries again.
        let after = text.flatMap(store)
        if text != nil, after == nil { return nil }
        let isKnown = known[path] != nil
        let before: String? = known[path] ?? nil
        if label == nil, isKnown, before == after { return nil }
        let event = IDELocalHistoryEvent(time: time, path: path, before: before, after: after, source: source, group: group, label: label)
        events.append(event)
        known[path] = .some(after)
        appendToIndex(event)
        return event
    }

    /// The starting point of a file: recorded only if nothing is known about it yet.
    @discardableResult
    func recordBaseline(path: String, text: String, at time: Date = Date()) -> Bool {
        guard known[path] == nil else { return false }
        return record(path: path, text: text, source: .baseline, at: time) != nil
    }

    /// Pins the current revision of a file with a name.
    @discardableResult
    func putLabel(path: String, name: String, text: String, at time: Date = Date()) -> IDELocalHistoryEvent? {
        record(path: path, text: text, source: .label, label: name, at: time)
    }

    // MARK: - Reading

    /// A file's revisions, newest first.
    func events(forPath path: String) -> [IDELocalHistoryEvent] {
        events.filter { $0.path == path }.reversed()
    }

    /// Revisions of `folder` and of files inside it, newest first. `src` does not include `src2`.
    func events(under folder: String) -> [IDELocalHistoryEvent] {
        let prefix = folder.hasSuffix("/") ? folder : folder + "/"
        return events.filter { $0.path == folder || $0.path.hasPrefix(prefix) }.reversed()
    }

    /// Every event since `date`, newest first.
    func recentEvents(since date: Date = .distantPast, limit: Int = 500) -> [IDELocalHistoryEvent] {
        Array(events.reversed().prefix { $0.time >= date }.prefix(limit))
    }

    func hasHistory(forPath path: String) -> Bool { known[path] != nil }

    func content(of hash: String) -> String? {
        guard let data = try? Data(contentsOf: objectsURL.appendingPathComponent(hash)),
              let plain = try? (data as NSData).decompressed(using: .lzfse) as Data
        else { return nil }
        return String(data: plain, encoding: .utf8)
    }

    /// The text of a file at an event: what it was after, or before when `before` is asked for.
    func text(of event: IDELocalHistoryEvent, before: Bool = false) -> String? {
        (before ? event.before : event.after).flatMap(content(of:))
    }

    // MARK: - Keeping it small

    /// Drops revisions older than `maxAge` (named ones stay) and then the oldest unnamed ones until the
    /// stored texts fit in `maxBytes`, and deletes every text nothing refers to. Returns how many events went.
    @discardableResult
    func prune(now: Date = Date(), maxAge: TimeInterval = defaultMaxAge, maxBytes: Int = defaultMaxBytes) -> Int {
        let originalCount = events.count
        let cutoff = now.addingTimeInterval(-maxAge)
        events.removeAll { $0.time < cutoff && $0.label == nil }

        var sizes = objectSizes()
        // How many events use each text: a text goes with its last event, without a recount per event.
        var uses: [String: Int] = [:]
        for event in events { for hash in [event.before, event.after] { if let hash { uses[hash, default: 0] += 1 } } }
        var total = uses.keys.reduce(0) { $0 + (sizes[$1] ?? 0) }
        if total > maxBytes {
            events.removeAll { event in
                guard total > maxBytes, event.label == nil else { return false }
                for hash in [event.before, event.after] {
                    guard let hash, let count = uses[hash] else { continue }
                    uses[hash] = count > 1 ? count - 1 : nil
                    if count == 1 { total -= sizes[hash] ?? 0 }
                }
                return true
            }
        }
        for (hash, _) in sizes where uses[hash] == nil {
            try? fileManager.removeItem(at: objectsURL.appendingPathComponent(hash))
            sizes[hash] = nil
        }
        known = [:]
        for event in events { known[event.path] = .some(event.after) }
        if events.count != originalCount { rewriteIndex() }
        return originalCount - events.count
    }

    func clear() {
        events = []
        known = [:]
        try? fileManager.removeItem(at: directory)
    }

    /// What the stored texts take on disk.
    func storedBytes() -> Int { objectSizes().values.reduce(0, +) }

    // MARK: - Disk

    /// Keeps `text` and returns its hash, or nil when it could not be written.
    private func store(_ text: String) -> String? {
        let hash = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        let file = objectsURL.appendingPathComponent(hash)
        guard !fileManager.fileExists(atPath: file.path) else { return hash }
        try? fileManager.createDirectory(at: objectsURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        do {
            try ((Data(text.utf8) as NSData).compressed(using: .lzfse) as Data).write(to: file, options: .atomic)
        } catch {
            Logger(subsystem: "com.umbra.editor", category: "local-history")
                .error("Could not keep a revision: \(error.localizedDescription)")
            return nil
        }
        try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return hash
    }

    private func objectSizes() -> [String: Int] {
        guard let names = try? fileManager.contentsOfDirectory(atPath: objectsURL.path) else { return [:] }
        var sizes: [String: Int] = [:]
        for name in names {
            sizes[name] = (try? fileManager.attributesOfItem(atPath: objectsURL.appendingPathComponent(name).path)[.size] as? Int) ?? 0
        }
        return sizes
    }

    private static func loadIndex(_ file: URL) -> [IDELocalHistoryEvent] {
        guard let data = try? Data(contentsOf: file) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        // A half-written last line (a crash) is skipped.
        return data.split(separator: UInt8(ascii: "\n")).compactMap { try? decoder.decode(IDELocalHistoryEvent.self, from: Data($0)) }
    }

    /// Adds one line, so a save costs one line however long the history is. A write cut short (a crash,
    /// a full disk) can only tear the last line: the next one starts on a line of its own and
    /// `loadIndex` skips the torn one.
    private func appendToIndex(_ event: IDELocalHistoryEvent) {
        guard !indexIsBehind, let line = indexLine(event), let file = try? FileHandle(forUpdating: indexURL) else {
            rewriteIndex()
            return
        }
        defer { try? file.close() }
        do {
            var data = Data()
            let end = try file.seekToEnd()
            if end > 0 {
                try file.seek(toOffset: end - 1)
                if try file.read(upToCount: 1) != Self.newline { data.append(Self.newline) }
            }
            data.append(line)
            try file.write(contentsOf: data)
        } catch {
            indexIsBehind = true
        }
    }

    private static let newline = Data([UInt8(ascii: "\n")])

    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private func indexLine(_ event: IDELocalHistoryEvent) -> Data? {
        (try? encoder.encode(event)).map { $0 + Self.newline }
    }

    /// Writes every event again: the first one, after pruning, or after an event could not be added.
    private func rewriteIndex() {
        var data = Data()
        for event in events {
            if let line = indexLine(event) { data.append(line) }
        }
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        do {
            try data.write(to: indexURL, options: .atomic)
            indexIsBehind = false
            // Only what was just written: after a failure something else may be in the index's place.
            try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: indexURL.path)
        } catch {
            indexIsBehind = true
        }
    }
}
