import AgentKit
import AppKit
import Foundation
import Penumbra
import UniformTypeIdentifiers

extension IDEAgentController {
    /// What `/init` asks for.
    static let initPrompt = """
    Look at this project and write an AGENTS.md at its root for a coding agent that will work here: how to build \
    and run it, how to run the tests, how the code is laid out, and the conventions to follow. Be specific to \
    this project, not generic, and keep it under 80 lines. If there is already an AGENTS.md or CLAUDE.md, improve \
    it instead of replacing it. Read before you write.
    """

    // MARK: - Sending

    /// What Return does in the message field: run a command if the message is one, else send it.
    func submit(in pinned: IDEAgentConversation? = nil) {
        let chat = shown(pinned)
        let text = chat.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            return
        }
        commandCatalog.invalidate()
        if submitShellCommand(text, in: chat) {
            return
        }
        if let invocation = IDEAgentSlashInvocation.parse(text), let descriptor = commandCatalog.descriptor(named: invocation.name) {
            promptHistory()?.add(text)
            chat.promptRecall.reset()
            run(descriptor, arguments: invocation.arguments, in: pinned)
            return
        }
        // An MCP server's prompt. Looked up after the commands, which keep their names.
        if let invocation = IDEAgentSlashInvocation.parse(text), invocation.name.lowercased().hasPrefix("mcp__"), offersMCP(for: chat) {
            guard chat.canRunCommands else {
                return
            }
            promptHistory()?.add(text)
            chat.promptRecall.reset()
            chat.runMCPPrompt(name: invocation.name, arguments: invocation.arguments, typed: text)
            return
        }
        // A lone `/word` that is no command or skill is still sent, but it is probably a mistyped
        // command (or one from another tool), so the transcript says it went to the model as text.
        let unknownCommand = IDEAgentSlashInvocation.parse(text).flatMap { $0.arguments.isEmpty ? $0.name : nil }
        deliver(text, unknownCommand: unknownCommand, in: chat)
    }

    /// `!command` runs in the terminal. True when the message was one, including when a run is already going.
    private func submitShellCommand(_ text: String, in chat: IDEAgentConversation) -> Bool {
        // A command of your own, as a terminal would run it. Not during a run: the agent may be using the same files.
        guard text.hasPrefix("!"), text.dropFirst().contains(where: { !$0.isWhitespace }) else {
            return false
        }
        guard !chat.isRunning else {
            return true
        }
        promptHistory()?.add(text)
        // Left running: show where it went.
        if chat.runShell(String(text.dropFirst())) { isCommandsDrawerOpen = true }
        return true
    }

    /// Written during a run, it joins the conversation at the model's next turn.
    private func deliver(_ text: String, unknownCommand: String?, in chat: IDEAgentConversation) {
        guard chat.isRunning || chat.canSend else {
            return
        }
        promptHistory()?.add(text)
        if let unknownCommand { chat.appendNotice(Self.unknownCommandNotice(unknownCommand)) }
        if chat.isRunning {
            chat.enqueue(text)
        } else {
            chat.send()
        }
    }

    /// External agents run their own servers, and a delegated worker has none.
    private func offersMCP(for chat: IDEAgentConversation) -> Bool {
        chat.repositoryScope == nil && !chat.isACPConversation && chat.delegation == nil
    }

    static func unknownCommandNotice(_ name: String) -> String {
        "There is no command or skill named /\(name) here, so it was sent to the agent as a message. /help lists the commands."
    }

    // MARK: - Suggestions

    /// The rows above the message field for `/` and `@`.
    func suggestions(for trigger: IDEAgentComposerTrigger, in pinned: IDEAgentConversation? = nil) -> [IDEAgentSuggestion] {
        let chat = shown(pinned)
        return switch trigger {
        case .slash(let query, _):
            commandSuggestions(matching: query, for: chat)
        case let .slashArgument(command, query, _):
            argumentSuggestions(for: command, matching: query, chat: chat)
        case .mention(let query, _):
            mentionSuggestions(matching: query, for: chat)
        case .history(let query, _):
            historySuggestions(matching: query)
        case .none:
            []
        }
    }

    // MARK: - Earlier prompts

    private func historySuggestions(matching query: String) -> [IDEAgentSuggestion] {
        let prompts = promptHistory()?.prompts ?? []
        let found = IDEAgentPromptRecall.search(query, in: prompts) { FuzzyMatcher.match(query: $0, in: $1)?.score }
        return found.map { prompt in
            let firstLine = prompt.split(whereSeparator: \.isNewline).first.map(String.init) ?? prompt
            let multiline = prompt.contains("\n")
            return IDEAgentSuggestion(
                id: "prompt:" + prompt, icon: "clock.arrow.circlepath", title: firstLine + (multiline ? " …" : ""), detail: nil, insertion: prompt)
        }
    }

    // MARK: - Mentions

    private func resourceSuggestions(matching query: String) -> [IDEAgentSuggestion] {
        let matching = mcp.resources.filter { entry in
            query == "mcp:" || FuzzyMatcher.match(query: query, in: "mcp:\(entry.server):\(entry.resource.uri) \(entry.resource.name)") != nil
        }
        return matching.prefix(30).map { entry in
            IDEAgentSuggestion(
                id: "resource:\(entry.server):\(entry.resource.uri)", icon: "doc.text", title: entry.resource.name,
                detail: "\(entry.serverName)  ·  \(entry.resource.uri)",
                insertion: IDEAgentMentionToken.format(server: entry.server, uri: entry.resource.uri) + " ")
        }
    }

    private func mentionSuggestions(matching query: String, for chat: IDEAgentConversation) -> [IDEAgentSuggestion] {
        if query.hasPrefix("mcp:"), offersMCP(for: chat) {
            return resourceSuggestions(matching: query)
        }
        var rows: [IDEAgentSuggestion] = []
        func special(_ name: String, _ icon: String, _ detail: String) {
            guard query.isEmpty || FuzzyMatcher.match(query: query, in: name) != nil else {
                return
            }
            rows.append(IDEAgentSuggestion(id: "mention:" + name, icon: icon, title: "@" + name, detail: detail, insertion: "@" + name + " "))
        }
        if host?.agentSelection() != nil { special("selection", "text.cursor", "The selected code, with its file and lines") }
        if host?.agentProblems().isEmpty == false { special("problems", "exclamationmark.triangle", "The errors and warnings in the Problems panel") }
        special("changes", "plusminus", "What changed in Git")
        if host?.agentOpenFilePaths().isEmpty == false { special("open", "doc.on.doc", "The names of the open files") }
        special("terminal", "terminal", "The last lines of the terminal")
        if host?.agentBrowserTab?.browserNotes().isEmpty == false {
            special("notes", "pin", "Your notes on the Browser tab's page, with the elements they name")
            special("element", "cursorarrow.rays", "The element you picked last in the Browser tab")
        }
        if offersMCP(for: chat), !mcp.resources.isEmpty, query.isEmpty || FuzzyMatcher.match(query: query, in: "mcp:") != nil {
            // No space after it: the list goes on to the resources.
            rows.append(IDEAgentSuggestion(
                id: "mention:mcp", icon: "server.rack", title: "@mcp:", detail: "A resource of an MCP server", insertion: "@mcp:"))
        }
        for skill in commandCatalog.skillCatalog.skills where skill.userInvocable {
            let name = "skill:" + skill.name
            guard query.isEmpty || FuzzyMatcher.match(query: query, in: name) != nil else { continue }
            rows.append(IDEAgentSuggestion(
                id: "mention:" + name, icon: "sparkles", title: "@" + name,
                detail: skill.description, insertion: "@" + name + " "))
        }
        // The specials stay short, so files still fit in the list.
        let specials = Array(rows.prefix(8))
        let files = (host?.agentFileSuggestions(query: query, limit: 30) ?? []).map { path -> IDEAgentSuggestion in
            let name = (path as NSString).lastPathComponent
            let folder = (path as NSString).deletingLastPathComponent
            return IDEAgentSuggestion(
                id: "file:" + path, icon: "doc", title: name, detail: folder.isEmpty ? nil : folder,
                insertion: IDEAgentMentionToken.format(path: path) + " ")
        }
        return specials + files
    }

    private func commandSuggestions(matching query: String, for chat: IDEAgentConversation) -> [IDEAgentSuggestion] {
        var candidates: [(name: String, row: IDEAgentSuggestion)] = commandCatalog.descriptors.map { descriptor in
            var detail = descriptor.summary
            if let hint = descriptor.argumentHint { detail = hint + (detail.isEmpty ? "" : "  ·  " + detail) }
            if let source = descriptor.source { detail += "  ·  " + source }
            return (descriptor.name, IDEAgentSuggestion(
                id: "command:" + descriptor.name, icon: descriptor.symbol, title: "/" + descriptor.name, detail: detail,
                insertion: "/" + descriptor.name + " ", payload: descriptor.takesNoArguments ? .run(descriptor.name) : nil))
        }
        if offersMCP(for: chat) {
            var taken = Set(candidates.map { $0.name.lowercased() })
            for entry in mcp.prompts where taken.insert(entry.commandName.lowercased()).inserted {
                let name = entry.commandName
                let parts = [IDEAgentMCPPrompts.hint(entry.prompt), entry.prompt.description, entry.serverName]
                candidates.append((name, IDEAgentSuggestion(
                    id: "command:" + name, icon: "server.rack", title: "/" + name,
                    detail: parts.filter { !$0.isEmpty }.joined(separator: "  ·  "),
                    insertion: "/" + name + " ", payload: entry.prompt.arguments.isEmpty ? .run(name) : nil)))
            }
        }
        let ranked: [(row: IDEAgentSuggestion, score: Int)] = candidates.compactMap { candidate in
            if query.isEmpty {
                return (candidate.row, 0)
            }
            return FuzzyMatcher.match(query: query, in: candidate.name).map { (candidate.row, $0.score) }
        }
        let ordered = ranked.enumerated().sorted { ($0.element.score, -$0.offset) > ($1.element.score, -$1.offset) }.map(\.element)
        return ordered.prefix(40).map(\.row)
    }

    private func argumentSuggestions(for command: String, matching query: String, chat: IDEAgentConversation) -> [IDEAgentSuggestion] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        switch command.lowercased() {
        case "resume":
            let open = Set(conversations.map(\.conversationID))
            return IDEAgentHistorySearch.rank(history, query: trimmed).prefix(30).map { summary in
                IDEAgentSuggestion(
                    id: "resume:" + summary.id.uuidString, icon: "bubble.left", title: summary.title,
                    detail: summary.updatedAt.formatted(.relative(presentation: .named)) + (open.contains(summary.id) ? "  ·  open" : ""),
                    insertion: summary.title, payload: .resume(summary.id))
            }
        case "mode":
            return PermissionMode.allCases.compactMap { mode in
                guard trimmed.isEmpty || FuzzyMatcher.match(query: trimmed, in: mode.title) != nil else {
                    return nil
                }
                return IDEAgentSuggestion(
                    id: "mode:" + mode.rawValue, icon: mode.symbol, title: mode.title, detail: mode.detail,
                    insertion: mode.rawValue, payload: .mode(mode))
            }
        default:
            return []
        }
    }

    /// Carries out what an accepted row stands for.
    func perform(_ payload: IDEAgentSuggestionPayload, in pinned: IDEAgentConversation? = nil) {
        let chat = shown(pinned)
        switch payload {
        case .resume(let id):
            guard !refusesNavigation("resume", pinned: pinned, chat: chat) else { return }
            resume(id)
        case .mode(let mode):
            changeMode(to: mode, in: chat)
        case .run(let name):
            commandCatalog.invalidate()
            if let descriptor = commandCatalog.descriptor(named: name) {
                run(descriptor, arguments: "", in: pinned)
            } else if offersMCP(for: chat), mcp.prompt(commandName: name) != nil {
                chat.runMCPPrompt(name: name, arguments: "", typed: "/" + name)
            }
        }
    }

    // MARK: - Running

    func run(_ descriptor: IDEAgentCommandDescriptor, arguments: String, in pinned: IDEAgentConversation? = nil) {
        let chat = shown(pinned)
        switch descriptor.kind {
        case .builtIn(let command):
            chat.draft = ""
            runBuiltIn(command, arguments: arguments, in: pinned)
        case .custom(let template):
            guard chat.canRunCommands else {
                return
            }
            if template.usesShellSubstitution {
                chat.appendNotice("Lines like !`command` in /\(template.name) are sent as text: Umbra does not run them.")
            }
            let typed = ("/" + descriptor.name + " " + arguments).trimmingCharacters(in: .whitespaces)
            submitWithToolGrant(
                typed: typed, modelText: template.expand(arguments: arguments), kind: "command", name: template.name, chat: chat,
                source: template.source, tools: template.allowedTools,
                state: IDEAgentSkillConsent.state(of: template, trust: settings.skillTrust),
                fingerprint: IDEAgentSkillTrust.fingerprint(of: template))
        case .skill(let skill):
            guard chat.canRunCommands else {
                return
            }
            let typed = ("/" + descriptor.name + " " + arguments).trimmingCharacters(in: .whitespaces)
            submitWithToolGrant(
                typed: typed, modelText: Self.skillMessage(skill, arguments: arguments), kind: "skill", name: skill.name, chat: chat,
                source: skill.source, tools: skill.allowedTools,
                state: IDEAgentSkillConsent.state(of: skill, trust: settings.skillTrust),
                fingerprint: IDEAgentSkillTrust.fingerprint(of: skill))
        }
    }

    /// Sends a command or skill. Its `allowed-tools` pre-approve tools for the run; for something a repository
    /// ships that waits for the user's yes the first time (and again when it changes), and a "no" still runs it,
    /// with every tool asking as usual.
    private func submitWithToolGrant(
        typed: String, modelText: String, kind: String, name: String, chat: IDEAgentConversation, source: String, tools: [String],
        state: IDEAgentSkillConsent.State, fingerprint: String
    ) {
        let conversation = chat
        let declinedNotice = "/\(name) is from \(source) in this project. Its pre-approved tools were not allowed, so every tool asks as usual. "
            + "Settings ▸ Agent ▸ Skills can ask again."
        switch state {
        case .notNeeded, .trusted:
            conversation.submit(text: typed, modelText: modelText, allowedTools: tools)
        case .declined:
            conversation.submit(text: typed, modelText: modelText, allowedTools: [])
            conversation.appendNotice(declinedNotice)
        case .unknown:
            guard let host else {
                conversation.submit(text: typed, modelText: modelText, allowedTools: [])
                return
            }
            let trust = settings.skillTrust
            Task { @MainActor [weak conversation] in
                let result = await IDEAgentSkillConsent.allowedTools(
                    state: state, fingerprint: fingerprint, tools: tools, trust: trust
                ) {
                    await host.agentConfirmSkillTools(kind: kind, name: name, source: source, tools: tools)
                }
                guard let conversation else {
                    return
                }
                guard conversation.canRunCommands else {
                    conversation.appendNotice("\(typed) was not sent: a run started while you were deciding.")
                    return
                }
                conversation.submit(text: typed, modelText: modelText, allowedTools: result.tools)
                if result.declined { conversation.appendNotice(declinedNotice) }
            }
        }
    }

    /// What the model is sent when the user runs a skill themselves: what they typed, then the skill's
    /// instructions in the same block the `skill` tool returns (so a second load is refused and a summary keeps
    /// it).
    static func skillMessage(_ skill: Skill, arguments: String) -> String {
        let typed = ("/" + skill.name + " " + arguments).trimmingCharacters(in: .whitespaces)
        return typed + "\n\n" + skill.activationText()
            + "\n\nThe user started this skill themselves; follow its instructions."
    }

    func runBuiltIn(_ command: IDEAgentBuiltInCommand, arguments: String = "", in pinned: IDEAgentConversation? = nil) {
        let chat = shown(pinned)
        switch command {
        case .new:
            guard !refusesNavigation("new", pinned: pinned, chat: chat) else { return }
            newConversation()
            composerFocusRequest += 1
        case .clear:
            clear(in: pinned)
        case .resume:
            guard !refusesNavigation("resume", pinned: pinned, chat: chat) else { return }
            if arguments.isEmpty {
                // The list of chats is the argument picker: put the caret where it shows.
                chat.draft = "/resume "
                composerFocusRequest += 1
            } else if let match = bestChat(matching: arguments) {
                resume(match.id)
            } else {
                chat.appendNotice("No saved chat matches “\(arguments)”.")
            }
        case .rewind:
            if chat.rewindTargets.isEmpty {
                chat.appendNotice("There is no earlier message to go back to.")
            } else {
                rewindRequest = IDEAgentRewindRequest(conversationID: chat.id)
            }
        case .fork:
            guard !refusesNavigation("fork", pinned: pinned, chat: chat) else { return }
            let id = chat.id
            Task { await fork(id) }
        case .compact:
            let focus = arguments.isEmpty ? nil : arguments
            Task { await chat.compact(focus: focus) }
        case .plan:
            changeMode(to: .plan, in: chat)
            if !arguments.isEmpty, chat.canRunCommands { chat.submit(text: arguments) }
        case .mode:
            if arguments.isEmpty {
                chat.draft = "/mode "
                composerFocusRequest += 1
            } else if let mode = PermissionMode(spoken: arguments) {
                changeMode(to: mode, in: chat)
            } else {
                chat.appendNotice("“\(arguments)” is not a mode. Choose manual, accept-edits, auto or plan.")
            }
        case .permissions:
            onOpenSettings?()
        case .model:
            settingsRequest += 1
        case .history:
            host?.agentShowLocalHistory()
        case .export:
            exportTranscript(arguments: arguments, in: pinned)
        case .loop:
            startLoopCommand(arguments: arguments, in: pinned)
        case .schedule:
            scheduleCommand(arguments: arguments, in: pinned)
        case .initialize:
            guard chat.canRunCommands else {
                return
            }
            chat.submit(text: "/init", modelText: Self.initPrompt)
        case .cost:
            chat.appendNotice(Self.costNotice(
                usage: chat.usage, cost: chat.cost,
                usageByModel: chat.usageByModel, helperName: settings.helperChoice?.model))
        case .usage:
            isShowingUsage = true
        case .local:
            guard chat.canRunCommands else {
                return
            }
            chat.runLocal(prompt: arguments)
        case .rename:
            if arguments.isEmpty {
                chat.appendNotice("Give the chat a name: /rename <name>.")
            } else {
                chat.rename(arguments)
            }
        case .help:
            chat.appendNotice(helpText())
        }
    }

    /// A view pinned to a chat cannot move the project's own selection from another window, so the commands
    /// that open or start another chat say where to do that instead.
    private func refusesNavigation(_ command: String, pinned: IDEAgentConversation?, chat: IDEAgentConversation) -> Bool {
        guard pinned != nil else { return false }
        chat.appendNotice("/\(command) is not available while this thread is shown from another window. Use the thread list to open or start a thread.")
        return true
    }

    private func changeMode(to mode: PermissionMode, in chat: IDEAgentConversation) {
        chat.setMode(mode)
        chat.appendNotice("Mode: \(mode.title). \(mode.detail)")
    }

    /// The saved chat whose title matches best.
    func bestChat(matching query: String) -> SessionSummary? {
        IDEAgentHistorySearch.rank(history, query: query, requiresMatch: true).first
    }

    static func costNotice(
        usage: TokenUsage, cost: Double?, usageByModel: [String: TokenUsage] = [:], helperName: String? = nil
    ) -> String {
        let total = usage.inputTokens + usage.outputTokens
        guard total > 0 else {
            return "Nothing has been sent in this chat yet."
        }
        var text = "\(IDEAgentFormat.tokens(usage.inputTokens)) tokens in "
            + "(\(IDEAgentFormat.tokens(usage.cachedInputTokens)) cached), "
            + "\(IDEAgentFormat.tokens(usage.outputTokens)) out."
        if let cost {
            text += " About \(IDEAgentPrices.format(cost))."
        } else {
            text += " No price is known for this model, so there is no cost estimate."
        }
        if let helperName,
           let helper = usageByModel[helperName],
           helper.inputTokens + helper.outputTokens > 0 {
            text += " \(IDEAgentFormat.tokens(helper.inputTokens + helper.outputTokens)) of those ran "
                + "on the helper model (\(helperName)), keeping them off the hosted model."
        }
        return text
    }

    private func helpText() -> String {
        let descriptors = commandCatalog.descriptors
        var lines = ["Commands (type / to pick one):"]
        for descriptor in descriptors {
            var line = "/" + descriptor.name
            if let hint = descriptor.argumentHint { line += " " + hint }
            if !descriptor.summary.isEmpty { line += "  —  " + descriptor.summary }
            lines.append(line)
        }
        lines.append("@ mentions a file. ! runs a command yourself and shows the agent its output "
            + "with your next message. ⇧Tab changes the mode."
            + (IDEMenuShortcuts.displayString(for: .newAgentChat).map { " \($0) opens a new chat." } ?? ""))
        return lines.joined(separator: "\n")
    }

    // MARK: - Export

    func exportTranscript(arguments: String = "", in pinned: IDEAgentConversation? = nil) {
        let chat = shown(pinned)
        let words = Set(arguments.split(whereSeparator: \.isWhitespace).map { $0.lowercased() })
        if words.contains("json") {
            let conversation = chat
            Task { await exportJSON(from: conversation) }
            return
        }
        let hideTools = words.contains("--hide-tools") || words.contains("hide-tools") || words.contains("--no-tools")
        let title = chat.title
        let markdown = IDEAgentTranscriptExport.markdown(title: title, entries: chat.entries, hideTools: hideTools)
        exportHandler(IDEAgentTranscriptExport.fileName(for: title), markdown)
    }

    /// `/loop <interval> [count] <prompt>`: resend the prompt on a timer, one run at a time,
    /// while the app is open. Stops on Stop, an error, a budget stop or the count (default 10).
    func startLoopCommand(arguments: String, in pinned: IDEAgentConversation? = nil) {
        let chat = shown(pinned)
        let words = arguments.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let intervalText = words.first, let interval = IDEAgentLoopInterval.parse(intervalText) else {
            chat.appendNotice(Self.loopUsage)
            return
        }
        var rest = Array(words.dropFirst())
        var maxRuns = IDEAgentConversation.defaultLoopRuns
        if let first = rest.first, let count = Int(first), count > 0 {
            maxRuns = count
            rest.removeFirst()
        }
        let prompt = rest.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else {
            chat.appendNotice(Self.loopUsage)
            return
        }
        chat.startLoop(interval: interval, prompt: prompt, maxRuns: maxRuns)
    }

    /// `/schedule` lists the project's schedules; `/schedule <interval> [--auto] <prompt>` adds one, with this
    /// chat's model or agent and its mode (Auto only with `--auto`).
    func scheduleCommand(arguments: String, in pinned: IDEAgentConversation? = nil) {
        let chat = shown(pinned)
        guard !arguments.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            isShowingSchedules = true
            return
        }
        guard projectRoot != nil, usageStore != nil else {
            chat.appendNotice("Schedules belong to a saved project: open a project folder first.")
            return
        }
        var words = arguments.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let intervalText = words.first, let interval = IDEAgentLoopInterval.parse(intervalText) else {
            chat.appendNotice(Self.scheduleUsage)
            return
        }
        words.removeFirst()
        guard interval >= IDEAgentSchedule.minimumInterval else {
            chat.appendNotice("A schedule runs at most every 5 minutes. For a quicker repeat in this chat, use /loop.")
            return
        }
        let auto = words.first == "--auto"
        if auto { words.removeFirst() }
        let prompt = words.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else {
            chat.appendNotice(Self.scheduleUsage)
            return
        }
        let mode: PermissionMode = auto ? .auto : (chat.mode == .auto ? .acceptEdits : chat.mode)
        let schedule = IDEAgentSchedule(
            name: IDEAgentSchedule.name(for: prompt), prompt: prompt, interval: interval, mode: mode,
            modelChoice: chat.modelChoice, binding: IDEACPBinding(agentID: chat.resolvedACPAgentID),
            createdAt: Date())
        scheduler.add(schedule)
        chat.appendNotice(
            "Scheduled “\(schedule.name)” \(IDEAgentScheduler.describe(interval: interval)) in this project, in \(mode.title). "
            + "It runs while a window has this project open, each run in a chat of its own; "
            + "a run missed while it was closed is offered, not run. /schedule lists them.")
    }

    static let scheduleUsage =
        "Schedule runs a prompt in this project on a cadence: /schedule <interval> [--auto] <prompt>, "
        + "e.g. /schedule 1h check the build. At least 5m; 1h, 1d. --auto lets its runs act without asking."

    static let loopUsage =
        "Loop repeats a prompt on a timer: /loop <interval> [count] <prompt>, "
        + "e.g. /loop 5m check git status. Intervals like 30s, 5m or 1h; a bare number means minutes."

    private func exportJSON(from conversation: IDEAgentConversation) async {
        let snapshot = await conversation.exportSnapshot()
        do {
            let data = try IDEAgentTranscriptExport.jsonData(snapshot)
            exportHandler(IDEAgentTranscriptExport.jsonFileName(for: snapshot.title), String(decoding: data, as: UTF8.self))
        } catch {
            conversation.appendNotice("Could not export this chat as JSON: \(error.localizedDescription)")
        }
    }

    /// The default way a transcript is saved: a save panel.
    static func presentSavePanel(name: String, text: String) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        if name.hasSuffix(".json") {
            panel.allowedContentTypes = [.json]
        } else {
            panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        }
        panel.canCreateDirectories = true
        panel.begin { response in
            guard response == .OK, let url = panel.url else {
                return
            }
            do {
                try text.write(to: url, atomically: true, encoding: .utf8)
            } catch {
                var alert = IDEAlert.notice(
                    "The Chat Could Not Be Saved", detail: error.localizedDescription, style: .warning)
                alert.runModal()
            }
        }
    }
}

extension PermissionMode {
    /// A mode as a person writes it: `Accept Edits`, `accept-edits`, `accept`, `edits`.
    init?(spoken text: String) {
        let key = text.lowercased().filter { $0.isLetter }
        switch key {
        case "manual", "ask":
            self = .manual
        case "acceptedits", "accept", "edits", "default":
            self = .acceptEdits
        case "auto", "automatic":
            self = .auto
        case "plan", "planning":
            self = .plan
        default:
            return nil
        }
    }
}

extension IDEAgentConversation {
    /// Whether a command that sends a message could do so now.
    var canRunCommands: Bool { !isRunning && settings.hasAcceptedDisclosure }
}
