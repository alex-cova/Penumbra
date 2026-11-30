import Foundation

/// One or two ``KeyChord``s. A two-chord stroke is a prefix chord (e.g. ⌘K) followed by a
/// completing chord (e.g. ⌘D) within a short time window — see ``KeymapDispatcher``.
public struct KeyStroke: Hashable, Sendable {
    public let chords: [KeyChord]

    public init(_ chords: [KeyChord]) {
        precondition(!chords.isEmpty && chords.count <= 2, "A KeyStroke holds one or two chords")
        self.chords = chords
    }

    public init(_ chord: KeyChord) {
        self.chords = [chord]
    }

    /// `"cmd+k cmd+d"` is a two-chord stroke. A single chord is `"cmd+shift+p"`.
    public init?(binding: String) {
        let chords = binding.split(separator: " ").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard chords.count == 1 || chords.count == 2 else { return nil }
        guard let first = KeyChord(binding: chords[0]) else { return nil }
        if chords.count == 1 {
            self.init(first)
        } else if let second = KeyChord(binding: chords[1]) {
            self.init(first, second)
        } else {
            return nil
        }
    }

    public init(_ first: KeyChord, _ second: KeyChord) {
        self.chords = [first, second]
    }

    public var isChorded: Bool { chords.count == 2 }
    public var prefix: KeyChord? { isChorded ? chords[0] : nil }

    public var displayString: String {
        chords.map(\.displayString).joined(separator: " ")
    }
}
