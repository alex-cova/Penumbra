import Foundation

/// How a parenthesised list (`formal_parameters` or `argument_list`) is written, so a rebuilt list keeps its
/// separators, its line breaks and the comments written after each item.
///
/// A piece is an item plus the comments between it and the next comma (`a /* ms */`). Comments after the comma stay in
/// the separator, at their place.
struct JavaListLayout {
    struct Piece {
        var bytes: [UInt8]
        /// The piece ends in a `//` comment, so whatever follows it must start on a new line.
        var needsBreak: Bool

        init(bytes: [UInt8], needsBreak: Bool = false) {
            self.bytes = bytes
            self.needsBreak = needsBreak
        }

        init(_ text: String) {
            self.init(bytes: Array(text.utf8))
        }
    }

    let open: [UInt8]
    let close: [UInt8]
    /// Per item: the item's own byte range, and what follows it before the comma.
    let cores: [Range<Int>]
    private let suffixes: [[UInt8]]
    private let separators: [[UInt8]]

    init(list: SyntaxNode, items: [SyntaxNode], bytes: [UInt8]) {
        let listRange = list.byteRange
        guard let first = items.first else {
            open = Array("(".utf8)
            close = Array(")".utf8)
            cores = []
            suffixes = []
            separators = []
            return
        }
        let commas = list.children.filter { $0.type == "," }
        let closeParen = list.children.last(where: { $0.type == ")" })?.startByte ?? listRange.upperBound
        var ends: [Int] = []
        for (position, item) in items.enumerated() {
            var end = position < items.count - 1
                ? (commas.first { $0.startByte >= item.endByte }?.startByte ?? item.endByte)
                : closeParen
            while end > item.endByte, Self.isSpace(bytes[end - 1]) { end -= 1 }
            ends.append(max(end, item.endByte))
        }
        open = Array(bytes[listRange.lowerBound..<first.startByte])
        cores = items.map(\.byteRange)
        suffixes = items.indices.map { Array(bytes[items[$0].endByte..<ends[$0]]) }
        separators = (0..<(items.count - 1)).map { Array(bytes[ends[$0]..<items[$0 + 1].startByte]) }
        close = Array(bytes[ends[ends.count - 1]..<listRange.upperBound])
    }

    var count: Int { cores.count }

    /// Item `index` as it is written, or with `core` in place of the item itself.
    func piece(_ index: Int, core: [UInt8]? = nil, bytes: [UInt8]) -> Piece {
        let suffix = suffixes[index]
        let body = core ?? Array(bytes[cores[index]])
        return Piece(bytes: body + suffix, needsBreak: Self.hasLineComment(suffix))
    }

    func render(_ pieces: [Piece]) -> String {
        guard !pieces.isEmpty else { return "()" }
        var out = open
        for (position, piece) in pieces.enumerated() {
            out += piece.bytes
            guard position < pieces.count - 1 else { continue }
            if piece.needsBreak { out.append(10) }
            if position < separators.count {
                out += separators[position]
            } else {
                out += separators.last ?? Array(", ".utf8)
            }
        }
        out += close
        return String(decoding: out, as: UTF8.self)
    }

    private static func isSpace(_ byte: UInt8) -> Bool {
        byte == 32 || byte == 9 || byte == 10 || byte == 13
    }

    private static func hasLineComment(_ suffix: [UInt8]) -> Bool {
        String(decoding: suffix, as: UTF8.self).contains("//")
    }
}

/// The `@param` tags of a Javadoc comment follow the parameters through a signature change.
enum JavaSignatureJavadoc {
    struct Entry {
        /// The name the tag has now; nil for a parameter that is new.
        var oldName: String?
        var newName: String
    }

    /// The comment with its `@param` section rebuilt in the new parameter order, or nil when it has none, is a
    /// one-liner, or has other tags between its `@param` tags.
    static func rewrite(_ comment: String, entries: [Entry]) -> String? {
        guard comment.contains("\n") else { return nil }
        let lines = comment.components(separatedBy: "\n")
        struct Block { var name: String; var range: Range<Int> }
        var blocks: [Block] = []
        var index = 0
        while index < lines.count {
            guard let name = paramName(in: lines[index]) else { index += 1; continue }
            var end = index + 1
            while end < lines.count, isContinuation(lines[end]) { end += 1 }
            blocks.append(Block(name: name, range: index..<end))
            index = end
        }
        guard let first = blocks.first, let last = blocks.last else { return nil }
        for (a, b) in zip(blocks, blocks.dropFirst()) where a.range.upperBound != b.range.lowerBound { return nil }

        let knownNames = Set(entries.compactMap(\.oldName))
        var section: [String] = []
        // Tags for names the list never had (`@param <T>`) stay in front.
        for block in blocks where !knownNames.contains(block.name) { section += lines[block.range] }
        for entry in entries {
            if let old = entry.oldName {
                guard let block = blocks.first(where: { $0.name == old }) else { continue }
                var copy = Array(lines[block.range])
                if entry.newName != old, let range = copy[0].range(of: "@param \(old)") {
                    copy[0].replaceSubrange(range, with: "@param \(entry.newName)")
                }
                section += copy
            } else {
                let line = lines[first.range.lowerBound]
                let prefix = line.range(of: "@param").map { String(line[line.startIndex..<$0.lowerBound]) } ?? " * "
                section.append("\(prefix)@param \(entry.newName)")
            }
        }
        var result = Array(lines[0..<first.range.lowerBound])
        result += section
        result += lines[last.range.upperBound...]
        return result.joined(separator: "\n")
    }

    private static func content(_ line: String) -> String {
        var text = line.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("*"), !text.hasPrefix("*/") { text.removeFirst() }
        return text.trimmingCharacters(in: .whitespaces)
    }

    private static func paramName(in line: String) -> String? {
        let text = content(line)
        guard text.hasPrefix("@param") else { return nil }
        let rest = text.dropFirst("@param".count).trimmingCharacters(in: .whitespaces)
        let name = rest.prefix { !$0.isWhitespace }
        return name.isEmpty ? nil : String(name)
    }

    private static func isContinuation(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("*/") || trimmed.hasSuffix("*/") { return false }
        return !content(line).hasPrefix("@")
    }
}
