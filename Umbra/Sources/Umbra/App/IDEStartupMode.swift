import Foundation

/// What a new window opens as. The first-run guide and Settings ▸ General choose it; any window can
/// still switch modes afterwards (View menu), and a restored window comes back in the mode it was
/// saved in, so this only decides the window that has nothing to restore.
enum IDEStartupMode: String, CaseIterable, Identifiable, Sendable {
    /// A full-window terminal: the bottom panel's shells covering the editor.
    case terminal
    /// AI mode on Code.
    case agentic
    /// The editor as it always was.
    case ide

    var id: String { rawValue }

    static let `default`: IDEStartupMode = .ide

    var title: String {
        switch self {
        case .terminal: "Terminal"
        case .agentic: "Agentic"
        case .ide: "IDE"
        }
    }

    var symbolName: String {
        switch self {
        case .terminal: "terminal"
        case .agentic: "bubbles.and.sparkles"
        case .ide: "chevron.left.forwardslash.chevron.right"
        }
    }

    /// One line for the first-run guide and Settings.
    var detail: String {
        switch self {
        case .terminal:
            "A full-window terminal, like Ghostty. Files and projects still open: opening a file brings up the editor with the terminal docked below."
        case .agentic:
            "Opens in AI mode on Code, the agent working in your project. The editor is one click away."
        case .ide:
            "The editor with its sidebar, tabs and tool windows. Today's Umbra."
        }
    }

    /// The window mode a window shows when it starts in this mode.
    var windowMode: IDEWindowMode {
        switch self {
        case .terminal: .terminal
        case .agentic: .ai
        case .ide: .editor
        }
    }
}
