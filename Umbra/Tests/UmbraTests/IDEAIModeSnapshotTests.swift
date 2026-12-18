// swiftlint:disable file_length
import AgentKit
import AppKit
import SwiftUI
@testable import Umbra
import UmbraAgentSupport
import XCTest

/// Answers Ollama's model list from memory.
private final class SheetTransport: LLMTransport, @unchecked Sendable {
    func open(_ request: URLRequest) async throws -> LLMHTTPResponse {
        let (status, data) = try await fetch(request)
        return LLMHTTPResponse(status: status, lines: AsyncThrowingStream { continuation in
            continuation.yield(String(decoding: data, as: UTF8.self))
            continuation.finish()
        })
    }

    func fetch(_ request: URLRequest) async throws -> (status: Int, data: Data) {
        switch request.url?.path {
        case "/api/tags":
            return (200, Data((#"{"models":[{"name":"qwen3:8b","size":5200000000,"details":{"parameter_size":"8.2B","quantization_level":"Q4_K_M"}},"#
                + #"{"name":"llama3.2:1b","size":1300000000,"details":{"parameter_size":"1.2B","quantization_level":"Q8_0"}}]}"#).utf8))
        case "/api/show":
            let body = (try? JSONValue(parsing: String(decoding: request.httpBody ?? Data(), as: UTF8.self))) ?? .null
            let tools = body["model"]?.stringValue == "qwen3:8b"
            return (200, Data((tools ? #"{"capabilities":["completion","tools","thinking"]}"# : #"{"capabilities":["completion"]}"#).utf8))
        default:
            return (404, Data())
        }
    }
}

/// Draws AI mode offscreen so its layout can be looked at. Writes PNGs only when `AI_MODE_PNG_DIR` is set;
/// otherwise it only checks that each view lays out to a real size.
@MainActor
final class IDEAIModeSnapshotTests: XCTestCase, @unchecked Sendable {
    private var workspace: IDEWorkspace!
    private var base: URL!

    override func setUpWithError() throws {
        try MainActor.assumeIsolated {
            IDEWorkspace.isSessionPersistenceEnabled = false
            base = FileManager.default.temporaryDirectory.appendingPathComponent("ai-snap-\(UUID().uuidString)", isDirectory: true)
                .resolvingSymlinksInPath()
            try FileManager.default.createDirectory(at: base.appendingPathComponent("MyProject"), withIntermediateDirectories: true)
            workspace = IDEWorkspace()
            workspace.bootstrap()
        }
    }

    override func tearDownWithError() throws {
        MainActor.assumeIsolated {
            workspace.teardown()
            workspace = nil
            IDEWorkspace.isSessionPersistenceEnabled = true
            try? FileManager.default.removeItem(at: base)
        }
    }

    private func render(_ name: String, width: CGFloat = 1_100, height: CGFloat = 720) async throws {
        var sidebarWidth = 240.0
        var inspectorWidth = IDEAIInspector.defaultWidth
        let view = IDEAIModeView(
            sidebarWidth: Binding(get: { sidebarWidth }, set: { sidebarWidth = $0 }),
            inspectorWidth: Binding(get: { inspectorWidth }, set: { inspectorWidth = $0 }))
            .environment(workspace)
            .frame(width: width, height: height)
            .background(IDEAppearance.ColorToken.window)
            .preferredColorScheme(IDEAppearance.preferredColorScheme)
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: width, height: height)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        // Let SwiftUI run its task and onAppear work. Sleeping (not spinning the run loop) lets the
        // main actor take the results of work a view started.
        try? await Task.sleep(for: .milliseconds(400))
        host.layoutSubtreeIfNeeded()
        if name == "background-project-thread" {
            // The project panel mounts after the outer view has acquired its presentation host.
            try await Task.sleep(for: .milliseconds(350))
            host.layoutSubtreeIfNeeded()
        }
        XCTAssertGreaterThan(host.fittingSize.width, 0)
        guard let directory = ProcessInfo.processInfo.environment["AI_MODE_PNG_DIR"],
              let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
            return
        }
        host.cacheDisplay(in: host.bounds, to: rep)
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: directory).appendingPathComponent("\(name).png"))
    }

    /// Runs `body` with the light or dark UI scheme and puts the saved one back, so a snapshot pass can
    /// draw both without leaving the process in the wrong theme.
    private func withScheme(dark: Bool, _ body: () async throws -> Void) async rethrows {
        let store = IDEThemeStore.shared
        let saved = store.scheme
        store.setScheme(dark ? IDEUmbraUIColorScheme.shared : IDEUmbraLightUIColorScheme.shared)
        defer { store.setScheme(saved) }
        try await body()
    }

    /// Both placements, both appearances, at the widths the plan names: the dock's minimum, 379 and 380 around
    /// the transcript's minimap breakpoint, and AI mode with the inspector closed and open. One deterministic
    /// conversation (`IDEAgentChatFixture`) is built up checkpoint by checkpoint. With `AI_MODE_PNG_DIR` set this
    /// writes the "before" pictures for `docs/AGENT_CHAT_UX_PLAN.md`; without it, it only checks that each
    /// layout has a size.
    func testConversationBaseline() async throws {
        workspace.openProjectFolder(base.appendingPathComponent("MyProject"))
        workspace.agent.settings.acceptDisclosure(for: .anthropic)
        let chat = workspace.agent.selected
        chat.modelChoice = IDEAIModelChoice(provider: .anthropic, model: "claude-sonnet-5-5", reasoningEffort: "high")

        let dockWidths: [CGFloat] = [IDEAppearance.Spacing.sidebarMinWidth, 379, 380]
        for checkpoint in IDEAgentChatFixture.Checkpoint.allCases {
            IDEAgentChatFixture.apply(checkpoint, to: chat)
            for dark in [false, true] {
                let scheme = dark ? "dark" : "light"
                try await withScheme(dark: dark) {
                    for width in dockWidths {
                        try await renderDocked("baseline-\(checkpoint.rawValue)-docked-\(Int(width))-\(scheme)", width: width, height: 820)
                    }
                    workspace.mode.showAIMode()
                    workspace.mode.showsAIInspector = false
                    try await render("baseline-\(checkpoint.rawValue)-ai-closed-\(scheme)")
                    workspace.mode.showsAIInspector = true
                    try await render("baseline-\(checkpoint.rawValue)-ai-inspector-\(scheme)")
                    workspace.mode.showsAIInspector = false
                    workspace.mode.current = .editor
                }
            }
        }
    }

    /// Markdown tables as grids: a compact comparison and the fixture's eight-column table, docked at 320 and
    /// 380 and in AI mode, light and dark. Copying a table gives back the Markdown it was written as.
    func testMarkdownTables() async throws {
        workspace.openProjectFolder(base.appendingPathComponent("MyProject"))
        workspace.agent.settings.acceptDisclosure(for: .anthropic)
        let chat = workspace.agent.selected
        chat.modelChoice = IDEAIModelChoice(provider: .anthropic, model: "claude-sonnet-5-5", reasoningEffort: "high")
        let compact = "| Tool | Stars | Speed |\n|---|--:|:-:|\n| Alpha | 1,200 | fast |\n| Beta | 85 | slow |"
        chat.appendEntryForTesting(IDEAgentEntry(kind: .user, text: "Compare the two tools, then the rounding modes."))
        chat.handle(.assistantMessage(
            "Two tools:\n\n\(compact)\n\nAnd the rounding modes:\n\n"
                + "\(IDEAgentChatFixture.wideTable)\n\nThe rest of the answer stays inside the viewport."))

        for block in IDEAgentMarkdown.parse(chat.entries.last?.text ?? "") {
            if case .table(let table) = block {
                XCTAssertTrue([compact, IDEAgentChatFixture.wideTable].contains(table.source), "copying a table reproduces its Markdown")
            }
        }
        for dark in [false, true] {
            let scheme = dark ? "dark" : "light"
            try await withScheme(dark: dark) {
                for width: CGFloat in [320, 380] {
                    try await renderDocked("tables-docked-\(Int(width))-\(scheme)", width: width, height: 820)
                }
                workspace.mode.showAIMode()
                workspace.mode.showsAIInspector = false
                try await render("tables-ai-\(scheme)", width: 1_000)
                workspace.mode.current = .editor
            }
        }
    }

    /// File links in prose: a document icon and a tinted label instead of an underline, for a Markdown destination
    /// and a citation, beside an ordinary web link; and the Files menu under the message.
    func testFileLinksInProse() async throws {
        let project = base.appendingPathComponent("MyProject")
        try FileManager.default.createDirectory(at: project.appendingPathComponent("docs"), withIntermediateDirectories: true)
        try "# Plan\n".write(to: project.appendingPathComponent("docs/PLAN.md"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: project.appendingPathComponent("Sources"), withIntermediateDirectories: true)
        try "struct Foo {}\n".write(to: project.appendingPathComponent("Sources/Foo.swift"), atomically: true, encoding: .utf8)
        workspace.openProjectFolder(project)
        workspace.agent.settings.acceptDisclosure(for: .anthropic)
        let chat = workspace.agent.selected
        chat.modelChoice = IDEAIModelChoice(provider: .anthropic, model: "claude-sonnet-5-5", reasoningEffort: "high")
        chat.appendEntryForTesting(IDEAgentEntry(kind: .user, text: "Where is the plan?"))
        chat.handle(.assistantMessage("""
            See [Plan](docs/PLAN.md#L1) for the details, the type is in Sources/Foo.swift:1, and the \
            [docs](https://example.com/docs) are online. A missing [file](docs/NOPE.md) stays a link.
            """))
        XCTAssertEqual(
            IDEAgentFileLinks.references(in: chat.entries.last?.text ?? "", under: project).map(\.path),
            ["docs/PLAN.md", "Sources/Foo.swift"], "the Files menu lists the project files that exist, once each")
        for dark in [false, true] {
            try await withScheme(dark: dark) {
                try await renderDocked("links-docked-\(dark ? "dark" : "light")", width: 380, height: 320)
            }
        }
    }

    /// The docked panel's message box: empty, then with a long draft that grows it to its cap.
    func testTheDockedComposer() async throws {
        workspace.openProjectFolder(base.appendingPathComponent("MyProject"))
        workspace.agent.settings.acceptDisclosure(for: .anthropic)
        let choice = IDEAIModelChoice(provider: .anthropic, model: "claude-sonnet-5-5", reasoningEffort: "high")
        workspace.agent.selected.modelChoice = choice
        try await renderDocked("docked-composer-empty")
        workspace.agent.draft = (1...30).map { "Line \($0) of a long request that keeps going." }.joined(separator: "\n")
        try await renderDocked("docked-composer-long")

        // Two drafts put aside: the tray button with its count appears beside +.
        workspace.agent.stashDraft()
        workspace.agent.draft = "Then add a test for the price column"
        workspace.agent.stashDraft()
        XCTAssertEqual(workspace.agent.promptStash()?.entries.count, 2)
        try await renderDocked("docked-composer-stash")
    }

    /// The banner lane over the docked composer: an approval whose card has scrolled away, then a retry wait.
    func testTheDockedBanners() async throws {
        workspace.openProjectFolder(base.appendingPathComponent("MyProject"))
        workspace.agent.settings.acceptDisclosure(for: .anthropic)
        let chat = workspace.agent.selected
        chat.modelChoice = IDEAIModelChoice(provider: .anthropic, model: "claude-sonnet-5-5", reasoningEffort: "high")
        chat.handle(.toolCallStarted(id: "a", name: "run_command"))
        chat.handle(.toolCallArguments(id: "a", name: "run_command", arguments: #"{"command":"./gradlew test --tests CalcTest"}"#))
        chat.handle(.approvalRequested(ApprovalRequest(
            title: "Run a command", command: "./gradlew test --tests CalcTest", callID: "a", toolName: "run_command")))
        // Rows below the card push it out of view (notices, since each assistant message replaces the last).
        for _ in 1...40 { chat.handle(.unreadableToolCall(detail: "")) }
        try await renderDocked("docked-banner-approval")

        chat.handle(.toolCallFinished(id: "a", name: "run_command", output: ToolOutput("ok")))
        chat.handle(.rateLimit(RateLimitStatus(limitTokens: 400_000, remainingTokens: 0)))
        chat.handle(.retryScheduled(attempt: 2, delay: 42))
        try await renderDocked("docked-banner-retry")
    }

    /// The docked panel after a run that edited a file: the Changes line under the header, with totals.
    func testTheDockedChangesLine() async throws {
        let project = base.appendingPathComponent("MyProject")
        try "one\ntwo\nthree\n".write(to: project.appendingPathComponent("A.txt"), atomically: true, encoding: .utf8)
        workspace.openProjectFolder(project)
        let settings = workspace.agent.settings
        settings.acceptDisclosure(for: .anthropic)
        settings.saveAPIKey("sk-ant-test", for: .anthropic)
        let client = MockLLMClient(turns: [
            .toolCalls((id: "r", name: "read_file", arguments: #"{"path":"A.txt"}"#)),
            .toolCalls((id: "e", name: "edit_file", arguments: #"{"path":"A.txt","old_string":"two","new_string":"2\n2.5"}"#)),
            .text("Changed the second line."), .text("checked")
        ])
        workspace.agent.choiceClientFactory = { _, _ in client }
        let choice = IDEAIModelChoice(provider: .anthropic, model: "claude-sonnet-5-5", reasoningEffort: "high")
        workspace.agent.newChatChoice = choice
        workspace.agent.selected.modelChoice = choice
        workspace.agent.draft = "Change the second line of A.txt"
        workspace.agent.send()
        for _ in 0..<500 where workspace.agent.isRunning || !workspace.agent.entries.contains(where: { $0.kind == .changes }) {
            try? await Task.sleep(for: .milliseconds(10))
        }
        try await renderDocked("docked-changes-line")
        XCTAssertEqual(workspace.aiMode.changes.totals.added, 2)
        XCTAssertEqual(workspace.aiMode.changes.totals.removed, 1)

        // Reverted, nothing is left to show.
        let cards = workspace.agent.entries.filter { $0.kind == .changes }.map(\.id)
        workspace.agent.selected.revertRuns(entryIDs: cards)
        for _ in 0..<300 where IDEAIChangedFiles.summarize(workspace.agent.entries).contains(where: { !$0.isReverted }) {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(IDEAIChangedFiles.summarize(workspace.agent.entries).allSatisfy(\.isReverted))
    }

    /// ⌘F in the agent's find field stays in the chat; the bar opens over the transcript, with the minimap
    /// rail beside a chat of several messages. In AI mode's Chat, ⌘F is not the agent's.
    func testFindInChatAndTheMinimap() async throws {
        workspace.openProjectFolder(base.appendingPathComponent("MyProject"))
        workspace.agent.settings.acceptDisclosure(for: .anthropic)
        let chat = workspace.agent.selected
        chat.modelChoice = IDEAIModelChoice(provider: .anthropic, model: "claude-sonnet-5-5", reasoningEffort: "high")
        let prompts = ["Read the menu", "Add a price column", "Run the tests", "Fix the failing test", "Summarize"]
        for (index, prompt) in prompts.enumerated() {
            chat.appendEntryForTesting(IDEAgentEntry(kind: .user, text: prompt))
            chat.handle(.toolCallStarted(id: "u\(index)", name: "read_file"))
            chat.handle(.toolCallFinished(id: "u\(index)", name: "read_file", output: ToolOutput("ok")))
            chat.appendEntryForTesting(IDEAgentEntry(
                kind: .assistant, text: "\(prompt): done. " + String(repeating: "More detail about the step. ", count: 8)))
        }

        workspace.agent.isFindFieldFocused = true
        workspace.bufferFind.showFind()
        XCTAssertEqual(workspace.agent.findRequest, 1)
        XCTAssertTrue(workspace.agent.isFindBarOpen)
        try await renderDocked("docked-find-minimap")

        workspace.agent.isFindFieldFocused = false
        workspace.mode.showAIMode(tab: .chat)
        workspace.agent.isFindFieldFocused = true
        workspace.bufferFind.showFind()
        XCTAssertEqual(workspace.agent.findRequest, 1, "AI mode's Chat is not the agent panel")
    }

    /// The commands drawer open over a chat that ran two commands, the newest still streaming.
    func testTheCommandsDrawer() async throws {
        workspace.openProjectFolder(base.appendingPathComponent("MyProject"))
        workspace.agent.settings.acceptDisclosure(for: .anthropic)
        let chat = workspace.agent.selected
        chat.modelChoice = IDEAIModelChoice(provider: .anthropic, model: "claude-sonnet-5-5", reasoningEffort: "high")
        chat.appendEntryForTesting(IDEAgentEntry(kind: .user, text: "Build and test"))
        var build = IDEAgentEntry(kind: .toolCall(name: "gradle"), text: #"{"tasks":["build"]}"#)
        build.output = ToolOutput("BUILD SUCCESSFUL in 4s")
        chat.appendEntryForTesting(build)
        var tests = IDEAgentEntry(kind: .toolCall(name: "run_command"), text: #"{"command":"swift test --filter CalcTests"}"#)
        tests.liveOutput = (1...30).map { "Test Case CalcTests.test\($0) passed (0.001 seconds)" }.joined(separator: "\n")
        chat.appendEntryForTesting(tests)
        workspace.agent.isCommandsDrawerOpen = true
        try await renderDocked("docked-commands-drawer")

        // A command that is still going, with no card of its own, and then stopped.
        let jobs = chat.jobs
        let server = IDEAgentJob(origin: .terminal, command: "npm run dev -- --port 3000", directory: base.path)
        let run = Task {
            try await jobs.run(AgentCommandSpec(
                command: "echo 'ready on http://localhost:3000'; sleep 30", workingDirectory: base,
                environment: ["PATH": "/usr/bin:/bin"], timeout: 30), as: server)
        }
        while jobs[server.id]?.output.text.isEmpty != false { try await Task.sleep(for: .milliseconds(10)) }
        try await renderDocked("docked-commands-job")
        jobs.stop(server.id)
        _ = try await run.value
        try await renderDocked("docked-commands-job-stopped")
    }

    private func renderDocked(_ name: String, width: CGFloat = 420, height: CGFloat = 820) async throws {
        let view = IDEAgentPanel(agent: workspace.agent)
            .environment(workspace)
            .frame(width: width, height: height)
            .background(IDEAppearance.ColorToken.panel)
            .preferredColorScheme(IDEAppearance.preferredColorScheme)
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: width, height: height)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try? await Task.sleep(for: .milliseconds(400))
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.fittingSize.width, 0)
        guard let directory = ProcessInfo.processInfo.environment["AI_MODE_PNG_DIR"],
              let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
            return
        }
        host.cacheDisplay(in: host.bounds, to: rep)
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: directory).appendingPathComponent("\(name).png"))
    }

    /// The strip above the message box in the states the plan names: a failed run with its Retry, a request waiting
    /// to be retried with two messages queued (one collapsed line), and an approval on screen (the card, no bar).
    func testRunLanes() async throws {
        workspace.openProjectFolder(base.appendingPathComponent("MyProject"))
        workspace.agent.settings.acceptDisclosure(for: .anthropic)
        let chat = workspace.agent.selected
        chat.modelChoice = IDEAIModelChoice(provider: .anthropic, model: "claude-sonnet-5-5", reasoningEffort: "high")
        chat.appendEntryForTesting(IDEAgentEntry(kind: .user, text: "Run the invoice tests and fix what fails."))
        var failure = IDEAgentEntry(kind: .error, text: "The provider could not be reached: the network connection was lost.")
        failure.canRetry = true
        chat.appendEntryForTesting(failure)
        try await renderDocked("lane-failed-380", width: 380, height: 420)

        chat.setRunningForTesting(true)
        chat.handle(.retryScheduled(attempt: 2, delay: 30))
        chat.enqueue("Also check the rounding in Line.java")
        chat.enqueue("And update the changelog")
        try await renderDocked("lane-retry-queue-380", width: 380, height: 420)
    }

    /// The message box when there is little room: the narrowest dock, a long model name, an attachment and a
    /// several-line draft. The permission chip and Send stay inside the card at every width.
    func testComposerInANarrowDock() async throws {
        workspace.openProjectFolder(base.appendingPathComponent("MyProject"))
        workspace.agent.settings.acceptDisclosure(for: .anthropic)
        let chat = workspace.agent.selected
        chat.modelChoice = IDEAIModelChoice(provider: .anthropic, model: "claude-sonnet-5-5", reasoningEffort: "high")
        workspace.agent.settings.model = "claude-sonnet-5-5-extended-thinking-preview"
        IDEAgentChatFixture.apply(.streaming, to: chat)
        let png = NSImage(size: NSSize(width: 8, height: 8), flipped: false) { rect in
            NSColor.systemTeal.setFill()
            rect.fill()
            return true
        }
        if let data = png.tiffRepresentation.flatMap({ NSBitmapImageRep(data: $0) })?.representation(using: .png, properties: [:]) {
            chat.attachImages([IDEAttachedImage(mediaType: "image/png", data: data, pixelSize: CGSize(width: 8, height: 8))])
        }
        workspace.agent.draft = "Explain why the second test fails\nand what changed in the parser\nsince the last release."
        for width in [IDEAgentLayoutMetrics.dockMinWidth, 340, 420] {
            try await renderDocked("composer-narrow-\(Int(width))", width: CGFloat(width), height: 640)
        }
    }

    /// Helper agents in the docked chat (a card waiting on a nested one), one helper's own page in the
    /// panel and in AI mode, and the Activity list.
    func testExternalSubagents() async throws {
        workspace.openProjectFolder(base.appendingPathComponent("MyProject"))
        workspace.agent.settings.acceptDisclosure(for: .anthropic)
        let chat = workspace.agent.selected
        func status(_ id: String, parent: String = "root", title: String, task: String? = nil,
                    activity: SubagentSessionStatus.Activity, cancel: Bool = false) {
            chat.handle(.subagentSession(SubagentSessionStatus(
                id: id, parentID: parent, title: title, description: task, activity: activity, canCancel: cancel,
                changedFiles: id == "A" ? [base.appendingPathComponent("MyProject/Sources/Parser.swift").path] : [],
                isLive: true)))
        }
        status("A", title: "Explore the parser", task: "Find where numbers are parsed and why 1e9 fails.",
               activity: .running, cancel: true)
        chat.handle(.subagent(id: "A", event: .assistantMessage("The lexer splits the exponent off.")))
        chat.handle(.subagent(id: "A", event: .toolCallStarted(id: "t1", name: "run_command")))
        chat.handle(.subagent(id: "A", event: .toolCallArguments(
            id: "t1", name: "run_command", arguments: #"{"command":"swift test --filter Lexer"}"#)))
        chat.handle(.subagent(id: "A", event: .toolCallFinished(id: "t1", name: "run_command", output: ToolOutput("2 tests failed", isError: true))))
        status("B", parent: "A", title: "Check the lexer", activity: .running)
        chat.handle(.subagent(id: "B", event: .approvalRequested(ApprovalRequest(
            title: "Run command", command: "git log -3 -- Lexer.swift", callID: "p1", toolName: "run_command"))))
        status("C", title: "Summarize the docs", activity: .idle(stopReason: "end_turn", error: nil))

        try await renderDocked("docked-subagents")
        chat.openSubagentID = "A"
        try await renderDocked("docked-subagent-page")
        chat.openSubagentID = "B"
        try await renderDocked("docked-subagent-nested")
        workspace.mode.showAIMode(tab: .code)
        try await render("ai-subagent-page")
        chat.openSubagentID = nil
        try await render("ai-subagents")

        let activity = IDEAgentActivityView(agent: workspace.agent, open: { _, _ in }, openScheduled: { _ in }, openChanges: { _ in })
            .environment(workspace)
            .frame(width: 440, height: 360)
            .background(IDEAppearance.ColorToken.window)
            .preferredColorScheme(IDEAppearance.preferredColorScheme)
        let host = NSHostingView(rootView: activity)
        host.frame = NSRect(x: 0, y: 0, width: 440, height: 360)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try? await Task.sleep(for: .milliseconds(400))
        XCTAssertGreaterThan(host.fittingSize.width, 0)
        guard let directory = ProcessInfo.processInfo.environment["AI_MODE_PNG_DIR"],
              let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        try rep.representation(using: .png, properties: [:])?
            .write(to: URL(fileURLWithPath: directory).appendingPathComponent("activity-subagents.png"))
    }

    func testChatEmptyAndWithAConversation() async throws {
        workspace.mode.showAIMode(tab: .chat)
        try await render("chat-empty")

        let settings = workspace.agent.settings
        settings.acceptDisclosure(for: .anthropic)
        let client = MockLLMClient(turns: [.text(
            "Sure. Here is a **short** answer:\n\n```swift\nlet x: Int? = 1\n```\n\n"
                + "- an optional holds a value or nothing\n- unwrap it with `if let`")])
        workspace.aiChat = IDEAIChatController(
            settings: settings, aiSettings: IDEAISettings(defaults: UserDefaults(suiteName: "snap.\(UUID())")!),
            store: nil) { _, _ in client }
        workspace.aiChat.choose(IDEAIModelChoice(provider: .anthropic, model: "claude-opus-5-5", reasoningEffort: "medium"))
        workspace.aiChat.selected.draft = "Explain optionals in Swift"
        workspace.aiChat.selected.send()
        for _ in 0..<300 where workspace.aiChat.selected.isRunning { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(workspace.aiChat.selected.entries.count, 2)
        try await render("chat-conversation")
    }

    func testBackgroundProjectThread() async throws {
        workspace.openProjectFolder(base.appendingPathComponent("MyProject"))
        workspace.mode.showAIMode(tab: .code)
        workspace.mode.showsAIInspector = true
        let registry = IDEAIProjectThreads.shared
        let folder = base.appendingPathComponent("Compiler", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        registry.open(folder, from: workspace)
        let context = try XCTUnwrap(registry.backgroundProject(at: folder))
        defer { registry.closeBackground(context) }
        context.agent.selected.customTitle = "Review compiler changes"
        context.agent.selected.appendNotice("Checking parser tests.")
        try await render("background-project-thread")
        XCTAssertNil(context.bridge.workspace)
        XCTAssertEqual(workspace.projectRootURL?.lastPathComponent, "MyProject")
        XCTAssertTrue(context.agent.host === context.bridge)
    }

    func testViewingAnotherProjectsThread() async throws {
        let owner = IDEWorkspace()
        let root = base.appendingPathComponent("Compiler", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        owner.project.setRoot(root)
        IDEAIProjectThreads.shared.register(owner)
        defer { owner.teardown() }
        workspace.openProjectFolder(base.appendingPathComponent("MyProject"))
        workspace.mode.showAIMode(tab: .code)
        workspace.mode.showsAIInspector = true
        workspace.mode.aiInspectorTab = .changes
        let chat = owner.agent.selected
        chat.customTitle = "Add parser tests"
        chat.appendNotice("Reviewing changes in the compiler.")
        let address = try XCTUnwrap(IDEAIProjectThreads.shared.address(
            root: root.path, session: chat.conversationID, excluding: workspace.agent))
        IDEAIProjectThreads.shared.present(address, in: workspace)
        try await render("remote-project-thread")
        XCTAssertEqual(workspace.aiMode.presentedThread, address)
        XCTAssertEqual(workspace.projectRootURL?.lastPathComponent, "MyProject")
    }

    func testParallelCodeThreads() async throws {
        workspace.openProjectFolder(base.appendingPathComponent("MyProject"))
        let agent = workspace.agent
        let background = agent.selected
        background.customTitle = "Review parser changes"
        background.modelChoice = IDEAIModelChoice(provider: .anthropic, model: "claude-sonnet-5-5")
        background.setRunningForTesting(true)
        defer { background.setRunningForTesting(false) }
        let foreground = agent.addConversation()
        foreground.rootOverride = base.appendingPathComponent("parser-tests")
        foreground.customTitle = "Add parser tests"
        foreground.appendNotice("Working in a separate checkout.")
        workspace.mode.showAIMode(tab: .code)
        try await render("parallel-code-threads")
        XCTAssertEqual(agent.selectedID, foreground.id)
        XCTAssertTrue(background.isRunning)
    }

    func testCodeWithASessionAndTheModelsSheet() async throws {
        workspace.openProjectFolder(base.appendingPathComponent("MyProject"))
        let settings = workspace.agent.settings
        settings.acceptDisclosure(for: .anthropic)
        settings.saveAPIKey("sk-ant-test", for: .anthropic)
        let client = MockLLMClient(turns: [.text("I read the project. It has no source files yet, so there is nothing to change.")])
        workspace.agent.choiceClientFactory = { _, _ in client }
        let choice = IDEAIModelChoice(provider: .anthropic, model: "claude-sonnet-5-5", reasoningEffort: "high")
        workspace.agent.newChatChoice = choice
        workspace.agent.selected.modelChoice = choice
        workspace.mode.showAIMode(tab: .code)
        workspace.agent.draft = "What is in this project?"
        workspace.agent.send()
        for _ in 0..<300 where workspace.agent.isRunning { try? await Task.sleep(for: .milliseconds(10)) }
        try await render("code-conversation")
    }

    func testCodeWithNoProjectAndWithAProject() async throws {
        workspace.mode.showAIMode(tab: .code)
        try await render("code-no-project")

        workspace.openProjectFolder(base.appendingPathComponent("MyProject"))
        try await render("code-project-empty")
    }

    func testAgentDiffOpensTheSelectedChatsWorktree() throws {
        let project = base.appendingPathComponent("MyProject")
        let checkout = base.appendingPathComponent("Worktree")
        try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: true)
        let worktreeFile = checkout.appendingPathComponent("A.txt")
        try "main\n".write(to: project.appendingPathComponent("A.txt"), atomically: true, encoding: .utf8)
        try "worktree\n".write(to: worktreeFile, atomically: true, encoding: .utf8)
        workspace.openProjectFolder(project)
        workspace.agent.selected.rootOverride = checkout
        workspace.agent.selected.showDiff(for: IDEAgentFileChange(path: "A.txt", original: "before\n"))

        let document = try XCTUnwrap(workspace.workbench.activePane.selectedDocument)
        let diff = try XCTUnwrap(workspace.diffs.sessions.session(for: document.id))
        XCTAssertEqual(diff.request.workingTreePath, worktreeFile.path)
    }

    /// Review changes from a "files changed" card goes to that chat's changes in the placement the window is in:
    /// the inspector's Changes tab in AI mode, the panel's Changes popover when docked. Either way the chat is
    /// selected first, so a file's diff comes from its own worktree.
    func testReviewChangesGoesToThatChatsChangesWhereverTheWindowIs() throws {
        let project = base.appendingPathComponent("MyProject")
        let checkout = base.appendingPathComponent("Worktree2")
        try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: true)
        try "main\n".write(to: project.appendingPathComponent("A.txt"), atomically: true, encoding: .utf8)
        try "worktree\n".write(to: checkout.appendingPathComponent("A.txt"), atomically: true, encoding: .utf8)
        workspace.openProjectFolder(project)
        let first = workspace.agent.selected
        first.rootOverride = checkout
        first.appendEntryForTesting(IDEAgentEntry(kind: .user, text: "Edit A"))
        workspace.agent.newConversation()
        let second = workspace.agent.selected
        XCTAssertNotEqual(first.id, second.id)

        // Docked: the chat is selected, the panel is shown and the popover is asked for.
        let before = workspace.agent.changesRequest
        workspace.agentEntry.reviewChanges(conversationID: first.id)
        XCTAssertEqual(workspace.agent.selected.id, first.id)
        XCTAssertTrue(workspace.agent.isPanelVisible)
        XCTAssertEqual(workspace.agent.changesRequest, before + 1)

        // AI mode: the inspector's Changes tab.
        workspace.agent.select(second.id)
        workspace.mode.showAIMode(tab: .code)
        workspace.mode.showsAIInspector = false
        workspace.mode.aiInspectorTab = .plan
        workspace.agentEntry.reviewChanges(conversationID: first.id)
        XCTAssertEqual(workspace.agent.selected.id, first.id)
        XCTAssertTrue(workspace.mode.showsAIInspector)
        XCTAssertEqual(workspace.mode.aiInspectorTab, .changes)
        XCTAssertEqual(workspace.agent.changesRequest, before + 1, "the popover belongs to the docked panel")

        // The file opens beside the chat, from the selected chat's worktree.
        first.showDiff(for: IDEAgentFileChange(path: "A.txt", original: "before\n"))
        XCTAssertTrue(workspace.mode.showsChatEditor)
        let document = try XCTUnwrap(workspace.workbench.activePane.selectedDocument)
        let diff = try XCTUnwrap(workspace.diffs.sessions.session(for: document.id))
        XCTAssertEqual(diff.request.workingTreePath, checkout.appendingPathComponent("A.txt").path)
    }

    /// The summary on a finished run's card: what changed, whether it was checked, Review first and Revert last.
    func testTheFinishedRunSummary() async throws {
        workspace.openProjectFolder(base.appendingPathComponent("MyProject"))
        workspace.agent.settings.acceptDisclosure(for: .anthropic)
        let chat = workspace.agent.selected
        chat.modelChoice = IDEAIModelChoice(provider: .anthropic, model: "claude-sonnet-5-5", reasoningEffort: "high")
        chat.appendEntryForTesting(IDEAgentEntry(kind: .user, text: "Fix the rounding in InvoiceTotals and run its tests."))
        chat.handle(.toolCallStarted(id: "t", name: "run_tests"))
        chat.handle(.toolCallArguments(id: "t", name: "run_tests", arguments: #"{"tests":["InvoiceTotalsTest"]}"#))
        chat.handle(.toolCallFinished(
            id: "t", name: "run_tests",
            output: ToolOutput.error("`gradle test --tests InvoiceTotalsTest` failed (exit code 1) in 3.0 s.\nTests: 9 run, 1 failed, 0 skipped.")))
        chat.handle(.assistantMessage("One test still fails: `mixedCurrencies` expects 10.01."))
        var card = IDEAgentEntry(kind: .changes, text: "")
        card.run = UUID()
        card.fileChanges = [
            IDEAgentFileChange(path: "src/main/java/InvoiceTotals.java", original: "a\n"),
            IDEAgentFileChange(path: "src/test/java/InvoiceTotalsTest.java", original: "b\n"),
            IDEAgentFileChange(path: "src/main/java/Line.java", original: "c\n")
        ]
        chat.appendEntryForTesting(card)
        try await renderDocked("finished-summary-380", width: 380, height: 420)
        let verification = chat.verification(forChangesCard: card.id)
        XCTAssertTrue(verification.isFailure)
        XCTAssertEqual(verification.detail, "Tests: 9 run, 1 failed, 0 skipped.")
    }

    /// Code with its Changes, Plan and Browser panel open, after a run that edited a file and kept a checklist.
    func testTheChangesPlanAndBrowserPanel() async throws {
        let project = base.appendingPathComponent("MyProject")
        try "one\ntwo\nthree\n".write(to: project.appendingPathComponent("A.txt"), atomically: true, encoding: .utf8)
        workspace.openProjectFolder(project)
        let settings = workspace.agent.settings
        settings.acceptDisclosure(for: .anthropic)
        settings.saveAPIKey("sk-ant-test", for: .anthropic)
        let client = MockLLMClient(turns: [
            .toolCalls((id: "t", name: "todo", arguments: #"{"items":["[x] Read A.txt","[~] Change the second line","[ ] Run the tests"]}"#)),
            .toolCalls((id: "r", name: "read_file", arguments: #"{"path":"A.txt"}"#)),
            .toolCalls((id: "e", name: "edit_file", arguments: #"{"path":"A.txt","old_string":"two","new_string":"2"}"#)),
            .text("Changed the second line."), .text("checked")
        ])
        workspace.agent.choiceClientFactory = { _, _ in client }
        let choice = IDEAIModelChoice(provider: .anthropic, model: "claude-sonnet-5-5", reasoningEffort: "high")
        workspace.agent.newChatChoice = choice
        workspace.agent.selected.modelChoice = choice
        workspace.mode.showAIMode(tab: .code)
        workspace.agent.draft = "Change the second line of A.txt"
        workspace.agent.send()
        for _ in 0..<500 where workspace.agent.isRunning || !workspace.agent.entries.contains(where: { $0.kind == .changes }) {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(IDEAIChangedFiles.summarize(workspace.agent.entries).map(\.path), ["A.txt"])

        workspace.mode.showsAIInspector = true
        for tab in IDEAIInspectorTab.allCases {
            workspace.mode.aiInspectorTab = tab
            try await render("inspector-\(tab.rawValue)")
            if tab == .changes {
                // The tab works the diff out itself once it shows (render waits for it).
                XCTAssertEqual(workspace.aiMode.changes.results["A.txt"]?.diff?.added, 1)
                XCTAssertEqual(workspace.aiMode.changes.results["A.txt"]?.diff?.removed, 1)
            }
        }
        XCTAssertNotNil(workspace.aiMode.browser, "showing the Browser tab made its page")
        XCTAssertEqual(workspace.aiMode.browser?.hasStarted, false, "and nothing was loaded")
    }

    /// The Browser tab with notes on the page and select mode on.
    func testTheBrowserTabWithNotes() async throws {
        workspace.mode.showAIMode(tab: .code)
        workspace.mode.showsAIInspector = true
        workspace.mode.aiInspectorTab = .browser
        let model = try XCTUnwrap(workspace.aiMode.ensureBrowser())
        await model.load(
            html: "<!doctype html><title>Dashboard</title><body style='font:14px sans-serif'>"
                + "<h1>Dashboard</h1><button id='save'>Save</button></body>",
            baseURL: URL(string: "http://localhost:3000/dashboard")!)
        func element(_ selector: String, _ text: String) -> IDEAIElementInfo {
            IDEAIElementInfo(
                selector: selector, tag: "button", id: nil, classes: ["btn", "primary"], role: "button", label: text, text: text,
                html: "<button>", rect: .init(x: 0, y: 0, w: 10, h: 10), styles: [:], ancestors: [], redactions: 0, component: nil)
        }
        let url = try XCTUnwrap(model.page.url)
        model.annotations.add(
            note: "Make this the primary action and right-align it", pageURL: url,
            pageTitle: "Dashboard", element: element("#save", "Save"))
        let second = model.annotations.add(
            note: "Too close to the heading", pageURL: url, pageTitle: "Dashboard",
            element: element("h1", "Dashboard"))
        model.annotations.add(note: "", pageURL: url, pageTitle: "Dashboard", element: element("#gone", "Delete account"))
        model.annotations.markSent([try XCTUnwrap(second?.id)])
        model.isPicking = true
        try await render("inspector-browser-notes")
        model.isPicking = false
        model.teardown()
    }

    /// The Browser tab while the agent drives it, and the composer chip for the notes that go with the next message.
    func testTheBrowserTabWhileTheAgentActsAndTheNotesChip() async throws {
        let project = base.appendingPathComponent("MyProject")
        workspace.openProjectFolder(project)
        workspace.agent.settings.acceptDisclosure(for: .anthropic)
        let choice = IDEAIModelChoice(provider: .anthropic, model: "claude-sonnet-5-5", reasoningEffort: "high")
        workspace.agent.newChatChoice = choice
        workspace.agent.selected.modelChoice = choice
        workspace.mode.showAIMode(tab: .code)
        workspace.mode.showsAIInspector = true
        workspace.mode.aiInspectorTab = .browser
        let model = try XCTUnwrap(workspace.aiMode.ensureBrowser())
        await model.load(
            html: "<!doctype html><title>Form</title><body style='font:14px sans-serif'><h1>Settings</h1><button>Save</button></body>",
            baseURL: URL(string: "http://localhost:3000/settings")!)
        let element = IDEAIElementInfo(
            selector: "button", tag: "button", id: nil, classes: ["btn"], role: "button", label: "Save", text: "Save",
            html: "<button>", rect: .init(x: 0, y: 0, w: 10, h: 10), styles: [:], ancestors: [], redactions: 0, component: nil)
        let url = try XCTUnwrap(model.page.url)
        model.annotations.add(note: "Make Save the primary action", pageURL: url, pageTitle: "Form", element: element)
        model.annotations.add(note: "Heading is too small", pageURL: url, pageTitle: "Form", element: element)
        model.agentActivity = "Clicking"
        try await render("inspector-browser-agent-acting")
        model.agentActivity = nil
        model.teardown()
    }

    func testWorkerSheet() async throws {
        workspace.openProjectFolder(base.appendingPathComponent("MyProject"))
        let view = IDEAgentWorkerSheet(agent: workspace.agent) {}
            .background(IDEAppearance.ColorToken.window)
            .preferredColorScheme(IDEAppearance.preferredColorScheme)
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: 560, height: 460)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try? await Task.sleep(for: .milliseconds(300))
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.fittingSize.width, 0)
        guard let directory = ProcessInfo.processInfo.environment["AI_MODE_PNG_DIR"],
              let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
            return
        }
        host.cacheDisplay(in: host.bounds, to: rep)
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: directory).appendingPathComponent("worker-sheet.png"))
    }

    func testTheSetupSheetPutsCodingAgentsFirst() async throws {
        let settings = workspace.agent.settings
        let savedPath = settings.acpPathValue
        defer { settings.acpPathValue = savedPath }
        let view = IDEAIModelSetupSheet(agent: workspace.agent, mode: .code) { _ in }
            .environment(workspace)
            .preferredColorScheme(IDEAppearance.preferredColorScheme)
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: 560, height: 560)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try? await Task.sleep(for: .seconds(2))
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.fittingSize.width, 0)
        guard let directory = ProcessInfo.processInfo.environment["AI_MODE_PNG_DIR"],
              let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
            return
        }
        host.cacheDisplay(in: host.bounds, to: rep)
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try rep.representation(using: .png, properties: [:])?
            .write(to: URL(fileURLWithPath: directory).appendingPathComponent("setup-sheet-code.png"))
    }

    func testTheModelsSheet() async throws {
        let settings = IDEAgentSettings(
            defaults: UserDefaults(suiteName: "snap.sheet.\(UUID())")!, keyStore: IDEAgentMemoryKeyStore(), transport: SheetTransport())
        settings.saveAPIKey("sk-ant-test", for: .anthropic)
        let view = IDEAIModelsSheet(settings: settings)
            .environment(workspace)
            .preferredColorScheme(IDEAppearance.preferredColorScheme)
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: 560, height: 560)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        for _ in 0..<50 where settings.ollamaModels.isEmpty { try? await Task.sleep(for: .milliseconds(20)) }
        try? await Task.sleep(for: .milliseconds(300))
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(settings.ollamaModels.map(\.name), ["llama3.2:1b", "qwen3:8b"])
        guard let directory = ProcessInfo.processInfo.environment["AI_MODE_PNG_DIR"],
              let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
            return
        }
        host.cacheDisplay(in: host.bounds, to: rep)
        try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: directory).appendingPathComponent("models-sheet.png"))
    }
}
