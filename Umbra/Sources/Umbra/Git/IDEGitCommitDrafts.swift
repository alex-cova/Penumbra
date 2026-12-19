import Foundation

/// The commit message typed but not committed, kept per repository so closing the window or
/// switching projects does not lose it. Held in `UserDefaults` like the recent messages, for at
/// most `limit` repositories (the least recently edited are dropped first).
struct IDEGitCommitDrafts {
    static let limit = 50
    private let defaults: UserDefaults
    private let key = "umbra.git.commitDrafts"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    private struct Entry: Codable {
        var text: String
        var date: Date
    }

    private func read() -> [String: Entry] {
        guard let data = defaults.data(forKey: key),
              let entries = try? JSONDecoder().decode([String: Entry].self, from: data) else { return [:] }
        return entries
    }

    private func write(_ entries: [String: Entry]) {
        if entries.isEmpty {
            defaults.removeObject(forKey: key)
        } else if let data = try? JSONEncoder().encode(entries) {
            defaults.set(data, forKey: key)
        }
    }

    func draft(for root: String) -> String? {
        read()[root]?.text
    }

    /// A blank message removes the draft.
    func save(_ text: String, for root: String, now: Date = Date()) {
        var entries = read()
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard entries.removeValue(forKey: root) != nil else { return }
        } else {
            guard entries[root]?.text != text else { return }
            entries[root] = Entry(text: text, date: now)
            if entries.count > Self.limit {
                let keep = entries.sorted { $0.value.date > $1.value.date }.prefix(Self.limit).map(\.key)
                entries = entries.filter { keep.contains($0.key) }
            }
        }
        write(entries)
    }
}

/// The subject and the description of a commit message, for a form with two fields. The full
/// message is `subject`, a blank line and `body`; a message that already has that shape comes back
/// the same, and more blank lines than one between them are kept in the body.
struct IDEGitCommitMessageParts: Equatable {
    var subject: String
    var body: String

    init(subject: String = "", body: String = "") {
        self.subject = subject
        self.body = body
    }

    init(message: String) {
        guard let newline = message.firstIndex(of: "\n") else {
            self.init(subject: message)
            return
        }
        var rest = message[message.index(after: newline)...]
        // The one blank line that separates the two is not part of the body.
        if rest.first == "\n" { rest = rest.dropFirst() }
        self.init(subject: String(message[..<newline]), body: String(rest))
    }

    var message: String {
        body.isEmpty ? subject : subject + "\n\n" + body
    }

    /// Conventional limits: a subject over 50 characters is long, over 72 is cut by most tools.
    enum SubjectLength: Equatable {
        case fine
        case long
        case tooLong
    }

    var subjectLength: SubjectLength {
        switch subject.count {
        case ...50: .fine
        case 51...72: .long
        default: .tooLong
        }
    }
}
