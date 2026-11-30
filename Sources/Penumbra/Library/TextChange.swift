import Foundation

struct TextChange {
    let byteRange: ByteRange
    let bytesAdded: ByteCount
    let oldEndLinePosition: LinePosition
    let startLinePosition: LinePosition
    let newEndLinePosition: LinePosition
    /// The start and old end with only CR, LF and CRLF ending a line (``LineManager/lspLinePosition(at:)``).
    let lspStartLinePosition: LinePosition
    let lspOldEndLinePosition: LinePosition
}
