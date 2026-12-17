import Foundation

/// One recent edit, kept as whole lines before and after so the prompt can show it as a diff.
public struct EditHistoryEvent: Hashable, Sendable {
    public var path: String
    /// UTF-16 offset in the document where `oldText`/`newText` start (always a line start).
    public var location: Int
    public var oldText: String
    public var newText: String

    public init(path: String, location: Int, oldText: String, newText: String) {
        self.path = path
        self.location = location
        self.oldText = oldText
        self.newText = newText
    }

    public var unifiedDiff: String {
        LineDiff.unifiedDiff(old: oldText, new: newText, path: path)
    }

    /// The characters that actually changed: `oldText` and `newText` without what they share.
    public var minimalChange: (old: String, new: String) {
        let trimmed = LineDiff.trim(old: oldText, new: newText)
        return (trimmed.old, trimmed.new)
    }
}

/// Records what the user typed as ``EditHistoryEvent``s without ever copying the whole document.
///
/// A change notification only says which range was replaced and with what; it does not say what
/// was there before. The recorder keeps a "shadow" copy of the lines around where the user is
/// working, so a change inside the shadow can be recorded exactly. A change outside it returns
/// `false`, and the host re-captures the shadow around the new spot (reading a bounded slice).
///
/// Consecutive changes inside the region of the latest event are merged into it, so typing a word
/// letter by letter makes one event, not one per key.
public struct EditHistoryRecorder: Sendable {
    public private(set) var events: [EditHistoryEvent] = []
    public let maxEvents: Int
    /// Events whose old or new text is longer than this are dropped (pastes, generated code).
    public let maxEventLength: Int
    private var path: String?
    private var shadowStart = 0
    private var shadow: NSString = ""
    /// Whether the latest event may still absorb changes; a new shadow region closes it.
    private var latestIsOpen = false

    public init(maxEvents: Int = 8, maxEventLength: Int = 4_000) {
        self.maxEvents = maxEvents
        self.maxEventLength = maxEventLength
    }

    public var hasShadow: Bool {
        path != nil
    }

    public var shadowRange: NSRange {
        NSRange(location: shadowStart, length: shadow.length)
    }

    /// Starts watching `text`, which is the document's content from `start` (a line start) to a
    /// line end, for `path`. Earlier events are kept.
    public mutating func capture(path: String, start: Int, text: String) {
        self.path = path
        shadowStart = start
        shadow = text as NSString
        // The latest event stays open only if it still lies wholly inside the new shadow.
        if let latest = events.last {
            latestIsOpen = latestIsOpen && latest.path == path && latest.location >= start
                && latest.location + latest.newText.utf16.count <= start + shadow.length
        } else {
            latestIsOpen = false
        }
    }

    /// Forgets the shadow (the document was replaced or closed). Events are kept.
    public mutating func dropShadow() {
        path = nil
        shadow = ""
        latestIsOpen = false
    }

    public mutating func clearEvents() {
        events.removeAll()
        latestIsOpen = false
    }

    /// Records that `length` UTF-16 units at `location` were replaced by `replacement`.
    /// Returns `false` when the change was not inside the shadow; the host should then
    /// ``capture(path:start:text:)`` again around the change.
    @discardableResult
    public mutating func noteChange(location: Int, length: Int, replacement: String) -> Bool {
        guard let path else {
            return false
        }
        let replacementLength = replacement.utf16.count
        let delta = replacementLength - length
        let shadowEnd = shadowStart + shadow.length
        if location + length <= shadowStart, !(location == shadowStart && length == 0) {
            // Entirely before the shadow: everything we track moves.
            shadowStart += delta
            shiftEvents(after: location + length, by: delta)
            return true
        }
        guard location >= shadowStart, location + length <= shadowEnd else {
            // After the shadow, or straddling its edge: what was replaced is unknown here. Later
            // events still move; the host re-captures around the change.
            shiftEvents(after: location + length, by: delta)
            if location < shadowEnd {
                dropShadow()
            }
            latestIsOpen = false
            return false
        }
        let local = NSRange(location: location - shadowStart, length: length)
        let removed = shadow.substring(with: local)
        let updated = NSMutableString(string: shadow)
        updated.replaceCharacters(in: local, with: replacement)

        if latestIsOpen, var latest = events.last, latest.path == path,
           location >= latest.location, location + length <= latest.location + latest.newText.utf16.count {
            let inEvent = NSRange(location: location - latest.location, length: length)
            latest.newText = (latest.newText as NSString).replacingCharacters(in: inEvent, with: replacement)
            events[events.count - 1] = latest
            if latest.oldText == latest.newText {
                events.removeLast()
                latestIsOpen = false
            } else if latest.oldText.utf16.count > maxEventLength || latest.newText.utf16.count > maxEventLength {
                events.removeLast()
                latestIsOpen = false
            }
        } else {
            let lineStart = lineStart(in: shadow, before: local.location)
            let lineEnd = lineEnd(in: shadow, from: local.location + local.length)
            let oldLines = shadow.substring(with: NSRange(location: lineStart, length: lineEnd - lineStart))
            let newLines = updated.substring(with: NSRange(location: lineStart, length: lineEnd - lineStart + delta))
            if removed != replacement,
               oldLines.utf16.count <= maxEventLength, newLines.utf16.count <= maxEventLength {
                shiftEvents(after: location + length, by: delta)
                events.append(EditHistoryEvent(path: path, location: shadowStart + lineStart, oldText: oldLines, newText: newLines))
                if events.count > maxEvents {
                    events.removeFirst(events.count - maxEvents)
                }
                latestIsOpen = true
                shadow = updated
                return true
            }
            latestIsOpen = false
        }
        shiftEvents(after: location + length, by: delta, skippingLatest: latestIsOpen)
        shadow = updated
        return true
    }

    private mutating func shiftEvents(after offset: Int, by delta: Int, skippingLatest: Bool = false) {
        guard delta != 0 else {
            return
        }
        let limit = skippingLatest ? events.count - 1 : events.count
        for index in 0 ..< max(0, limit) where events[index].location >= offset {
            events[index].location += delta
        }
    }

    private func lineStart(in text: NSString, before location: Int) -> Int {
        var index = location
        while index > 0, text.character(at: index - 1) != 0x0A {
            index -= 1
        }
        return index
    }

    private func lineEnd(in text: NSString, from location: Int) -> Int {
        var index = location
        while index < text.length, text.character(at: index) != 0x0A {
            index += 1
        }
        return index
    }
}
