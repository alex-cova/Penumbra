import Galaxy from "./Galaxy";
import { Showcase } from "./showcase";
import { InstallCmd } from "./install-cmd";

const repo = "https://github.com/alex-cova/Penumbra";
const releases = repo + "/releases";
const docs = repo + "/blob/main/Umbra/README.md";

function Logo() {
  return <a className="logo" href="#top"><img src="/umbra.png" alt="" width="42" height="42"/>Umbra</a>;
}

function Download() {
  return <a className="btn primary" href={releases + "/latest"}>
    <svg width="20" height="22" viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">
      <path d="M17.05 12.54c.03 3.43 3 4.57 3.03 4.59-.03.08-.47 1.63-1.56 3.22-.94 1.37-1.91 2.74-3.45 2.77-1.51.03-2-.9-3.73-.9-1.72 0-2.26.87-3.69.93-1.48.06-2.61-1.48-3.56-2.85C2.15 17.5.67 12.4 2.67 8.94a5.54 5.54 0 0 1 4.68-2.83c1.46-.03 2.84.98 3.73.98.9 0 2.57-1.21 4.33-1.03.74.03 2.81.3 4.14 2.25-.11.07-2.53 1.48-2.5 4.23M14.22 4.2C15 3.25 15.53 1.92 15.39.6c-1.13.05-2.5.75-3.31 1.7-.73.84-1.37 2.18-1.2 3.46 1.26.1 2.55-.64 3.34-1.56"/>
    </svg>Download for macOS
  </a>;
}

const featureGroups = [
  {
    id: "editing",
    title: "Editing",
    items: [
      "Metal text rendering",
      "Large files through a memory-mapped buffer",
      "Minimap, folding, focus mode and typewriter scrolling",
      "Multi-cursor and column selection",
      "Vim mode with modal editing",
      "Sublime-style keymap, with IntelliJ and default keymaps too",
      "Find and replace with regex captures and batch replace",
      "Smart indent, character pairs, surround-with and line moves",
      "Invisibles, page guide and line numbers",
      "Bookmarks and back and forward navigation",
    ],
  },
  {
    id: "project",
    title: "Project",
    items: [
      "Explorer, split panes, tabs and a window per project",
      "Swift and Java project templates",
      "Session restore",
      "Command palette, go to file, line and symbol",
      "Find in files",
      "Edit excerpts from search results, usages or problems across multiple files in one tab",
      "Problems panel",
      "Local history of every save",
    ],
  },
  {
    id: "git",
    title: "Git and GitHub",
    items: [
      "Clone repositories, switch branches, stash changes and resolve merge conflicts",
      "Stage, commit and push changes",
      "Diff tabs, change markers and line-by-line blame",
      "Commit history with a branch graph and history for individual declarations",
      "Browse GitHub repositories and open remote files",
    ],
  },
  {
    id: "java",
    title: "Java, Gradle and Spring",
    items: [
      "Gradle sync and tasks, with Maven, SwiftPM and npm projects recognised",
      "Completion, inspections and refactoring for Java",
      "Structural search and replace for Java with a diff preview",
      "Spring beans, endpoints and configuration",
      "On-demand vulnerability checks for Gradle and Maven dependencies through OSV",
      "Run configurations and a test gutter",
      "JDI debugger",
      "Coverage with JaCoCo",
      "Profiling with Java Flight Recorder and a flame graph",
      "Explore objects and class histograms in Java heap dumps (.hprof)",
      "Class and dependency diagrams",
    ],
  },
  {
    id: "intelligence",
    title: "Intelligence",
    items: [
      "Symbol-index completion",
      "Hover, go to definition and find usages",
      "Rename with preview",
      "Inlay hints and code vision",
      "Native Java, TypeScript and Swift intelligence",
      "Language servers over LSP",
      "SwiftUI previews beside the code",
    ],
  },
  {
    id: "languages",
    title: "Languages",
    items: [
      "Tree-sitter highlighting that updates as you type",
      "Swift, Java, Kotlin, Go and Rust",
      "JavaScript, TypeScript and Python",
      "JSON, YAML, HTML, Markdown, SQL and HTTP",
      "Injected languages, such as CSS and JavaScript inside HTML",
    ],
  },
  {
    id: "tools",
    title: "Built-in tools",
    items: [
      "Integrated terminal",
      "Docker containers, logs, resource usage and Compose",
      "Database connections, SQL completion, query history and editable results",
      "Run and debug windows, with JDI for Java and DAP for Swift and JavaScript",
      "Image editing with cropping, curves and filters",
      "Hex editor",
      "CSV table preview",
      "Markdown and JSON diagram preview",
      "HTTP client with variables and cookies",
      "Text tools: encode and decode, JSON format, JWT decode and hashes",
    ],
  },
  {
    id: "agent",
    title: "Coding agent",
    items: [
      "Chat docked beside the editor or full width",
      "External coding agents through the Agent Client Protocol (ACP)",
      "Connect tools through Model Context Protocol (MCP) servers",
      "Search chat history, rewind a conversation or fork it into a new thread",
      "Schedule recurring tasks and track background jobs",
      "Delegate tasks to subagents and review their changes",
      "Reads, searches and edits your real workspace, including unsaved buffers",
      "Edits land in open tabs, so undo works, and Revert run restores the checkpoint",
      "Shell, Gradle and test tasks, with your approval",
      "Plan, ask and auto permission modes",
      "File mentions, slash commands and project skills",
      "Instructions from AGENTS.md or CLAUDE.md",
      "Meta Muse, OpenAI-compatible APIs, Ollama, and Apple Intelligence",
      "Pull models in Umbra and run them locally on your Mac with MLX",
      "Keys stay in the Keychain",
    ],
  },
];

