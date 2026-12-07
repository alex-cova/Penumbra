import Foundation
import Testing
@testable import JavaIntelligence

/// The byte map behind native selection across console viewports: every decoded line knows the
/// raw bytes it came from, and any range can be decoded or exported without loading the log.
struct GradleSessionLogSelectionTests {
    @Test func interleavedStreamsKeepTheirOwnRawRuns() async throws {
        try await withLog { log in
            try log.append(Data("ab".utf8), stream: .stdout)      // 0..<2
            try log.append(Data("XY\n".utf8), stream: .stderr)    // 2..<5
            try log.append(Data("cd\n".utf8), stream: .stdout)    // 5..<8
            let lines = try log.displaySourceLines(in: 0..<8)
            #expect(lines.map(\.text) == ["XY", "abcd"])
            let error = lines[0].source
            #expect(error.rawRange == 2..<5)
            #expect(error.isTerminated)
            #expect(error.segments.map(\.rawStart) == [2])
            let output = lines[1].source
            #expect(output.rawRange == 0..<8)
            #expect(output.segments.map(\.rawStart) == [0, 5])
            #expect(output.segments.map(\.textOffset) == [0, 2])
            // A start before "c" is the byte of "c"; an end after "b" is the byte after "b".
            #expect(output.rawOffset(atKept: 2, edge: .start) == 5)
            #expect(output.rawOffset(atKept: 2, edge: .end) == 2)
            #expect(output.rawOffset(atKept: 0, edge: .start) == 0)
            #expect(output.rawOffset(atKept: 4, edge: .end) == 7)
            #expect(output.keptOffset(atRaw: 3) == 2)
            #expect(output.keptOffset(atRaw: 6) == 3)
            #expect(output.keptOffset(atRaw: 99) == 4)
        }
    }

    @Test func escapesAreInTheRawRangeButNotInTheText() async throws {
        try await withLog { log in
            try log.append(Data("\u{1B}[31mred\u{1B}[0m\n".utf8), stream: .stdout)
            let line = try #require(try log.displaySourceLines(in: 0..<log.snapshot.bytes).first)
            #expect(line.text == "red")
            #expect(line.source.segments.map(\.rawStart) == [5])
            #expect(line.source.rawRange == 0..<log.snapshot.bytes)
            // Selecting the whole line from its start keeps the leading escape.
            #expect(line.source.rawOffset(atKept: 0, edge: .start) == 0)
            // Selecting up to the end of the text stops before the trailing reset.
            #expect(line.source.rawOffset(atKept: 3, edge: .end) == 8)
        }
    }

    @Test func carriageReturnOverwriteDropsTheOverwrittenRun() async throws {
        try await withLog { log in
            try log.append(Data("abc\rxy\n".utf8), stream: .stdout)
            let line = try #require(try log.displaySourceLines(in: 0..<7).first)
            #expect(line.text == "xy")
            #expect(line.source.segments.map(\.rawStart) == [4])
            #expect(line.source.rawRange == 0..<7)
        }
    }

    @Test func aCharacterSplitAcrossChunksAndACheckpointDecodesOnce() async throws {
        try await withLog { log in
            // 16,000 bytes of short lines, then 383 bytes and the first byte of "é" (U+00E9):
            // the second byte is the first one past the 16 KiB display checkpoint.
            let prefix = Data(Array(repeating: String(repeating: "a", count: 999) + "\n", count: 16).joined().utf8)
            let stride = 16 * 1024
            try log.append(prefix + Data(repeating: 0x62, count: 383) + Data([0xC3]), stream: .stdout)
            try log.append(Data([0xA9]) + Data("z\n".utf8), stream: .stdout)
            let end = log.snapshot.bytes
            let lines = try log.displaySourceLines(in: 0..<end)
            let last = try #require(lines.last)
            #expect(lines.count == 17)
            #expect(last.text == String(repeating: "b", count: 383) + "éz")
            #expect(last.source.isExact)
            #expect(last.source.segments.count == 1)
            #expect(last.source.rawOffset(atKept: 385, edge: .start) == UInt64(stride + 1))
            // A window that starts in the middle of the character drops the orphaned byte.
            let tail = try log.displaySourceLines(in: UInt64(stride)..<end)
            #expect(tail.map(\.text) == ["z"])
            #expect(tail[0].source.rawRange == UInt64(stride)..<end)
            var text = ""
            _ = try log.displayText(in: UInt64(stride)..<end, limit: .max) { text += $0 }
            #expect(text == "z\n")
        }
    }

