import Foundation

/// Line breaks in edit prediction and inline assist. Models are shown text with plain `\n` line
/// breaks and answer the same way; what goes back into the document uses the document's own
/// breaks (`\r\n` in a Windows file, `\r` in a classic Mac one).
///
/// Everything here works on UTF-16 units, not `Character`s: Swift treats `\r\n` as a single
/// character, so `text.firstIndex(of: "\n")` never finds the break in a Windows file.
public enum LineBreaks {
    /// The first line break in `text` (`"\r\n"`, `"\r"` or `"\n"`), or `nil` if it has none.
    public static func detect(in text: String) -> String? {
        var previousWasCR = false
        for unit in text.utf16 {
            if previousWasCR {
                return unit == 0x0A ? "\r\n" : "\r"
            }
            if unit == 0x0A {
                return "\n"
            }
            previousWasCR = unit == 0x0D
        }
        return previousWasCR ? "\r" : nil
    }

    /// The break to write back into a document, judged from samples of its text: the first one
    /// found, else `\n`.
    public static func detect(inAnyOf samples: [String]) -> String {
        for sample in samples {
            if let lineBreak = detect(in: sample) {
                return lineBreak
            }
        }
        return "\n"
    }

    /// `text` with every `\r\n` and lone `\r` turned into `\n`.
    public static func normalized(_ text: String) -> String {
        guard text.utf16.contains(0x0D) else {
            return text
        }
        var units: [UInt16] = []
        units.reserveCapacity(text.utf16.count)
        var previousWasCR = false
        for unit in text.utf16 {
            if unit == 0x0D {
                units.append(0x0A)
                previousWasCR = true
                continue
            }
            if unit == 0x0A, previousWasCR {
                previousWasCR = false
                continue
            }
            previousWasCR = false
            units.append(unit)
        }
        return String(decoding: units, as: UTF16.self)
    }

    /// `text`, which has `\n` breaks, with `lineBreak` instead.
    public static func converted(_ text: String, to lineBreak: String) -> String {
        guard lineBreak != "\n", text.utf16.contains(0x0A) else {
            return text
        }
        let replacement = Array(lineBreak.utf16)
        var units: [UInt16] = []
        units.reserveCapacity(text.utf16.count + text.utf16.count / 8)
        for unit in text.utf16 {
            if unit == 0x0A {
                units.append(contentsOf: replacement)
            } else {
                units.append(unit)
            }
        }
        return String(decoding: units, as: UTF16.self)
    }

    /// For each UTF-16 offset in `normalized(text)` (and one past its end), the matching offset in
    /// `text`. A `\r\n` maps its single `\n` to the `\r`, so a range that covers the `\n` covers the
    /// whole break. `nil` when `text` has no `\r` and offsets are the same.
    public static func offsetMap(from text: String) -> [Int]? {
        guard text.utf16.contains(0x0D) else {
            return nil
        }
        let units = Array(text.utf16)
        var map: [Int] = []
        map.reserveCapacity(units.count + 1)
        var index = 0
        while index < units.count {
            map.append(index)
            if units[index] == 0x0D, index + 1 < units.count, units[index + 1] == 0x0A {
                index += 2
            } else {
                index += 1
            }
        }
        map.append(units.count)
        return map
    }

    /// Whether UTF-16 unit `unit` ends or is part of a line break.
    static func isBreak(_ unit: UInt16) -> Bool {
        unit == 0x0A || unit == 0x0D
    }

    /// Where the line containing `location` starts in `text`: just after the previous `\n` or `\r`.
    static func lineStart(in text: NSString, at location: Int) -> Int {
        var index = min(max(0, location), text.length)
        while index > 0, !isBreak(text.character(at: index - 1)) {
            index -= 1
        }
        return index
    }

    /// Where the content of the line containing `location` ends: at the next `\n` or `\r`.
    static func lineEnd(in text: NSString, at location: Int) -> Int {
        var index = min(max(0, location), text.length)
        while index < text.length, !isBreak(text.character(at: index)) {
            index += 1
        }
        return index
    }

    /// The length of the line break starting at `location` (2 for `\r\n`, 1 for `\n` or `\r`, 0 for none).
    static func breakLength(in text: NSString, at location: Int) -> Int {
        guard location < text.length else {
            return 0
        }
        let unit = text.character(at: location)
        if unit == 0x0D {
            return location + 1 < text.length && text.character(at: location + 1) == 0x0A ? 2 : 1
        }
        return unit == 0x0A ? 1 : 0
    }

    /// The length of the line break ending just before `location` (0 when the line before it has none).
    static func breakLength(in text: NSString, endingAt location: Int) -> Int {
        guard location > 0 else {
            return 0
        }
        let unit = text.character(at: location - 1)
        if unit == 0x0A {
            return location > 1 && text.character(at: location - 2) == 0x0D ? 2 : 1
        }
        return unit == 0x0D ? 1 : 0
    }

    /// Where the first line break in `text` ends (just after it), or `nil`.
    static func endOfFirstBreak(in text: NSString) -> Int? {
        for index in 0 ..< text.length where isBreak(text.character(at: index)) {
            return index + breakLength(in: text, at: index)
        }
        return nil
    }

    /// Where the last line break in `text` starts, or `nil`.
    static func startOfLastBreak(in text: NSString) -> Int? {
        var index = text.length
        while index > 0 {
            let unit = text.character(at: index - 1)
            if unit == 0x0A {
                return index - breakLength(in: text, endingAt: index)
            }
            if unit == 0x0D {
                return index - 1
            }
            index -= 1
        }
        return nil
    }
}