const highlights = [
  ["Edit", "Move through large files", "Penumbra maps large files into memory and renders text with Metal. Use multiple cursors within a file or open search results from several files in one editable tab."],
  ["AI", "Work with an agent", "Ask the agent to work with unsaved tabs, review its edits and undo them in place. Connect an ACP agent, use Ollama or pull and run models on your Mac with MLX."],
  ["Swift", "Preview as you build", "Keep a SwiftUI preview beside the source. Follow definitions across your project, check rename previews and debug Swift with a debug adapter."],
  ["Java", "Trace a slow method", "Sync Gradle, run tests from the gutter and step through code with JDI. Record a Java Flight Recorder profile and explore the flame graph."],
  ["Data", "Query your database", "Browse schemas, run a selection of SQL and inspect the results in an editable grid. Reopen a query from history or explore related rows."],
  ["Services", "Follow a request", "Check Docker container logs and resource usage, send a request from an HTTP file and inspect the response beside your project."],
];

export default function Home() {
  return <>
    <header id="top"><div className="wrap bar">
      <Logo/>
      <nav>
        <a href="#features">Features</a>
        <a href="#new">What’s new</a>
        <a href={docs}>Documentation ↗</a>
        <a href={repo}>GitHub ↗</a>
      </nav>
      <a className="btn small" href="#install">Download</a>
    </div></header>
    <main>
      <section className="hero">
        <Galaxy/>
        <a className="announcement" href="#new"><span/>Umbra 1.7 <b/> What’s new →</a>
        <h1>The code editor for <em>macOS.</em></h1>
        <p>Built with coding agents in mind.<br/> Bring your existing AI subscription to Umbra through Codex, Claude Code or GitHub Copilot.</p>
        <div className="actions"><Download/><a className="btn" href="#features">Explore features <span>↓</span></a></div>
        <Showcase/>
      </section>
      <section className="wrap block" id="features">
        <small>Features</small>
        <h2>Inside Umbra</h2>
        <div className="grid">{highlights.map(([category,title,body]) =>
          <article key={category}><small>{category}</small><h3>{title}</h3><p>{body}</p></article>
        )}</div>
        <h3>All features</h3>
        {featureGroups.map(group => <details key={group.id} id={group.id}>
          <summary>{group.title}</summary>
          <ul>{group.items.map(item => <li key={item}>{item}</li>)}</ul>
        </details>)}
      </section>
      <section className="wrap block news" id="new">
        <small>Umbra 1.7</small>
        <h2>What’s new</h2>
        <p>Turn on Vim mode in Settings, connect an external coding agent over ACP, or inspect a running service through Docker logs and SQL queries.</p>
        <p><strong>In development</strong> · Edit predictions suggest your next change or caret move. Inline assist streams edits directly in the editor.</p>
        <a className="btn" href={releases}>Release notes ↗</a>
      </section>
      <section id="install">
        <h2>Get Umbra</h2>
        <p>Requires macOS 26 and Apple silicon. Unzip the release and move Umbra.app to Applications.</p>
        <Download/>
        <InstallCmd/>
        <a href={repo + "#build-from-source"}>Build from source ↗</a>
      </section>
    </main>
    <footer className="wrap bar"><Logo/><a href={docs}>Documentation</a><a href={repo}>GitHub</a>
      <a href={repo + "/blob/main/LICENSE"}>License</a><a href={repo + "/security"}>Security</a>
    </footer>
  </>;
}
