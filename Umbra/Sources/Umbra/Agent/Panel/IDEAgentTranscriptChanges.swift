import AgentKit
import Foundation

/// The files each editing call of a transcript names, kept per call. The rows and the "Editing now" list are
/// worked out again on every streamed flush, and a `write_file` call's arguments hold the whole file: parsing
/// that JSON for every call each time grew with the chat, not with what arrived.
///
/// Keyed by the entry and its arguments, which can still change while a call is being announced.
final class IDEAgentEditedPaths {
    private var known: [UUID: (arguments: String, paths: [String])] = [:]
    /// How many calls' arguments were parsed, for tests.
    private(set) var parseCount = 0

    /// The paths `entry` writes, as its arguments give them; empty for a call that edits nothing.
    func paths(of entry: IDEAgentEntry) -> [String] {
        guard case .toolCall(let name) = entry.kind, IDEAgentTranscriptRows.isEditingTool(name) else {
            return []
        }
        // The same text shares its storage, so comparing it costs nothing however long it is.
        if let kept = known[entry.id], kept.arguments == entry.text {
            return kept.paths
        }
        parseCount += 1
        let paths = IDEAgentTranscriptRows.editedPaths(tool: name, arguments: entry.text)
        known[entry.id] = (entry.text, paths)
        return paths
    }

    /// Forgets everything once most of it belongs to entries that are gone (another chat was loaded, a turn
    /// was rewound).
    func trim(toEntryCount count: Int) {
        if known.count > count { known.removeAll() }
    }
}

/// What a transcript says about changed files and its latest reply, without the text that is still streaming.
/// `IDEAgentConversation` keeps one beside `entries` and writes it only when it differs, so the Changes line,
/// the Changes tab, the inspector's badge and the chat tabs are not evaluated for every streamed flush.
struct IDEAgentTranscriptChanges: Equatable {
    /// Every "N files changed" card, oldest first.
    var cards: [IDEAgentEntry] = []
    /// How many of `cards` belong to the latest turn (they are the last ones).
    var turnCardCount = 0
    /// Files the latest turn's finished `edit_file` and `write_file` calls wrote that no card lists yet.
    var turnEditedPaths: [String] = []
    /// The start of the newest reply, for a tooltip (`IDEAgentTabPreview.excerpt`).
    var replyExcerpt: String?

    static func make(_ entries: [IDEAgentEntry], paths known: IDEAgentEditedPaths) -> Self {
        var changes = Self()
        var editing: [Int] = []
        // By index: copying an entry out retains every one of its fields, and this runs on each flush.
        for index in entries.indices {
            switch entries[index].kind {
            case .user:
                changes.turnCardCount = 0
                editing.removeAll(keepingCapacity: true)
            case .changes:
                changes.cards.append(entries[index])
                changes.turnCardCount += 1
            case .toolCall(let name) where name == "edit_file" || name == "write_file":
                editing.append(index)
            default:
                break
            }
        }
        if !editing.isEmpty {
            var seen = Set(changes.cards.suffix(changes.turnCardCount).flatMap { $0.fileChanges.map(\.path) })
            for index in editing where entries[index].output?.isError == false {
                changes.turnEditedPaths += known.paths(of: entries[index]).filter { seen.insert($0).inserted }
            }
        }
        if let reply = entries.lastIndex(where: { $0.kind == .assistant && !$0.text.isEmpty }) {
            changes.replyExcerpt = IDEAgentTabPreview.excerpt(of: entries[reply].text)
        }
        return changes
    }
}
