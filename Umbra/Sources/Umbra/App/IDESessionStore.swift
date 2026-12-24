import Foundation
import OSLog
import Penumbra

/// The pre-split `session.json`: app-wide and window state in one file. Only read, to migrate it
/// once into `app.json` and `last-window.json` (`IDESessionFiles.migrateLegacySessionIfNeeded`).
struct IDELegacySession: Codable {
    var restoration: EditorRestorationState?
    var projectRootBookmark: Data?
    var recentFiles: [URL]
    /// Files edited in the editor, most recent first (⌘E "Show edited only").
    var recentlyEditedFiles: [URL]
    var recentProjects: [URL]
    var preferences: IDEPreferencesSnapshot
    var sidebarWidth: Double
    var isSidebarVisible: Bool
    /// The left sidebar's selected tab and the tabs closed with ×. Optional so older sessions load.
    var sidebarTab: IDESidebarTab?
    var closedSidebarTabs: [IDESidebarTab]?
    var gradleSidebarWidth: Double
    var isGradleSidebarVisible: Bool
    var isTerminalVisible: Bool
    var terminalHeight: Double
    var terminalTabs: [IDETerminalTab]?
    var selectedTerminalTabID: UUID?

    static let empty = Self(
        restoration: nil,
        projectRootBookmark: nil,
        recentFiles: [],
        recentlyEditedFiles: [],
        recentProjects: [],
        preferences: IDEPreferencesSnapshot(
            fontSize: 13,
            themeID: ThemeCatalog.defaultDarkID,
            tabWidth: 4,
            useSpacesForTab: true,
            wrapLines: false,
            showLineNumbers: true,
            isLineFoldingEnabled: true,
            showMinimap: true,
            keymapPreset: .sublime
        ),
        sidebarWidth: IDEAppearance.Spacing.sidebarWidth,
        isSidebarVisible: false,
        gradleSidebarWidth: IDEAppearance.Spacing.sidebarWidth,
        isGradleSidebarVisible: true,
        isTerminalVisible: false,
        terminalHeight: IDEAppearance.Spacing.terminalDefaultHeight,
        terminalTabs: nil,
        selectedTerminalTabID: nil
    )

    init(
        restoration: EditorRestorationState?,
        projectRootBookmark: Data?,
        recentFiles: [URL],
        recentlyEditedFiles: [URL] = [],
        recentProjects: [URL] = [],
        preferences: IDEPreferencesSnapshot,
        sidebarWidth: Double,
        isSidebarVisible: Bool,
        gradleSidebarWidth: Double,
        isGradleSidebarVisible: Bool,
        isTerminalVisible: Bool,
        terminalHeight: Double,
        terminalTabs: [IDETerminalTab]? = nil,
        selectedTerminalTabID: UUID? = nil,
        sidebarTab: IDESidebarTab? = nil,
        closedSidebarTabs: [IDESidebarTab]? = nil
    ) {
        self.restoration = restoration
        self.projectRootBookmark = projectRootBookmark
        self.recentFiles = recentFiles
        self.recentlyEditedFiles = recentlyEditedFiles
        self.recentProjects = recentProjects
        self.preferences = preferences
        self.sidebarWidth = sidebarWidth
        self.isSidebarVisible = isSidebarVisible
        self.sidebarTab = sidebarTab
        self.closedSidebarTabs = closedSidebarTabs
        self.gradleSidebarWidth = gradleSidebarWidth
        self.isGradleSidebarVisible = isGradleSidebarVisible
        self.isTerminalVisible = isTerminalVisible
        self.terminalHeight = terminalHeight
        self.terminalTabs = terminalTabs
        self.selectedTerminalTabID = selectedTerminalTabID
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        restoration = try container.decodeIfPresent(EditorRestorationState.self, forKey: .restoration)
        projectRootBookmark = try container.decodeIfPresent(Data.self, forKey: .projectRootBookmark)
        recentFiles = try container.decode([URL].self, forKey: .recentFiles)
        recentlyEditedFiles = try container.decodeIfPresent([URL].self, forKey: .recentlyEditedFiles) ?? []
        recentProjects = try container.decodeIfPresent([URL].self, forKey: .recentProjects) ?? []
        preferences = try container.decode(IDEPreferencesSnapshot.self, forKey: .preferences)
        sidebarWidth = try container.decode(Double.self, forKey: .sidebarWidth)
        isSidebarVisible = try container.decode(Bool.self, forKey: .isSidebarVisible)
        sidebarTab = try? container.decodeIfPresent(IDESidebarTab.self, forKey: .sidebarTab)
        closedSidebarTabs = try? container.decodeIfPresent([IDESidebarTab].self, forKey: .closedSidebarTabs)
        gradleSidebarWidth = try container.decodeIfPresent(Double.self, forKey: .gradleSidebarWidth)
            ?? IDEAppearance.Spacing.sidebarWidth
        isGradleSidebarVisible = try container.decodeIfPresent(Bool.self, forKey: .isGradleSidebarVisible) ?? true
        isTerminalVisible = try container.decodeIfPresent(Bool.self, forKey: .isTerminalVisible) ?? false
        terminalHeight = try container.decodeIfPresent(Double.self, forKey: .terminalHeight)
            ?? IDEAppearance.Spacing.terminalDefaultHeight
        terminalTabs = try container.decodeIfPresent([IDETerminalTab].self, forKey: .terminalTabs)
        selectedTerminalTabID = try container.decodeIfPresent(UUID.self, forKey: .selectedTerminalTabID)
    }
}

