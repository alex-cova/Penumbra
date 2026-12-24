import Foundation

/// A single command palette entry.
public struct EditorCommand: Identifiable, Sendable {
    public let id: String
    public let title: String
    public let group: String
    /// A pre-formatted label to display alongside the command, e.g. `"⌘K"`. Plain text rather
    /// than a structured shortcut: organizing/filtering commands is this type's job, not owning
    /// keyboard-shortcut dispatch — wire that through `TextView.keyDownHandler` or your own event
    /// loop instead.
    public private(set) var shortcutDisplay: String?
    /// Other names that find the command. They are matched, never displayed.
    public internal(set) var aliases: [String] = []
    var isVisible: (@MainActor @Sendable () -> Bool)?
    /// Reads the shortcut each time the command is shown, for a key the user can change. When set,
    /// it replaces ``shortcutDisplay``.
    var currentShortcut: (@MainActor @Sendable () -> String?)?

    @MainActor
    func resolved() -> Self {
        guard let currentShortcut else { return self }
        var result = self
        result.shortcutDisplay = currentShortcut()
        return result
    }

    public let action: @MainActor @Sendable () -> Void

    public init(
        id: String,
        title: String,
        group: String,
        shortcutDisplay: String? = nil,
        aliases: [String] = [],
        currentShortcut: (@MainActor @Sendable () -> String?)? = nil,
        action: @escaping @MainActor @Sendable () -> Void
    ) {
        self.id = id
        self.title = title
        self.group = group
        self.shortcutDisplay = shortcutDisplay
        self.aliases = aliases
        self.currentShortcut = currentShortcut
        self.action = action
    }
}

/// Commands sharing a `group`, in the order groups were first registered.
public struct CommandGroup: Identifiable {
    public var id: String { name }
    public let name: String
    public let commands: [EditorCommand]
}

/// Registry of ``EditorCommand``s, with fuzzy filtering for a command-palette UI backed by
/// ``FuzzyMatcher``.
@MainActor
public final class CommandRegistry {
    public private(set) var commands: [EditorCommand] = []

    public init() {}

    /// Registers `command`, replacing any existing command with the same `id` (last writer wins);
    /// otherwise appended, so registration order determines fuzzy-match tie-breaking and
    /// ``commandGroups`` ordering.
    public func register(_ command: EditorCommand) {
        commands.removeAll { $0.id == command.id }
        commands.append(command)
    }

    public func register(_ commands: [EditorCommand]) {
        for command in commands {
            register(command)
        }
    }

    /// Drops the command with `id`, if one is registered.
    public func remove(id: String) {
        commands.removeAll { $0.id == id }
    }

    /// Drops every command whose id is in `ids`.
    public func remove(ids: some Sequence<String>) {
        let dropping = Set(ids)
        guard !dropping.isEmpty else { return }
        commands.removeAll { dropping.contains($0.id) }
    }

    public func command(id: String) -> EditorCommand? {
        commands.first { $0.id == id }?.resolved()
    }

    /// Commands matching `query`, ranked by ``FuzzyMatcher``. An empty query returns the first 40
    /// registered commands, unranked.
    public func filtered(query: String) -> [EditorCommand] {
        filteredWithMatches(query: query).map(\.command)
    }

    /// Like ``filtered(query:)`` but also returns each command's ``FuzzyMatcher/Match`` so a
    /// palette can highlight the matched characters.
    public func filteredWithMatches(query: String, limit: Int = 40) -> [(command: EditorCommand, match: FuzzyMatcher.Match)] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard limit > 0 else { return [] }
        guard !term.isEmpty else {
            return commands.lazy.filter { $0.isVisible?() ?? true }.prefix(limit).map { ($0.resolved(), .init(score: 0, matchedIndices: [])) }
        }
        var results: [(command: EditorCommand, match: FuzzyMatcher.Match)] = []
        for command in commands where command.isVisible?() ?? true {
            var best = FuzzyMatcher.match(query: term, in: command.title)
            for alias in command.aliases {
                guard let hit = FuzzyMatcher.match(query: term, in: alias),
                      hit.score > (best?.score ?? Int.min) else { continue }
                // Alias offsets cannot be used to highlight the displayed title.
                best = .init(score: hit.score, matchedIndices: [])
            }
            if let best { results.append((command, best)) }
        }
        results.sort { $0.match.score > $1.match.score }
        return results.prefix(limit).map { ($0.command.resolved(), $0.match) }
    }

    /// Commands grouped by `group`, preserving the order each group was first seen in
    /// `commands` — not alphabetical, and not affected by re-registering an existing command.
    public var commandGroups: [CommandGroup] {
        var order: [String] = []
        var grouped: [String: [EditorCommand]] = [:]
        for command in commands {
            if !order.contains(command.group) {
                order.append(command.group)
            }
            grouped[command.group, default: []].append(command)
        }
        return order.compactMap { name in
            guard let commands = grouped[name], !commands.isEmpty else { return nil }
            return CommandGroup(name: name, commands: commands)
        }
    }
}
