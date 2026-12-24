import Foundation

/// One page of Settings: what the sidebar row shows and what the search field matches. The built-in
/// pages are static members; a language module adds its own through ``IDEPreferencesPane`` and they
/// slot in between Project and Agent (``ordered(with:)``).
struct IDEPreferencesDomain: Hashable, Identifiable {
    let id: String
    let title: String
    let symbol: String
    /// What the search field matches besides the title: the settings the page holds.
    let searchTerms: [String]
    /// Whether the editor type preview sits under the page.
    let showsTypePreview: Bool

    init(id: String, title: String, symbol: String, searchTerms: [String] = [], showsTypePreview: Bool = false) {
        self.id = id
        self.title = title
        self.symbol = symbol
        self.searchTerms = searchTerms
        self.showsTypePreview = showsTypePreview
    }

    static func == (lhs: IDEPreferencesDomain, rhs: IDEPreferencesDomain) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }

    static let general = IDEPreferencesDomain(
        id: "general", title: "General", symbol: "gearshape",
        searchTerms: [
            "local history", "retention", "revisions", "days", "megabytes", "open with empty file", "empty file", "untitled",
            "startup", "launch", "welcome", "mode", "open new windows in", "terminal", "agentic", "agent", "ai mode", "editor",
            "ide", "ghostty"
        ]
    )
    static let editor = IDEPreferencesDomain(
        id: "editor", title: "Editor", symbol: "chevron.left.forwardslash.chevron.right",
        searchTerms: ["theme", "color", "font", "font size", "line height", "typography", "markdown headings", "tab width", "indent", "spaces", "line numbers", "folding", "word wrap", "minimap", "scrollbars", "right margin", "page guide", "method separators", "occurrences", "invisible characters", "metal", "renderer", "keymap", "keyboard", "vim", "sublime", "intellij", "shortcuts", "command completion", "full line", "inline", "postfix", "hugging face", "model", "download", "focus", "typewriter", "distraction free", "focus mode", "writing"],
        showsTypePreview: true
    )
    static let inlayHints = IDEPreferencesDomain(
        id: "inlay-hints", title: "Inlay Hints", symbol: "text.bubble",
        searchTerms: ["editor", "parameter names", "inferred types", "lambda", "chains", "code vision", "JDK", "LSP", "exclusions"]
    )
    static let saving = IDEPreferencesDomain(
        id: "saving", title: "Saving", symbol: "square.and.arrow.down",
        searchTerms: ["save", "autosave", "idle", "focus", "terminal", "seconds", "actions on save", "reformat", "format", "optimize imports", "imports", "code cleanup", "trailing spaces", "whitespace", "newline", "end of file", "build", "mark modified", "unsaved", "tabs", "modified"]
    )
    static let appearance = IDEPreferencesDomain(
        id: "appearance", title: "Appearance", symbol: "paintbrush",
        searchTerms: ["ui theme", "match system", "light", "dark", "color scheme", "appearance", "visual studio", "resharper", "umbra light", "interface", "ui font", "ui font size", "interface font", "sf compact", "welcome", "background", "starfield", "deep space", "stars", "animation"]
    )
    static let markdown = IDEPreferencesDomain(
        id: "markdown", title: "Markdown", symbol: "doc.richtext",
        searchTerms: ["markdown", "preview", "reading", "font", "font size", "typeface", "serif", "new york", "line spacing", "line length", "characters per line", "measure", "headings", "heading alignment", "centered", "number headings", "numbered", "outline", "indent paragraphs", "justify", "tables", "table columns", "padded", "compact", "light mode", "dark mode", "appearance", "diagrams", "mermaid", "export", "animation", "animate", "fade", "scale", "side by side", "alongside", "split", "live", "layout"]
    )
    static let terminal = IDEPreferencesDomain(
        id: "terminal", title: "Terminal", symbol: "apple.terminal",
        searchTerms: ["ghostty", "shell", "zsh", "bash", "login shell", "command", "arguments", "environment", "env", "term", "colorterm", "starting folder", "working-directory", "font-family", "font-size", "adjust-cell-height", "padding", "window-padding", "palette", "ansi", "colors", "foreground", "background", "selection", "cursor", "cursor-style", "cursor-style-blink", "blink", "faint-opacity", "scrollback", "scrollback-limit", "option as meta", "macos-option-as-alt", "alt", "bell", "bell-features", "copy-on-select", "copy on select", "mouse-hide-while-typing", "hide mouse", "scroll-to-bottom", "paste", "clipboard-paste-protection", "clipboard", "clipboard-read", "clipboard-write", "osc 52", "notifications", "desktop-notifications", "osc 9", "title", "title-report", "security"]
    )
    static let docker = IDEPreferencesDomain(
        id: "docker", title: "Docker", symbol: "shippingbox",
        searchTerms: ["container", "compose", "buildx", "executable", "cli", "context"]
    )
    static let project = IDEPreferencesDomain(
        id: "project", title: "Project", symbol: "folder",
        searchTerms: [
            "explorer", "flatten packages", "git", "version control", "pull", "update project", "merge", "rebase", "branch",
            "protected branches", "fetch"
        ]
    )
    static let github = IDEPreferencesDomain(
        id: "github", title: "GitHub", symbol: "arrow.triangle.branch",
        searchTerms: ["accounts", "repository", "sign in", "authentication", "log in", "pull request", "clone", "publish"]
    )
    static let privacy = IDEPreferencesDomain(
        id: "privacy", title: "Privacy", symbol: "hand.raised",
        searchTerms: ["telemetry", "analytics", "usage data", "posthog", "error tracking", "error reports", "crash reports", "crashes", "api key", "host", "anonymous id"]
    )
    static let agent = IDEPreferencesDomain(
        id: "agent", title: "Agent", symbol: "sparkles",
        searchTerms: ["agent", "ai", "model", "openai", "ollama", "mlx", "api key", "provider", "plan", "approve edits", "autonomy", "context", "compaction", "history", "conversations", "secrets", "protected files", "environment", "steps", "iterations", "adapters", "acp", "codex", "claude code", "gemini", "opencode", "install", "update", "node", "npm", "version", "rollback"]
    )

    /// The pages before the language modules' and the one after them.
    static let leading: [IDEPreferencesDomain] = [.general, .editor, .markdown, .saving, .appearance, .terminal, .docker, .project, .github, .privacy]

    /// Built-in pages with `modules`' in the middle, in the order they have always had.
    static func ordered(with modules: [IDEPreferencesDomain]) -> [IDEPreferencesDomain] {
        leading + modules + [.agent]
    }

    func matches(_ query: String) -> Bool {
        let query = query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return true }
        return title.localizedCaseInsensitiveContains(query)
            || searchTerms.contains { $0.localizedCaseInsensitiveContains(query) }
    }

    /// The page Return in the search field opens: one whose title starts with `query` before one that
    /// only holds a matching setting, so typing a page's name reaches that page.
    static func submitTarget(for query: String, in domains: [IDEPreferencesDomain]) -> IDEPreferencesDomain? {
        let query = query.trimmingCharacters(in: .whitespaces)
        let named = domains.first {
            !query.isEmpty && $0.title.range(of: query, options: [.anchored, .caseInsensitive]) != nil
        }
        return named ?? domains.first
    }

    /// Next or previous page in `domains`. Stays on the first or last rather than wrapping.
    static func moving(from current: IDEPreferencesDomain, in domains: [IDEPreferencesDomain], by delta: Int) -> IDEPreferencesDomain {
        guard !domains.isEmpty else { return current }
        let index = domains.firstIndex(of: current) ?? 0
        return domains[min(max(index + delta, 0), domains.count - 1)]
    }
}