extension IDELegacySession {
    /// Splits the old single file into the app-wide and the window part.
    func split() -> (app: IDEAppSessionRecord, window: IDEWindowSession) {
        (
            IDEAppSessionRecord(
                recentFiles: recentFiles,
                recentlyEditedFiles: recentlyEditedFiles,
                recentProjects: recentProjects,
                preferences: preferences
            ),
            IDEWindowSession(
                restoration: restoration,
                projectRootBookmark: projectRootBookmark,
                sidebarWidth: sidebarWidth,
                isSidebarVisible: isSidebarVisible,
                projectSidebarWidth: gradleSidebarWidth,
                isProjectSidebarVisible: isGradleSidebarVisible,
                isTerminalVisible: isTerminalVisible,
                terminalHeight: terminalHeight,
                terminalTabs: terminalTabs,
                selectedTerminalTabID: selectedTerminalTabID,
                sidebarTab: sidebarTab,
                closedSidebarTabs: closedSidebarTabs
            )
        )
    }
}

/// What every window shares: the recent lists and the preferences snapshot (`app.json`). Owned by
/// `IDEAppState`, the single writer, so two windows never overwrite each other's recents.
struct IDEAppSessionRecord: Codable, Equatable {
    var recentFiles: [URL] = []
    /// Files edited in the editor, most recent first (⌘E "Show edited only").
    var recentlyEditedFiles: [URL] = []
    var recentProjects: [URL] = []
    /// Nil until the first save, so a fresh install keeps the preference defaults.
    var preferences: IDEPreferencesSnapshot?

    init(
        recentFiles: [URL] = [],
        recentlyEditedFiles: [URL] = [],
        recentProjects: [URL] = [],
        preferences: IDEPreferencesSnapshot? = nil
    ) {
        self.recentFiles = recentFiles
        self.recentlyEditedFiles = recentlyEditedFiles
        self.recentProjects = recentProjects
        self.preferences = preferences
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        recentFiles = try container.decodeIfPresent([URL].self, forKey: .recentFiles) ?? []
        recentlyEditedFiles = try container.decodeIfPresent([URL].self, forKey: .recentlyEditedFiles) ?? []
        recentProjects = try container.decodeIfPresent([URL].self, forKey: .recentProjects) ?? []
        preferences = try? container.decodeIfPresent(IDEPreferencesSnapshot.self, forKey: .preferences)
    }
}

