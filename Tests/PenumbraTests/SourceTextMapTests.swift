import EditorIntelligence
import Foundation
import XCTest

/// Checks ``SourceTextMap`` against positions worked out one character at a time.
final class SourceTextMapTests: XCTestCase {
    /// `CR`, `LF` and `CRLF` breaks, empty lines, and characters of one to four UTF-8 bytes.
    private let samples = [
        "", "a", "\n", "\r", "\r\n", "\n\n", "\r\r\n\n", "abc\ndef", "abc\r\ndef\r\n", "one\rtwo\r",
        "caf\u{E9} \u{2014} \u{1F600}!\r\n\u{1F1E8}\u{1F1F1}\n\u{20AC}", "\u{1F600}\u{1F600}\r\u{E9}", "\u{85}x\u{2028}y\n"
    ]

    /// Every place a caret can be: a scalar's start, except between a CR and its LF.
    private struct Boundary {
        var byte: Int
        var utf16: Int
        var line: Int
        var column: Int
    }

    private func boundaries(_ text: String) -> [Boundary] {
        let scalars = Array(text.unicodeScalars)
        var result = [Boundary(byte: 0, utf16: 0, line: 0, column: 0)]
        var at = result[0]
        var index = 0
        while index < scalars.count {
            let isCRLF = scalars[index] == "\r" && index + 1 < scalars.count && scalars[index + 1] == "\n"
            let unit = isCRLF ? "\r\n" : String(scalars[index])
            at.byte += unit.utf8.count
            at.utf16 += unit.utf16.count
            at.column += unit.utf16.count
            if scalars[index] == "\r" || scalars[index] == "\n" {
                at.line += 1
                at.column = 0
            }
            index += isCRLF ? 2 : 1
            result.append(at)
        }
        return result
    }

    func testEveryByteAndOffsetMapsToItsCharacter() {
        for text in samples {
            let map = SourceTextMap(text)
            let all = boundaries(text)
            XCTAssertEqual(map.utf16Length, text.utf16.count, text.debugDescription)
            XCTAssertEqual(map.utf8, Array(text.utf8))
            for byte in 0...text.utf8.count {
                // A byte inside a character belongs to that character.
                let expected = all.last { $0.byte <= byte }!
                let position = map.position(atByte: byte)
                XCTAssertEqual(position.utf16Offset, expected.utf16, "\(text.debugDescription) byte \(byte)")
                XCTAssertEqual(position.line, expected.line, "\(text.debugDescription) byte \(byte)")
                XCTAssertEqual(position.column, expected.column, "\(text.debugDescription) byte \(byte)")
            }
            for offset in 0...text.utf16.count {
                // An offset inside a character is taken past it.
                let expected = all.first { $0.utf16 >= offset }!
                XCTAssertEqual(map.byteOffset(utf16: offset), expected.byte, "\(text.debugDescription) offset \(offset)")
            }
            XCTAssertEqual(map.position(atByte: -1).utf16Offset, 0)
            XCTAssertEqual(map.position(atByte: .max).utf16Offset, text.utf16.count)
            XCTAssertEqual(map.byteOffset(utf16: .max), text.utf8.count)
        }
    }

    func testLineContentsLeaveTheBreakOut() {
        let map = SourceTextMap("caf\u{E9}\r\n\u{1F600}b\rlast")
        XCTAssertEqual(map.lineContents(containingUTF16: 3).text, "caf\u{E9}")
        let second = map.lineContents(containingUTF16: 8)
        XCTAssertEqual(second.text, "\u{1F600}b")
        XCTAssertEqual(second.line, 1)
        XCTAssertEqual(second.column, 2)
        XCTAssertEqual(map.lineContents(containingUTF16: 99).text, "last")
    }

    func testAServerColumnMustBeOnTheLineAndOnACharacter() {
        let map = SourceTextMap("a\u{1F600}b\r\n\nz")
        XCTAssertEqual(map.utf16Offset(line: 0, column: 0), 0)
        XCTAssertEqual(map.utf16Offset(line: 0, column: 1), 1)
        XCTAssertNil(map.utf16Offset(line: 0, column: 2), "inside the surrogate pair")
        XCTAssertEqual(map.utf16Offset(line: 0, column: 4), 4)
        XCTAssertNil(map.utf16Offset(line: 0, column: 5), "past the line's text")
        XCTAssertEqual(map.utf16Offset(line: 1, column: 0), 6)
        XCTAssertNil(map.utf16Offset(line: 1, column: 1))
        XCTAssertEqual(map.utf16Offset(line: 2, column: 1), 8)
        XCTAssertNil(map.utf16Offset(line: 2, column: .max))
        XCTAssertNil(map.utf16Offset(line: 3, column: 0))
        XCTAssertNil(map.utf16Offset(line: 0, column: -1))
    }
}
