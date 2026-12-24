import Foundation

/// What a new window opens as. The first-run guide and Settings ▸ General choose it; any window can
/// still switch modes afterwards (View menu), and a restored window comes back in the mode it was
/// saved in, so this only decides the window that has nothing to restore.
enum IDEStartupMode: String, CaseIterable, Identifiable, Sendable {
    /// The editor as it always was. First because it is the default.
    case ide
    /// AI mode on Code.
    case agentic
    /// A full-window terminal: the bottom panel's shells covering the editor.
    case terminal

    var id: String { rawValue }

    static let `default`: IDEStartupMode = .ide

    /// The names the View menu and the toolbar use for the same three modes.
    var title: String {
        switch self {
        case .terminal: "Terminal"
        case .agentic: "AI Mode"
        case .ide: "Editor"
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
            "A terminal that fills the window. Opening a file brings up the editor, with the terminal docked below it."
        case .agentic:
            "A chat with a coding agent that works in your project. You choose the agent or model first. The editor is one click away."
        case .ide:
            "The code editor with its sidebar, tabs and tool windows."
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