/// One window's state: its project, tabs and panel layout. `windows.json` holds one of these per
/// window that was open, most recently key first, and every one of them is restored at launch.
struct IDEWindowSession: Codable {
    /// Which window this is, so it updates its own entry and no other. Files written before windows
    /// were stored one by one have none; `IDESessionFiles.loadWindows` assigns one.
    var windowID: UUID?
    var restoration: EditorRestorationState?
    var databaseConsoles: [UUID: IDEDatabaseConsoleBinding]?
    var databaseExplorer: IDEDatabaseExplorerState?
    var projectRootBookmark: Data?
    var sidebarWidth = IDEAppearance.Spacing.sidebarWidth
    var isSidebarVisible = false
    /// The left sidebar's selected tab and the tabs closed with ×.
    var sidebarTab: IDESidebarTab?
    var closedSidebarTabs: [IDESidebarTab]?
    var projectSidebarWidth = IDEAppearance.Spacing.sidebarWidth
    var isProjectSidebarVisible = true
    var isTerminalVisible = false
    var terminalHeight = IDEAppearance.Spacing.terminalDefaultHeight
    var terminalTabs: [IDETerminalTab]?
    var selectedTerminalTabID: UUID?
    var dockerContext: String?
    /// The agent panel, when it is docked beside the editor. A panel that was a page over the editor is
    /// not reopened: it would hide the files being restored.
    var isAgentPanelVisible: Bool?
    var agentPanelWidth: Double?
    /// The saved conversations the agent's chat tabs showed, and which one was selected.
    var agentChats: [UUID]?
    var agentSelectedChat: UUID?
    /// Editor or AI mode, and which half of AI mode; older files have neither and open in the editor.
    var windowMode: IDEWindowMode?
    var aiTab: IDEAITab?
    /// AI mode's Changes / Plan / Browser panel: whether it shows, which tab, and how wide.
    var isAIInspectorVisible: Bool?
    var aiInspectorTab: IDEAIInspectorTab?
    var aiInspectorWidth: Double?
    /// How wide the conversation is while a file is open beside it in AI mode; older files lack it.
    var aiChatSplitWidth: Double?

    static let empty = Self()

    init(
        windowID: UUID? = nil,
        restoration: EditorRestorationState? = nil,
        databaseConsoles: [UUID: IDEDatabaseConsoleBinding]? = nil,
        databaseExplorer: IDEDatabaseExplorerState? = nil,
        projectRootBookmark: Data? = nil,
        sidebarWidth: Double = IDEAppearance.Spacing.sidebarWidth,
        isSidebarVisible: Bool = false,
        projectSidebarWidth: Double = IDEAppearance.Spacing.sidebarWidth,
        isProjectSidebarVisible: Bool = true,
        isTerminalVisible: Bool = false,
        terminalHeight: Double = IDEAppearance.Spacing.terminalDefaultHeight,
        terminalTabs: [IDETerminalTab]? = nil,
        selectedTerminalTabID: UUID? = nil,
        dockerContext: String? = nil,
        sidebarTab: IDESidebarTab? = nil,
        closedSidebarTabs: [IDESidebarTab]? = nil,
        isAgentPanelVisible: Bool? = nil,
        agentPanelWidth: Double? = nil,
        agentChats: [UUID]? = nil,
        agentSelectedChat: UUID? = nil,
        windowMode: IDEWindowMode? = nil,
        aiTab: IDEAITab? = nil,
        isAIInspectorVisible: Bool? = nil,
        aiInspectorTab: IDEAIInspectorTab? = nil,
        aiInspectorWidth: Double? = nil,
        aiChatSplitWidth: Double? = nil
    ) {
        self.windowID = windowID
        self.restoration = restoration
        self.databaseConsoles = databaseConsoles
        self.databaseExplorer = databaseExplorer
        self.projectRootBookmark = projectRootBookmark
        self.sidebarWidth = sidebarWidth
        self.isSidebarVisible = isSidebarVisible
        self.sidebarTab = sidebarTab
        self.closedSidebarTabs = closedSidebarTabs
        self.projectSidebarWidth = projectSidebarWidth
        self.isProjectSidebarVisible = isProjectSidebarVisible
        self.isTerminalVisible = isTerminalVisible
        self.terminalHeight = terminalHeight
        self.terminalTabs = terminalTabs
        self.selectedTerminalTabID = selectedTerminalTabID
        self.dockerContext = dockerContext
        self.isAgentPanelVisible = isAgentPanelVisible
        self.agentPanelWidth = agentPanelWidth
        self.agentChats = agentChats
        self.agentSelectedChat = agentSelectedChat
        self.windowMode = windowMode
        self.aiTab = aiTab
        self.isAIInspectorVisible = isAIInspectorVisible
        self.aiInspectorTab = aiInspectorTab
        self.aiInspectorWidth = aiInspectorWidth
        self.aiChatSplitWidth = aiChatSplitWidth
    }

