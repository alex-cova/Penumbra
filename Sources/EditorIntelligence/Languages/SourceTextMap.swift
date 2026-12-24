import Foundation

/// UTF-8 bytes of one source buffer and the line starts that turn tree-sitter's byte offsets
/// into UTF-16 positions. Built in one pass so a later lookup is a binary search plus one line.
public struct SourceTextMap: Sendable {
    public let source: String
    public let utf8: [UInt8]
    public let utf16Length: Int
    private let lineStarts: [(byte: Int, utf16: Int)]

    public init(_ source: String) {
        self.source = source
        utf8 = Array(source.utf8)
        var utf16 = 0
        var lines: [(byte: Int, utf16: Int)] = [(0, 0)]
        utf8.withUnsafeBufferPointer { bytes in
            var index = 0
            while index < bytes.count {
                let byte = bytes[index]
                index += 1
                if byte > 0x0D, byte < 0x80 {
                    utf16 += 1
                } else if byte == 0x0A {
                    utf16 += 1
                    lines.append((index, utf16))
                } else if byte == 0x0D {
                    utf16 += 1
                    if index < bytes.count, bytes[index] == 0x0A {
                        index += 1
                        utf16 += 1
                    }
                    lines.append((index, utf16))
                } else {
                    utf16 += Self.utf16Units(startingAt: byte)
                }
            }
        }
        utf16Length = utf16
        lineStarts = lines
    }

    /// The UTF-16 units of the character whose first UTF-8 byte is `byte`; 0 for a continuation byte.
    @inline(__always)
    private static func utf16Units(startingAt byte: UInt8) -> Int {
        if byte < 0x80 { return 1 }
        if byte < 0xC0 { return 0 }
        return byte < 0xF0 ? 1 : 2
    }

    public func text(bytes: Range<Int>) -> String {
        let lower = max(0, min(bytes.lowerBound, utf8.count))
        let upper = max(lower, min(bytes.upperBound, utf8.count))
        return String(decoding: utf8[lower..<upper], as: UTF8.self)
    }

    public func position(atByte byte: Int) -> TextPosition {
        let byte = max(0, min(byte, utf8.count))
        let lineIndex = lineIndex(byte: byte)
        let line = lineStarts[lineIndex]
        let utf16 = utf16Offset(onLine: line, byte: byte)
        return TextPosition(line: lineIndex, column: utf16 - line.utf16, utf16Offset: utf16)
    }

    /// The byte at `column` UTF-8 bytes into the zero-based `line`, clamped to that line. This is
    /// the column a Swift compiler diagnostic names.
    public func byteOffset(line: Int, utf8Column column: Int) -> Int? {
        guard line >= 0, line < lineStarts.count else { return nil }
        let start = lineStarts[line].byte
        let end = line + 1 < lineStarts.count ? lineStarts[line + 1].byte : utf8.count
        return min(start + max(0, column), end)
    }

    public func position(utf16: Int) -> TextPosition {
        position(atByte: byteOffset(utf16: utf16))
    }

    public func byteOffset(utf16 target: Int) -> Int {
        let target = max(0, min(target, utf16Length))
        let lineIndex = lineIndex(utf16: target)
        let line = lineStarts[lineIndex]
        return byteOffset(onLine: line, utf16: target)
    }

    public func range(bytes: Range<Int>) -> TextRange {
        TextRange(start: position(atByte: bytes.lowerBound), end: position(atByte: bytes.upperBound))
    }

    public func utf16Range(bytes: Range<Int>) -> Range<Int> {
        let start = position(atByte: bytes.lowerBound).utf16Offset
        let end = position(atByte: bytes.upperBound).utf16Offset
        return start..<max(start, end)
    }

    /// The line holding `offset`, without its line break, and the identifier's column on that line.
    public func lineContents(containingUTF16 offset: Int) -> (text: String, line: Int, column: Int) {
        let clamped = max(0, min(offset, utf16Length))
        let lineIndex = lineIndex(utf16: clamped)
        let content = contentBytes(ofLine: lineIndex)
        // The bytes come from a `String`, so they are valid.
        // swiftlint:disable:next optional_data_string_conversion
        return (String(decoding: utf8[content], as: UTF8.self), lineIndex, clamped - lineStarts[lineIndex].utf16)
    }

    /// The bytes of a line without its line break.
    private func contentBytes(ofLine index: Int) -> Range<Int> {
        let start = lineStarts[index].byte
        var end = index + 1 < lineStarts.count ? lineStarts[index + 1].byte : utf8.count
        if end > start, utf8[end - 1] == 0x0A { end -= 1 }
        if end > start, utf8[end - 1] == 0x0D { end -= 1 }
        return start..<end
    }

    /// Strict UTF-16 position conversion for server results. Excludes line delimiters and
    /// rejects offsets inside surrogate pairs.
    public func utf16Offset(line: Int, column: Int) -> Int? {
        guard lineStarts.indices.contains(line), column >= 0 else { return nil }
        let start = lineStarts[line]
        let content = contentBytes(ofLine: line)
        guard column <= utf16Length - start.utf16 else { return nil }
        let target = start.utf16 + column
        // Rounds an offset inside a surrogate pair up, so mapping it back gives another one.
        let byte = byteOffset(onLine: start, utf16: target)
        guard byte <= content.upperBound, utf16Offset(onLine: start, byte: byte) == target else { return nil }
        return target
    }

    private func lineIndex(byte: Int) -> Int {
        var low = 0
        var high = lineStarts.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if lineStarts[mid].byte <= byte { low = mid } else { high = mid - 1 }
        }
        return low
    }

    private func lineIndex(utf16: Int) -> Int {
        var low = 0
        var high = lineStarts.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if lineStarts[mid].utf16 <= utf16 { low = mid } else { high = mid - 1 }
        }
        return low
    }

    /// The offset of the character `target` is in; a byte inside one, or between CR and LF, gives its start.
    private func utf16Offset(onLine line: (byte: Int, utf16: Int), byte target: Int) -> Int {
        utf8.withUnsafeBufferPointer { bytes in
            var target = target
            if target > line.byte, target < bytes.count {
                if bytes[target] == 0x0A, bytes[target - 1] == 0x0D {
                    target -= 1
                } else {
                    while target > line.byte, bytes[target] & 0xC0 == 0x80 { target -= 1 }
                }
            }
            var utf16 = line.utf16
            var index = line.byte
            while index < target {
                utf16 += Self.utf16Units(startingAt: bytes[index])
                index += 1
            }
            return utf16
        }
    }

    /// The byte of the character that starts at `target`; an offset inside one gives its end.
    private func byteOffset(onLine line: (byte: Int, utf16: Int), utf16 target: Int) -> Int {
        utf8.withUnsafeBufferPointer { bytes in
            var utf16 = line.utf16
            var index = line.byte
            while utf16 < target, index < bytes.count {
                let byte = bytes[index]
                if byte < 0x80 {
                    let isCRLF = byte == 0x0D && index + 1 < bytes.count && bytes[index + 1] == 0x0A
                    utf16 += isCRLF ? 2 : 1
                    index += isCRLF ? 2 : 1
                } else {
                    utf16 += Self.utf16Units(startingAt: byte)
                    index += byte < 0xE0 ? 2 : byte < 0xF0 ? 3 : 4
                }
            }
            return index
        }
    }
}
