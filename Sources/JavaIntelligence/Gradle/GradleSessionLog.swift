import Darwin
import Foundation

/// One decoded console line and the map back to the raw bytes that produced it. A selection in the
/// rendered text is converted to an exact byte range of the log through this map.
public struct GradleDisplayLine: Sendable, Equatable {
    /// A run of kept bytes that is contiguous in the raw log. `textOffset` counts kept bytes of this
    /// line, so it is a UTF-8 offset into `text` when the line was valid UTF-8 (`Source.isExact`).
    public struct Segment: Sendable, Equatable {
        public let textOffset: Int
        public let rawStart: UInt64
        public fileprivate(set) var count: Int
    }

    public struct Source: Sendable, Equatable {
        public let segments: [Segment]
        /// Every raw byte the line consumed: leading escapes, the text, trailing escapes and the
        /// terminator when `isTerminated`.
        public let rawRange: Range<UInt64>
        /// False for a line the console split at its display width and for a range that ended mid-line.
        public let isTerminated: Bool
        public let keptCount: Int
        /// False when invalid UTF-8 made `text` differ in length from the kept bytes.
        public let isExact: Bool

        public enum Edge: Sendable { case start, end }

        /// The raw offset of the boundary before kept byte `offset`: for a selection start it is the
        /// first byte of the character at `offset`, for an end the byte after the previous one.
        public func rawOffset(atKept offset: Int, edge: Edge) -> UInt64 {
            guard keptCount > 0, offset > 0 else { return rawRange.lowerBound }
            if offset >= keptCount, let last = segments.last { return last.rawStart + UInt64(last.count) }
            let target = edge == .start ? offset : offset - 1
            for segment in segments where target >= segment.textOffset && target < segment.textOffset + segment.count {
                let raw = segment.rawStart + UInt64(target - segment.textOffset)
                return edge == .start ? raw : raw + 1
            }
            return rawRange.upperBound
        }

        /// The kept-byte offset nearest to a raw offset; a byte in an escape or a gap maps to the
        /// next character.
        public func keptOffset(atRaw raw: UInt64) -> Int {
            for segment in segments {
                if raw <= segment.rawStart { return segment.textOffset }
                if raw < segment.rawStart + UInt64(segment.count) { return segment.textOffset + Int(raw - segment.rawStart) }
            }
            return keptCount
        }
    }

    public let stream: GradleOutputLine.Stream
    public let text: String
    public let source: Source
}

/// A sequential byte log and a fixed-width, stream-tagged index. Readers open independent
/// descriptors and only access ranges committed to both files.
public final class GradleSessionLog: @unchecked Sendable {
    public struct Snapshot: Sendable, Equatable {
        public fileprivate(set) var bytes: UInt64 = 0
        public fileprivate(set) var records: UInt64 = 0
    }

    public struct WriteFailure: LocalizedError, Sendable {
        public let stream: GradleOutputLine.Stream
        public let directory: URL
        public let reason: String

        public var errorDescription: String? {
            "Gradle log is incomplete. Writing \(stream == .stdout ? "stdout" : "stderr") failed: \(reason)"
        }
    }