    private enum LegacyKeys: String, CodingKey {
        case gradleSidebarWidth
        case isGradleSidebarVisible
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        windowID = try? container.decodeIfPresent(UUID.self, forKey: .windowID)
        restoration = try container.decodeIfPresent(EditorRestorationState.self, forKey: .restoration)
        databaseConsoles = try? container.decodeIfPresent([UUID: IDEDatabaseConsoleBinding].self, forKey: .databaseConsoles)
        databaseExplorer = try? container.decodeIfPresent(IDEDatabaseExplorerState.self, forKey: .databaseExplorer)
        projectRootBookmark = try container.decodeIfPresent(Data.self, forKey: .projectRootBookmark)
        sidebarWidth = try container.decodeIfPresent(Double.self, forKey: .sidebarWidth)
            ?? IDEAppearance.Spacing.sidebarWidth
        isSidebarVisible = try container.decodeIfPresent(Bool.self, forKey: .isSidebarVisible) ?? false
        sidebarTab = try? container.decodeIfPresent(IDESidebarTab.self, forKey: .sidebarTab)
        closedSidebarTabs = try? container.decodeIfPresent([IDESidebarTab].self, forKey: .closedSidebarTabs)
        // These two were saved as `gradleSidebarWidth` / `isGradleSidebarVisible` before the right-hand
        // tool window belonged to whichever project system recognized the folder. A file written by
        // an older Umbra still restores; the new name wins when both are there.
        let legacy = try decoder.container(keyedBy: LegacyKeys.self)
        projectSidebarWidth = try container.decodeIfPresent(Double.self, forKey: .projectSidebarWidth)
            ?? legacy.decodeIfPresent(Double.self, forKey: .gradleSidebarWidth)
            ?? IDEAppearance.Spacing.sidebarWidth
        isProjectSidebarVisible = try container.decodeIfPresent(Bool.self, forKey: .isProjectSidebarVisible)
            ?? legacy.decodeIfPresent(Bool.self, forKey: .isGradleSidebarVisible)
            ?? true
        isTerminalVisible = try container.decodeIfPresent(Bool.self, forKey: .isTerminalVisible) ?? false
        terminalHeight = try container.decodeIfPresent(Double.self, forKey: .terminalHeight)
            ?? IDEAppearance.Spacing.terminalDefaultHeight
        terminalTabs = try container.decodeIfPresent([IDETerminalTab].self, forKey: .terminalTabs)
        selectedTerminalTabID = try container.decodeIfPresent(UUID.self, forKey: .selectedTerminalTabID)
        dockerContext = try container.decodeIfPresent(String.self, forKey: .dockerContext)
        isAgentPanelVisible = try container.decodeIfPresent(Bool.self, forKey: .isAgentPanelVisible)
        agentPanelWidth = try container.decodeIfPresent(Double.self, forKey: .agentPanelWidth)
        agentChats = try? container.decodeIfPresent([UUID].self, forKey: .agentChats)
        agentSelectedChat = try? container.decodeIfPresent(UUID.self, forKey: .agentSelectedChat)
        windowMode = try? container.decodeIfPresent(IDEWindowMode.self, forKey: .windowMode)
        aiTab = try? container.decodeIfPresent(IDEAITab.self, forKey: .aiTab)
        isAIInspectorVisible = try? container.decodeIfPresent(Bool.self, forKey: .isAIInspectorVisible)
        aiInspectorTab = try? container.decodeIfPresent(IDEAIInspectorTab.self, forKey: .aiInspectorTab)
        aiInspectorWidth = try? container.decodeIfPresent(Double.self, forKey: .aiInspectorWidth)
        aiChatSplitWidth = try? container.decodeIfPresent(Double.self, forKey: .aiChatSplitWidth)
    }

