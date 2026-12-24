import Foundation
import JavaIntelligence

/// One JSON file of user data that Umbra rewrites whole: breakpoints, bookmarks, data sources,
/// excluded folders. It keeps the two promises such a file needs.
///
/// - **A file that cannot be read is never written over.** It is set aside as `<name>.damaged.json`
///   before the next save, since it holds every project's entries, and the user is told once.
/// - **A failed save is not silent.** The first failure in a row is reported; what is in memory stays.
///
/// A value type with no lock of its own: a store that is used off the main actor keeps it behind the
/// lock that already guards its contents.
struct IDEStoreFile<Contents: Codable> {
    enum Loaded {
        case contents(Contents)
        case missing
        /// The file is there but is not what this version writes. Keep what is in memory.
        case damaged
    }

    let url: URL
    /// What the file holds, as the user knows it: "Breakpoints", "Data Sources".
    let title: String
    private let formatting: JSONEncoder.OutputFormatting
    private let report: IDEStoreFileReport.Handler
    private var stamp: FileChangeStamp
    private var isDamaged = false
    private var saveFailed = false

    init(
        url: URL, title: String, formatting: JSONEncoder.OutputFormatting = [],
        report: @escaping IDEStoreFileReport.Handler = IDEStoreFileReport.postNotification
    ) {
        self.url = url
        self.title = title
        self.formatting = formatting
        self.report = report
        stamp = FileChangeStamp(url: url)
    }

    /// Reads the file and remembers its stamp.
    mutating func load() -> Loaded {
        stamp.update(at: url)
        guard FileManager.default.fileExists(atPath: url.path) else {
            isDamaged = false
            return .missing
        }
        do {
            let contents = try JSONDecoder().decode(Contents.self, from: Data(contentsOf: url))
            isDamaged = false
            return .contents(contents)
        } catch {
            if !isDamaged {
                report("\(title) Could Not Be Read",
                       "\(url.path) is damaged. A copy is kept beside it before Umbra writes the file again.")
            }
            isDamaged = true
            return .damaged
        }
    }

    /// What another window or process wrote since this store last read or wrote the file, or nil when
    /// nothing changed.
    mutating func loadIfChanged() -> Loaded? {
        stamp.hasChanged(at: url) ? load() : nil
    }

    /// Writes the file atomically. Returns whether it was written.
    @discardableResult
    mutating func save(_ contents: Contents) -> Bool {
        defer { stamp.update(at: url) }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = formatting
            let data = try encoder.encode(contents)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if isDamaged {
                if FileManager.default.fileExists(atPath: url.path) {
                    try FileManager.default.moveItem(at: url, to: IDEDamagedFile.unusedCopyURL(for: url))
                }
                isDamaged = false
            }
            try data.write(to: url, options: .atomic)
            saveFailed = false
            return true
        } catch {
            if !saveFailed {
                report("\(title) Not Saved", "Your changes apply until Umbra quits. \(error.localizedDescription)")
            }
            saveFailed = true
            return false
        }
    }
}

/// Where a file of user data that cannot be read is kept: beside itself, as `<name>.damaged.json`.
enum IDEDamagedFile {
    /// For a file whose reader takes an unreadable one as empty: call before writing it. Throws when
    /// the damaged file cannot be moved, so that it is not written over.
    static func setAsideIfUnreadable(_ url: URL, isReadable: (Data) -> Bool) throws {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return
        }
        if let data = try? Data(contentsOf: url), isReadable(data) {
            return
        }
        try FileManager.default.moveItem(at: url, to: unusedCopyURL(for: url))
    }

    static func unusedCopyURL(for url: URL) -> URL {
        let folder = url.deletingLastPathComponent()
        let name = url.deletingPathExtension().lastPathComponent + ".damaged"
        var copy = folder.appendingPathComponent(name + ".json")
        var number = 2
        while FileManager.default.fileExists(atPath: copy.path) {
            copy = folder.appendingPathComponent("\(name)-\(number).json")
            number += 1
        }
        return copy
    }
}

/// Outside the generic type, so it can be a default argument for every `Contents`.
enum IDEStoreFileReport {
    typealias Handler = (_ title: String, _ detail: String) -> Void

    /// On a later main-actor turn: stores are read while views are being built, and at launch before
    /// there is a window to tell.
    static let postNotification: @Sendable (_ title: String, _ detail: String) -> Void = { title, detail in
        Task { @MainActor in
            for _ in 0 ..< 60 {
                if let workspace = IDEWindowRegistry.shared.workspaces.first {
                    workspace.notifications.post(title, detail: detail, category: .general, severity: .error)
                    return
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }
}