    public let directory: URL
    private let removeOnClose: Bool
    private let raw: FileHandle
    private let index: FileHandle
    private let displayIndex: FileHandle?
    private let writeLock = NSLock()
    private let snapshotLock = NSLock()
    private var committed = Snapshot()
    private var displayState = DisplayState()
    private static let displayStride: UInt64 = 16 * 1024
    private static let pageSize: UInt64 = 64 * 1024
    private let pages: NSCache<NSNumber, NSData> = {
        let cache = NSCache<NSNumber, NSData>()
        cache.countLimit = 128
        cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()

    public init(directory: URL, removeOnClose: Bool = false) throws {
        self.directory = directory
        self.removeOnClose = removeOnClose
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let rawURL = directory.appendingPathComponent("console.raw")
        let indexURL = directory.appendingPathComponent("console.index")
        try Data().write(to: rawURL, options: .withoutOverwriting)
        try Data().write(to: indexURL, options: .withoutOverwriting)
        let displayURL = directory.appendingPathComponent("console.display-index")
        try Data().write(to: displayURL, options: .withoutOverwriting)
        raw = try FileHandle(forWritingTo: rawURL)
        index = try FileHandle(forWritingTo: indexURL)
        displayIndex = try FileHandle(forWritingTo: displayURL)
    }

    /// Reopens a finished or interrupted log at the last fully indexed byte.
    public init(reading directory: URL) throws {
        self.directory = directory
        removeOnClose = false
        raw = try FileHandle(forReadingFrom: directory.appendingPathComponent("console.raw"))
        index = try FileHandle(forReadingFrom: directory.appendingPathComponent("console.index"))
        displayIndex = nil
        let recordCount = try index.seekToEnd() / 17
        if recordCount > 0 {
            try index.seek(toOffset: (recordCount - 1) * 17 + 8)
            guard let bytes = try index.read(upToCount: 8), bytes.count == 8 else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let end = bytes.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) }
            guard end <= (try raw.seekToEnd()) else { throw CocoaError(.fileReadCorruptFile) }
            committed = Snapshot(bytes: end, records: recordCount)
        }
    }

    deinit {
        try? raw.close()
        try? index.close()
        try? displayIndex?.close()
        if removeOnClose { try? FileManager.default.removeItem(at: directory) }
    }

    public var snapshot: Snapshot { snapshotLock.withLock { committed } }

    public func append(_ data: Data, stream: GradleOutputLine.Stream) throws {
        guard !data.isEmpty else { return }
        try writeLock.withLock {
            do {
                let current = snapshot
                let end = current.bytes + UInt64(data.count)
                var record = Data()
                for value in [current.bytes, end] {
                    var littleEndian = value.littleEndian
                    withUnsafeBytes(of: &littleEndian) { record.append(contentsOf: $0) }
                }
                record.append(stream == .stdout ? 0 : 1)
                try raw.write(contentsOf: data)
                try writeDisplayCheckpoints(data, startingAt: current.bytes, stream: stream)
                try index.write(contentsOf: record)
                snapshotLock.withLock {
                    committed = Snapshot(bytes: end, records: current.records + 1)
                }
            } catch {
                throw WriteFailure(stream: stream, directory: directory, reason: error.localizedDescription)
            }
        }
    }

    private func writeDisplayCheckpoints(_ data: Data, startingAt start: UInt64, stream: GradleOutputLine.Stream) throws {
        guard let displayIndex else { return }
        var offset = start
        var checkpoints = Data()
        data.withUnsafeBytes { bytes in
            var cursor = 0
            while cursor < bytes.count {
                let distance = Int(Self.displayStride - offset % Self.displayStride)
                let count = min(distance, bytes.count - cursor)
                let end = cursor + count
                displayState.advance(UnsafeRawBufferPointer(rebasing: bytes[cursor..<end]), stream: stream)
                cursor = end
                offset += UInt64(count)
                if count == distance {
                    checkpoints.append(displayState.stdout.rawValue)
                    checkpoints.append(displayState.stderr.rawValue)
                }
            }
        }
        if !checkpoints.isEmpty { try displayIndex.write(contentsOf: checkpoints) }
    }

    /// Decodes a display window without exposing escape fragments at arbitrary byte offsets.
    /// Older history has no checkpoints and retains the bounded, page-local decoding behavior.
    public func displayLines(in range: Range<UInt64>) throws -> [GradleOutputLine] {
        try displaySourceLines(in: range).map { GradleOutputLine(stream: $0.stream, text: $0.text) }
    }

    /// The same decoding as ``displayLines(in:)``, with each line's map back to the raw bytes that
    /// produced it, so a selection in the rendered text is an exact byte range of the log.
    public func displaySourceLines(in range: Range<UInt64>) throws -> [GradleDisplayLine] {
        guard !range.isEmpty else { return [] }
        let lower = min(range.lowerBound, snapshot.bytes)
        var (stdout, stderr) = try displayDecoders(at: lower, tracksSource: true)
        var lines: [GradleDisplayLine] = []
        for (stream, start, data) in try readChunks(range) {
            if stream == .stdout { stdout.append(data, stream: stream, at: start, to: &lines) }
            else { stderr.append(data, stream: stream, at: start, to: &lines) }
        }
        stdout.finish(stream: .stdout, to: &lines)
        stderr.finish(stream: .stderr, to: &lines)
        return lines
    }

    /// Streams the decoded text of any byte range in bounded pieces, keeping the escape and UTF-8
    /// state across read windows. Lines end with `\n` where the log had one; a long line that the
    /// console splits for display stays one line here. Returns true when `limit` UTF-8 bytes were
    /// reached first, in which case nothing past the limit was produced.
    public func displayText(in range: Range<UInt64>, limit: Int, _ piece: (String) throws -> Void) throws -> Bool {
        let upper = min(range.upperBound, snapshot.bytes)
        var position = min(range.lowerBound, snapshot.bytes)
        guard position < upper else { return false }
        var (stdout, stderr) = try displayDecoders(at: position, tracksSource: false)
        var produced = 0

        func emit(_ lines: [GradleDisplayLine]) throws -> Bool {
            for line in lines {
                let text = line.source.isTerminated ? line.text + "\n" : line.text
                produced += text.utf8.count
                if produced > limit { return true }
                try piece(text)
            }
            return false
        }

        while position < upper {
            try Task.checkCancellation()
            let next = min(position + 256 * 1024, upper)
            let lines: [GradleDisplayLine] = try autoreleasepool {
                var lines: [GradleDisplayLine] = []
                for (stream, start, data) in try readChunks(position..<next) {
                    if stream == .stdout { stdout.append(data, stream: stream, at: start, to: &lines) }
                    else { stderr.append(data, stream: stream, at: start, to: &lines) }
                }
                return lines
            }
            if try emit(lines) { return true }
            position = next
        }
        var rest: [GradleDisplayLine] = []
        stdout.finish(stream: .stdout, to: &rest)
        stderr.finish(stream: .stderr, to: &rest)
        return try emit(rest)
    }

    /// Escape state at `lower`, from the display checkpoint at or before it. Without checkpoints
    /// the decoding starts clean at `lower`.
    private func displayDecoders(at lower: UInt64, tracksSource: Bool) throws -> (DisplayDecoder, DisplayDecoder) {
        let checkpoint = lower / Self.displayStride
        var state = DisplayState()
        if checkpoint == 0 {
            for (stream, _, data) in try readChunks(0..<lower) { state.advance(data, stream: stream) }
        } else if let file = try? FileHandle(forReadingFrom: directory.appendingPathComponent("console.display-index")) {
            defer { try? file.close() }
            try file.seek(toOffset: (checkpoint - 1) * 2)
            if let bytes = try file.read(upToCount: 2), bytes.count == 2,
               let stdout = Escape(rawValue: bytes[0]), let stderr = Escape(rawValue: bytes[1]) {
                state = DisplayState(stdout: stdout, stderr: stderr)
                for (stream, _, data) in try readChunks((checkpoint * Self.displayStride)..<lower) {
                    state.advance(data, stream: stream)
                }
            }
        }
        return (DisplayDecoder(escape: state.stdout, tracksSource: tracksSource),
                DisplayDecoder(escape: state.stderr, tracksSource: tracksSource))
    }

    private enum Escape: UInt8 {
        case none, start, csi, osc, oscEnd

        mutating func consume(_ byte: UInt8) -> Bool {
            switch self {
            case .none:
                guard byte == 0x1B else { return false }
                self = .start
            case .start:
                self = byte == 0x5B ? .csi : (byte == 0x5D ? .osc : .none)
            case .csi:
                if (0x40...0x7E).contains(byte) { self = .none }
            case .osc:
                if byte == 0x07 { self = .none }
                if byte == 0x1B { self = .oscEnd }
            case .oscEnd:
                self = byte == 0x5C || byte == 0x07 ? .none : .osc
            }
            return true
        }

        mutating func advance(_ bytes: UnsafeRawBufferPointer) {
            guard let base = bytes.baseAddress else { return }
            var cursor = 0
            while cursor < bytes.count {
                if self == .none {
                    guard let start = memchr(base.advanced(by: cursor), 0x1B, bytes.count - cursor) else { return }
                    cursor = base.distance(to: UnsafeRawPointer(start))
                }
                _ = consume(bytes[cursor])
                cursor += 1
            }
        }
    }

    private struct DisplayState {
        var stdout: Escape = .none
        var stderr: Escape = .none

        mutating func advance(_ bytes: Data, stream: GradleOutputLine.Stream) {
            bytes.withUnsafeBytes { advance($0, stream: stream) }
        }

        mutating func advance(_ bytes: UnsafeRawBufferPointer, stream: GradleOutputLine.Stream) {
            if stream == .stdout { stdout.advance(bytes) }
            else { stderr.advance(bytes) }
        }
    }

    private struct DisplayDecoder {
        var escape: Escape
        var tracksSource: Bool
        var line = Data()
        var segments: [GradleDisplayLine.Segment] = []
        var rawStart: UInt64?
        var consumedEnd: UInt64 = 0
        var returned = false
        var startsMidCharacter = true

        init(escape: Escape, tracksSource: Bool) {
            self.escape = escape
            self.tracksSource = tracksSource
        }

        mutating func append(
            _ bytes: Data, stream: GradleOutputLine.Stream, at base: UInt64, to lines: inout [GradleDisplayLine]
        ) {
            var offset = base
            for byte in bytes {
                defer { offset += 1 }
                if rawStart == nil { rawStart = offset }
                consumedEnd = offset + 1
                if escape.consume(byte) { continue }
                if startsMidCharacter, byte & 0xC0 == 0x80 { continue }
                startsMidCharacter = false
                if byte == 0x0D {
                    returned = true
                    continue
                }
                if byte == 0x0A {
                    emit(stream: stream, terminated: true, end: offset + 1, to: &lines)
                    returned = false
                    continue
                }
                if returned {
                    line.removeAll(keepingCapacity: true)
                    segments.removeAll(keepingCapacity: true)
                }
                if line.count >= 4096, byte & 0xC0 != 0x80 {
                    emit(stream: stream, terminated: false, end: offset, to: &lines)
                    rawStart = offset
                }
                if tracksSource {
                    if let last = segments.last, last.rawStart + UInt64(last.count) == offset,
                       last.textOffset + last.count == line.count {
                        segments[segments.count - 1].count += 1
                    } else {
                        segments.append(.init(textOffset: line.count, rawStart: offset, count: 1))
                    }
                }
                line.append(byte)
                returned = false
            }
        }

        /// Emits what is still pending when the decoded range ends mid-line.
        mutating func finish(stream: GradleOutputLine.Stream, to lines: inout [GradleDisplayLine]) {
            guard !line.isEmpty else { return }
            emit(stream: stream, terminated: false, end: consumedEnd, to: &lines)
        }

        private mutating func emit(
            stream: GradleOutputLine.Stream, terminated: Bool, end: UInt64, to lines: inout [GradleDisplayLine]
        ) {
            let text = String(decoding: line, as: UTF8.self)
            let source = GradleDisplayLine.Source(
                segments: segments, rawRange: (rawStart ?? end)..<end, isTerminated: terminated,
                keptCount: line.count, isExact: text.utf8.count == line.count
            )
            lines.append(GradleDisplayLine(stream: stream, text: text, source: source))
            line.removeAll(keepingCapacity: true)
            segments.removeAll(keepingCapacity: true)
            rawStart = nil
        }
    }

    /// Returns a bounded window using an absolute byte offset and a binary search on disk.
    public func read(_ range: Range<UInt64>) throws -> [(GradleOutputLine.Stream, Data)] {
        try readChunks(range).map { ($0.0, $0.2) }
    }

    /// Like ``read(_:)``, with the absolute offset of each chunk's first byte.
    func readChunks(_ range: Range<UInt64>) throws -> [(GradleOutputLine.Stream, UInt64, Data)] {
        let snapshot = snapshot
        let lower = min(range.lowerBound, snapshot.bytes)
        let upper = min(range.upperBound, snapshot.bytes)
        guard lower < upper else { return [] }
        guard upper - lower <= 256 * 1024 else { throw CocoaError(.fileReadTooLarge) }
        let payload = try FileHandle(forReadingFrom: directory.appendingPathComponent("console.raw"))
        let records = try FileHandle(forReadingFrom: directory.appendingPathComponent("console.index"))
        defer { try? payload.close(); try? records.close() }

        func record(at row: UInt64) throws -> (start: UInt64, end: UInt64, stream: GradleOutputLine.Stream) {
            try records.seek(toOffset: row * 17)
            guard let bytes = try records.read(upToCount: 17), bytes.count == 17 else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return bytes.withUnsafeBytes {
                (UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: 0, as: UInt64.self)),
                 UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: 8, as: UInt64.self)),
                 $0[16] == 0 ? .stdout : .stderr)
            }
        }

        var start = UInt64.zero
        var end = snapshot.records
        while start < end {
            let middle = start + (end - start) / 2
            if try record(at: middle).end <= lower { start = middle + 1 } else { end = middle }
        }
        let window = try rawWindow(lower..<upper, file: payload, committed: snapshot.bytes)
        var chunks: [(GradleOutputLine.Stream, UInt64, Data)] = []
        for row in start..<snapshot.records {
            let item = try record(at: row)
            guard item.start < upper else { break }
            let start = Int(max(lower, item.start) - lower)
            let end = Int(min(upper, item.end) - lower)
            chunks.append((item.stream, max(lower, item.start), window.subdata(in: start..<end)))
        }
        return chunks
    }

    private func rawWindow(_ range: Range<UInt64>, file: FileHandle, committed: UInt64) throws -> Data {
        var window = Data()
        window.reserveCapacity(Int(range.count))
        var position = range.lowerBound
        while position < range.upperBound {
            let start = position - (position % Self.pageSize)
            let key = NSNumber(value: start)
            let page: Data
            if let saved = pages.object(forKey: key) {
                page = saved as Data
            } else {
                try file.seek(toOffset: start)
                let size = Int(min(committed - start, Self.pageSize))
                guard let data = try file.read(upToCount: size), data.count == size else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                if size == Self.pageSize { pages.setObject(data as NSData, forKey: key, cost: size) }
                page = data
            }
            let end = min(range.upperBound, start + UInt64(page.count))
            window.append(page[Int(position - start)..<Int(end - start)])
            position = end
        }
        return window
    }

    /// Searches a snapshot with overlap so matches can straddle read boundaries.
    public func find(_ text: String, from start: UInt64 = 0) throws -> Range<UInt64>? {
        let needle = Data(text.utf8)
        guard !needle.isEmpty, needle.count <= 4096 else { return nil }
        let end = snapshot.bytes
        let file = try FileHandle(forReadingFrom: directory.appendingPathComponent("console.raw"))
        defer { try? file.close() }
        var offset = min(start, end)
        var overlap = Data()
        try file.seek(toOffset: offset)
        while offset < end {
            try Task.checkCancellation()
            let match: Range<UInt64>? = try autoreleasepool {
                guard let data = try file.read(upToCount: Int(min(256 * 1024, end - offset))), !data.isEmpty else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                let window = overlap + data
                if let match = window.range(of: needle) {
                    let base = offset - UInt64(overlap.count)
                    return (base + UInt64(match.lowerBound))..<(base + UInt64(match.upperBound))
                }
                overlap = Data(window.suffix(needle.count - 1))
                offset += UInt64(data.count)
                return nil
            }
            if let match { return match }
        }
        return nil
    }

    /// Exports the merged bytes exactly as recorded, without decoding or loading the file at once.
    public func export(to destination: URL) throws {
        try export(range: 0..<snapshot.bytes, to: destination)
    }

    /// Exports exactly the raw bytes of `range` (clamped to what is committed), in bounded reads.
    public func export(range: Range<UInt64>, to destination: URL) throws {
        let committed = snapshot.bytes
        let lower = min(range.lowerBound, committed)
        let upper = min(range.upperBound, committed)
        let source = try FileHandle(forReadingFrom: directory.appendingPathComponent("console.raw"))
        defer { try? source.close() }
        try source.seek(toOffset: lower)
        let staging = destination.deletingLastPathComponent().appendingPathComponent(".\(UUID()).gradle-export")
        defer { try? FileManager.default.removeItem(at: staging) }
        try Data().write(to: staging, options: .withoutOverwriting)
        let output = try FileHandle(forWritingTo: staging)
        defer { try? output.close() }
        var remaining = upper - lower
        while remaining > 0 {
            try Task.checkCancellation()
            remaining -= try autoreleasepool {
                guard let data = try source.read(upToCount: Int(min(remaining, 256 * 1024))), !data.isEmpty else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                try output.write(contentsOf: data)
                return UInt64(data.count)
            }
        }
        try output.close()
        if FileManager.default.fileExists(atPath: destination.path) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: staging)
        } else {
            try FileManager.default.moveItem(at: staging, to: destination)
        }
    }
}