    /// The session written when this window's folder is going away: no project, no editor tabs, and
    /// every terminal in `homeDirectory`. Panel sizes stay. A Dock click then opens the Welcome screen
    /// instead of the folder that was open when the window closed.
    func closingFolder(homeDirectory: URL) -> Self {
        var session = self
        session.restoration = nil
        session.databaseConsoles = nil
        session.projectRootBookmark = nil
        session.isSidebarVisible = false
        session.isAgentPanelVisible = false
        session.agentChats = nil
        session.agentSelectedChat = nil
        let title = IDETerminalTab.defaultTitle(for: homeDirectory)
        session.terminalTabs = session.terminalTabs?.map { tab in
            var tab = tab
            tab.workingDirectory = homeDirectory
            tab.title = title
            return tab
        }
        return session
    }
}

/// Where the session files live and how they are read and written. A directory is passed in so the
/// store can be pointed at a temporary folder; `standard` is Application Support.
///
/// - `app.json`: `IDEAppSessionRecord`, shared by all windows.
/// - `windows.json`: `[IDEWindowSession]`, one per open window, most recently key first.
/// - `last-window.json`: the single window older versions kept; read once when `windows.json` does
///   not exist yet, and left untouched so a downgrade still finds its session.
/// - `session.json`: the pre-split file, likewise left untouched.
///
/// A file that is there but cannot be read is set aside as `<name>.damaged.json` before anything is
/// written in its place: `windows.json` holds the text of unsaved untitled tabs. One window entry that
/// does not decode costs that window, not the others.
struct IDESessionFiles {
    let directory: URL
    /// Told when a file was set aside.
    var report: @Sendable (_ title: String, _ detail: String) -> Void = IDEStoreFileReport.postNotification