    @Test func anEscapeSplitAtAPageBoundaryStaysHidden() async throws {
        try await withLog { log in
            let stride = 16 * 1024
            try log.append(Data(repeating: 0x61, count: stride - 2) + Data([0x1B, 0x5B]), stream: .stdout)
            try log.append(Data("31mtext\u{1B}[0m\n".utf8), stream: .stdout)
            let end = log.snapshot.bytes
            let lines = try log.displaySourceLines(in: UInt64(stride)..<end)
            #expect(lines.map(\.text) == ["text"])
            var text = ""
            let truncated = try log.displayText(in: UInt64(stride)..<end, limit: 1 << 20) { text += $0 }
            #expect(!truncated)
            #expect(text == "text\n")
        }
    }

    @Test func decodedTextOverManyWindowsEqualsTheOriginal() async throws {
        try await withLog { log in
            var original = ""
            var number = 0
            while original.utf8.count < 700 * 1024 {
                original += "line \(number) é ünïcode\n"
                number += 1
            }
            let data = Data(original.utf8)
            var cursor = 0
            // Chunks of an awkward size so characters and lines straddle every boundary.
            while cursor < data.count {
                let next = min(data.count, cursor + 9_973)
                try log.append(data.subdata(in: cursor..<next), stream: .stdout)
                cursor = next
            }
            var text = ""
            let truncated = try log.displayText(in: 0..<log.snapshot.bytes, limit: .max) { text += $0 }
            #expect(!truncated)
            #expect(text == original)

            // Any interior range starts at its first whole character and ends at its last byte.
            let lower = UInt64(300_001), upper = UInt64(520_003)
            var part = ""
            _ = try log.displayText(in: lower..<upper, limit: .max) { part += $0 }
            let slice = String(decoding: data[Int(lower)..<Int(upper)], as: UTF8.self)
            #expect(slice.hasSuffix(part.suffix(100)))
            #expect(part.utf8.count >= slice.utf8.count - 4)
        }
    }

    @Test func theLimitStopsBeforeReadingTheRest() async throws {
        try await withLog { log in
            let block = Data(repeating: 0x78, count: 1023) + Data("\n".utf8)
            for _ in 0..<2_048 { try log.append(block, stream: .stdout) }   // 2 MiB
            var produced = 0
            let truncated = try log.displayText(in: 0..<log.snapshot.bytes, limit: 100 * 1024) {
                produced += $0.utf8.count
            }
            #expect(truncated)
            #expect(produced <= 100 * 1024)
        }
    }

    @Test func aLongLineCopiesWithoutTheDisplaySplit() async throws {
        try await withLog { log in
            try log.append(Data(repeating: 0x78, count: 5_000) + Data("\nnext\n".utf8), stream: .stdout)
            let end = log.snapshot.bytes
            #expect(try log.displaySourceLines(in: 0..<end).count == 3)
            var text = ""
            _ = try log.displayText(in: 0..<end, limit: .max) { text += $0 }
            #expect(text == String(repeating: "x", count: 5_000) + "\nnext\n")
        }
    }

    @Test func exportingARangeIsByteIdentical() async throws {
        try await withLog { log in
            var bytes = Data()
            for index in 0..<4_000 {
                let chunk = Data("\u{1B}[3\(index % 8)mrow \(index) é\r\n".utf8)
                bytes += chunk
                try log.append(chunk, stream: index % 3 == 0 ? .stderr : .stdout)
            }
            let destination = log.directory.deletingLastPathComponent().appendingPathComponent("range.bin")
            try log.export(range: 1_234..<51_234, to: destination)
            #expect(try Data(contentsOf: destination) == bytes.subdata(in: 1_234..<51_234))
            // A range past the committed end is clamped, and an empty one writes an empty file.
            try log.export(range: UInt64(bytes.count - 10)..<UInt64(bytes.count + 500), to: destination)
            #expect(try Data(contentsOf: destination) == bytes.suffix(10))
            try log.export(range: 7..<7, to: destination)
            #expect(try Data(contentsOf: destination).isEmpty)
        }
    }

    private func withLog(_ action: (GradleSessionLog) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await action(try GradleSessionLog(directory: root.appendingPathComponent("session")))
    }
}