    /// Application Support, with the old `session.json` migrated on first use.
    static let standard: IDESessionFiles = {
        #if DEBUG
        if let directory = IDEACPUITestBootstrap.sessionDirectory {
            let files = Self(directory: directory)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return files
        }
        #endif
        if let directory = sessionDirectoryOverride(arguments: CommandLine.arguments) {
            // A profile of its own: no restored windows, recents or preferences snapshot from the
            // real files, and nothing written back to them. Nothing is migrated into it either.
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return Self(directory: directory)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let files = Self(directory: base.appendingPathComponent("com.umbra.editor", isDirectory: true))
        files.migrateLegacySessionIfNeeded()
        return files
    }()

    /// The folder named by `--session-dir <path>` (or `--session-dir=<path>`), else nil. Pointing it
    /// at an empty folder starts Umbra with a clean session, for recordings and screenshots that
    /// must not show the user's own tabs. Only the session files move; preferences, trust and
    /// caches stay where they are. A missing or empty value is ignored rather than guessed.
    static func sessionDirectoryOverride(arguments: [String]) -> URL? {
        for (index, argument) in arguments.enumerated() {
            let path: String?
            if argument == "--session-dir" {
                path = arguments.indices.contains(index + 1) ? arguments[index + 1] : nil
            } else if argument.hasPrefix("--session-dir=") {
                path = String(argument.dropFirst("--session-dir=".count))
            } else {
                continue
            }
            guard let path, !path.isEmpty, !path.hasPrefix("--") else {
                return nil
            }
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
        }
        return nil
    }

    var legacyURL: URL { directory.appendingPathComponent("session.json") }
    var appURL: URL { directory.appendingPathComponent("app.json") }
    var windowURL: URL { directory.appendingPathComponent("last-window.json") }
    var windowsURL: URL { directory.appendingPathComponent("windows.json") }

    /// Nil when the file is missing or unreadable, so callers fall back to defaults.
    func loadApp() -> IDEAppSessionRecord? { try? read(IDEAppSessionRecord.self, at: appURL) }
    func loadWindow() -> IDEWindowSession? { try? read(IDEWindowSession.self, at: windowURL) }

    /// Each save replaces its file atomically, so a failed write leaves the previous file as it
    /// was, and throws ``IDESessionWriteError`` so the caller can say so.
    func saveApp(_ record: IDEAppSessionRecord) throws { try write(record, to: appURL) }
    func saveWindow(_ session: IDEWindowSession) throws { try write(session, to: windowURL) }

    /// Every stored window, most recently key first. Without a `windows.json` the old single window
    /// is the only one. Entries that have no `windowID` get one, and the file is written then, so
    /// the id a window adopts is the id the file already holds.
    func loadWindows() -> [IDEWindowSession] { (try? storedWindows()) ?? [] }

    /// Throws when the file is there and could not be read just now (no permission, no file
    /// descriptors left): writing one window over it would drop the others.
    private func storedWindows() throws -> [IDEWindowSession] {
        var windows: [IDEWindowSession]
        var needsWrite = false
        if let stored = try read([Lossy<IDEWindowSession>].self, at: windowsURL) {
            windows = stored.compactMap(\.value)
            if windows.count != stored.count {
                setAside(windowsURL, keepingOriginal: true)
                needsWrite = true
            }
        } else if let legacy = loadWindow() {
            windows = [legacy]
            needsWrite = true
        } else {
            return []
        }
        for index in windows.indices where windows[index].windowID == nil {
            windows[index].windowID = UUID()
            needsWrite = true
        }
        // Best effort: the ids are returned either way, and the next save writes them.
        if needsWrite { try? saveWindows(windows) }
        return windows
    }

    func saveWindows(_ windows: [IDEWindowSession]) throws { try write(windows, to: windowsURL) }

    /// Stores `session` as its window's entry: in place when the window is already listed, at the
    /// front when it is new. A session with no `windowID` cannot be matched and is ignored.
    func upsertWindow(_ session: IDEWindowSession) throws {
        guard let id = session.windowID else {
            return
        }
        var windows = try storedWindows()
        if let index = windows.firstIndex(where: { $0.windowID == id }) {
            windows[index] = session
        } else {
            windows.insert(session, at: 0)
        }
        try saveWindows(windows)
    }

    /// Drops a window's entry; writes nothing when it has none.
    func removeWindow(id: UUID) throws {
        let windows = try storedWindows()
        guard windows.contains(where: { $0.windowID == id }) else {
            return
        }
        try saveWindows(windows.filter { $0.windowID != id })
    }

    /// First launch after the split: turns `session.json` into `app.json` and `last-window.json`.
    /// Does nothing once `app.json` exists, or when there is no readable old session. The old file
    /// is left as it is.
    func migrateLegacySessionIfNeeded() {
        let fileManager = FileManager.default
        guard !fileManager.fileExists(atPath: appURL.path),
              let legacy = try? read(IDELegacySession.self, at: legacyURL) else { return }
        let (app, window) = legacy.split()
        // A failed migration is tried again at the next launch: `app.json` is still missing.
        try? saveApp(app)
        if !fileManager.fileExists(atPath: windowURL.path) {
            try? saveWindow(window)
        }
    }

    /// Nil when there is no file, or none that decodes.
    private func read<T: Decodable>(_ type: T.Type, at url: URL) throws -> T? {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw IDESessionWriteError(url: url, stage: .writing, underlying: error)
        }
        if let value = try? JSONDecoder().decode(type, from: data) {
            return value
        }
        // The next save would replace it, and with it whatever could still be rescued.
        if url == windowsURL || url == appURL { setAside(url, keepingOriginal: false) }
        return nil
    }

    private func setAside(_ url: URL, keepingOriginal: Bool) {
        let copy = IDEDamagedFile.unusedCopyURL(for: url)
        do {
            if keepingOriginal {
                try FileManager.default.copyItem(at: url, to: copy)
            } else {
                try FileManager.default.moveItem(at: url, to: copy)
            }
        } catch {
            return
        }
        report("Part of the Last Session Could Not Be Read", "\(url.path) is damaged. A copy is kept at \(copy.path).")
    }

    /// Decodes to nil instead of failing the list it is in.
    private struct Lossy<Value: Decodable>: Decodable {
        let value: Value?

        init(from decoder: Decoder) throws {
            value = try? Value(from: decoder)
        }
    }

    /// Encodes and replaces `url` atomically (a temporary file renamed over it), so an interrupted
    /// or failed write never leaves a half-written session: the previous file stays as it was.
    private func write<T: Encodable>(_ value: T, to url: URL) throws {
        let data: Data
        do {
            data = try JSONEncoder().encode(value)
        } catch {
            throw IDESessionWriteError(url: url, stage: .encoding, underlying: error)
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw IDESessionWriteError(url: url, stage: .directory, underlying: error)
        }
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            throw IDESessionWriteError(url: url, stage: .writing, underlying: error)
        }
    }
}

/// A session or recovery file that could not be written. The previous file is unchanged: every
/// write goes to a temporary file that is renamed over it only once complete.
struct IDESessionWriteError: Error, LocalizedError {
    enum Stage: String, Sendable {
        case encoding
        case directory
        case writing
    }

    let url: URL
    let stage: Stage
    let underlying: any Error

    /// The POSIX code underneath Foundation's error, when there is one.
    var posixCode: POSIXErrorCode? {
        Self.posixCode(of: underlying)
    }

    static func posixCode(of error: any Error) -> POSIXErrorCode? {
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain {
            return POSIXErrorCode(rawValue: Int32(nsError.code))
        }
        if let inner = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            return posixCode(of: inner)
        }
        if nsError.domain == NSCocoaErrorDomain {
            switch nsError.code {
            case NSFileWriteOutOfSpaceError:
                return .ENOSPC
            case NSFileWriteNoPermissionError, NSFileReadNoPermissionError:
                return .EACCES
            case NSFileWriteVolumeReadOnlyError:
                return .EROFS
            default:
                return nil
            }
        }
        return nil
    }

    var isDiskFull: Bool { posixCode == .ENOSPC || posixCode == .EDQUOT }
    var isPermissionDenied: Bool { posixCode == .EACCES || posixCode == .EPERM || posixCode == .EROFS }

    /// A short reason for the notification: what the user can do something about.
    var reason: String {
        if isDiskFull {
            return "The disk is full."
        }
        if isPermissionDenied {
            return "Umbra does not have permission to write to \(url.deletingLastPathComponent().path)."
        }
        switch stage {
        case .encoding:
            return "The session could not be encoded."
        case .directory:
            return "The folder \(url.deletingLastPathComponent().path) could not be created."
        case .writing:
            return (underlying as NSError).localizedDescription
        }
    }

    var errorDescription: String? { "Couldn't write \(url.lastPathComponent): \(reason)" }
}

/// The app's own `windows.json`, for the workspace and root view.
enum IDEWindowSessionStore {
    /// Every window to restore, most recently key first.
    static func loadAll() -> [IDEWindowSession] {
        IDESessionLaunchCache.windows() ?? IDESessionFiles.standard.loadWindows()
    }

    /// The window restored first: its layout is also what a new blank window opens at.
    static func load() -> IDEWindowSession {
        loadAll().first ?? .empty
    }

    /// Stores one window's session under its `windowID`.
    @MainActor
    static func save(_ session: IDEWindowSession) {
        IDESessionLaunchCache.invalidate()
        IDESessionWriteReporter.shared.record { try IDESessionFiles.standard.upsertWindow(session) }
    }

    @MainActor
    static func remove(windowID: UUID) {
        IDESessionLaunchCache.invalidate()
        IDESessionWriteReporter.shared.record { try IDESessionFiles.standard.removeWindow(id: windowID) }
    }

    /// Replaces the whole list: at quit (every open window) and when the last window closes (just that one).
    @MainActor
    static func replaceAll(_ sessions: [IDEWindowSession]) {
        IDESessionLaunchCache.invalidate()
        IDESessionWriteReporter.shared.record { try IDESessionFiles.standard.saveWindows(sessions) }
    }
}

/// The first window reads `windows.json` twice (the root view's panel widths, then bootstrap).
/// Launch starts the read before the workspace exists, and every load until the next save shares it.
enum IDESessionLaunchCache {
    private final class State: @unchecked Sendable {
        let condition = NSCondition()
        var generation = 0
        var started = false
        var ready = false
        var windows: [IDEWindowSession]?
    }

    private static let state = State()

    /// Begins the read. The file's directory is resolved on the caller (the main thread) so the
    /// static store is initialized there; the decode itself is not.
    static func start() {
        state.condition.lock()
        guard !state.started else {
            state.condition.unlock()
            return
        }
        state.started = true
        state.ready = false
        let token = state.generation
        state.condition.unlock()
        let files = IDESessionFiles.standard
        DispatchQueue.global(qos: .userInitiated).async {
            let loaded = files.loadWindows()
            state.condition.lock()
            if token == state.generation {
                state.windows = loaded
                state.ready = true
            }
            state.condition.broadcast()
            state.condition.unlock()
        }
    }

    /// Drops a read that a save has since made stale.
    static func invalidate() {
        state.condition.lock()
        state.generation += 1
        state.windows = nil
        state.ready = false
        state.started = false
        state.condition.broadcast()
        state.condition.unlock()
    }

    /// The launch read, once it exists. Nil when launch did not start one (tests): the caller reads
    /// the file itself. Waits when the read is still in flight, which is the remainder after it
    /// overlapped the workspace coming up.
    static func windows() -> [IDEWindowSession]? {
        state.condition.lock()
        guard state.started else {
            state.condition.unlock()
            return nil
        }
        while state.started, !state.ready {
            state.condition.wait()
        }
        let windows = state.windows
        state.condition.unlock()
        return windows
    }
}

/// Tells the user when the session could not be written, once per run of failures, and again when
/// writing works after a failure. The session files are replaced atomically, so a failure leaves
/// the last good session on disk; what is lost is only what changed since.
@MainActor
final class IDESessionWriteReporter {
    static let shared = IDESessionWriteReporter()

    init() {}

    /// What a failure or a recovery is told to: the most recent window's notification centre.
    /// Replaceable in tests.
    var post: (_ title: String, _ detail: String, _ severity: IDENotificationSeverity) -> Void = { title, detail, severity in
        IDEWindowRegistry.shared.workspaces.first?.notifications.post(
            title, detail: detail, category: .general, severity: severity
        )
    }

    /// The failure being reported, until a write succeeds.
    private(set) var currentFailure: IDESessionWriteError?
    /// Every failure seen since launch (bounded), for tests and diagnostics.
    private(set) var failureCount = 0

    /// Runs one session write and reports its outcome. Returns whether it succeeded.
    @discardableResult
    func record(_ write: () throws -> Void) -> Bool {
        do {
            try write()
            succeeded()
            return true
        } catch let error as IDESessionWriteError {
            failed(error)
        } catch {
            failed(IDESessionWriteError(url: IDESessionFiles.standard.directory, stage: .writing, underlying: error))
        }
        return false
    }

    func failed(_ error: IDESessionWriteError) {
        failureCount += 1
        Logger(subsystem: "com.umbra.editor", category: "session").error("Session write failed: \(error.localizedDescription)")
        guard currentFailure == nil else {
            currentFailure = error
            return
        }
        currentFailure = error
        post(
            "Umbra couldn't save the window session",
            "\(error.reason) The last saved session is kept; tabs and layout changed since then will not be restored if Umbra quits unexpectedly.",
            .error
        )
    }

    func succeeded() {
        guard currentFailure != nil else {
            return
        }
        currentFailure = nil
        post("The window session is being saved again", "Umbra could write its session files again.", .success)
    }

    /// Test seam: forget any failure.
    func reset() {
        currentFailure = nil
        failureCount = 0
    }
}
