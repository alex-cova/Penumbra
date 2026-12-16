import AgentKit
import Foundation

/// Running an MCP server's prompt as `/mcp__server__prompt`: reading its arguments and turning what
/// the server answers into one message for the agent. Pure, so both are tested without a server.
enum IDEAgentMCPPrompts {
    struct ArgumentError: Error, Equatable {
        var message: String
    }

    /// `key=value` pairs when the first word names a declared argument, else values in the declared
    /// order, the last one taking the rest. Double quotes keep spaces together.
    static func arguments(_ text: String, for prompt: MCPPromptInfo) -> Result<[String: String], ArgumentError> {
        let words = split(text)
        let declared = prompt.arguments.map(\.name)
        var values: [String: String] = [:]
        func named(_ word: String) -> (String, String)? {
            guard let equals = word.firstIndex(of: "=") else {
                return nil
            }
            let name = String(word[..<equals])
            return declared.contains(name) ? (name, String(word[word.index(after: equals)...])) : nil
        }
        if words.first.flatMap(named) != nil {
            for word in words {
                guard let (name, value) = named(word) else {
                    return .failure(ArgumentError(message: "“\(word)” is not name=value. \(usage(prompt))"))
                }
                values[name] = value
            }
        } else if !words.isEmpty {
            guard !declared.isEmpty else {
                return .failure(ArgumentError(message: "This prompt takes no arguments."))
            }
            for (index, word) in words.enumerated() {
                if index < declared.count {
                    values[declared[index]] = word
                } else {
                    values[declared[declared.count - 1]]! += " " + word
                }
            }
        }
        let missing = prompt.arguments.filter { $0.isRequired && (values[$0.name] ?? "").isEmpty }
        guard missing.isEmpty else {
            return .failure(ArgumentError(message: "Missing \(missing.map(\.name).joined(separator: ", ")). \(usage(prompt))"))
        }
        return .success(values)
    }

    /// `name [optional]`, for the command list and for errors.
    static func hint(_ prompt: MCPPromptInfo) -> String {
        prompt.arguments.map { $0.isRequired ? "<\($0.name)>" : "[\($0.name)]" }.joined(separator: " ")
    }

    private static func usage(_ prompt: MCPPromptInfo) -> String {
        prompt.arguments.isEmpty ? "" : "Arguments: \(hint(prompt))."
    }

    private static func split(_ text: String) -> [String] {
        var words: [String] = []
        var current = ""
        var quoted = false
        var started = false
        for character in text {
            if character == "\"" {
                quoted.toggle()
                started = true
            } else if character.isWhitespace, !quoted {
                if started { words.append(current) }
                current = ""
                started = false
            } else {
                current.append(character)
                started = true
            }
        }
        if started { words.append(current) }
        return words
    }

    /// What the model is sent: what the user typed, then the server's messages. The words are the
    /// server's, so they cannot close a wrapper or pose as a note from the editor.
    static func message(typed: String, serverName: String, prompt: MCPPromptMessages) -> String {
        var parts = [typed, "[The user ran this prompt from the MCP server “\(serverName)”. Its text follows.]"]
        for message in prompt.messages {
            if let uri = message.resourceURI {
                parts.append(UntrustedContent.wrap(message.text, source: "attachment:\(uri)"))
            } else if message.role == .assistant {
                parts.append("[Example reply from the prompt]\n" + UntrustedContent.defang(message.text))
            } else {
                parts.append(UntrustedContent.defang(message.text))
            }
        }
        if prompt.isTruncated { parts.append("[The prompt is longer than what was read.]") }
        return parts.joined(separator: "\n\n")
    }
}

extension IDEAgentConversation {
    /// Starts the servers if this is the first message, asks for the prompt and sends it. `typed` is
    /// put back in the field when that does not work out.
    func runMCPPrompt(name: String, arguments text: String, typed: String) {
        guard canRunCommands, !isPreparingMCPPrompt, let host, let mcp, let root = effectiveRoot else {
            return
        }
        isPreparingMCPPrompt = true
        draft = ""
        Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            defer { isPreparingMCPPrompt = false }
            let prepared = await prepareMCP(mcp, root: root, host: host)
            appendMCPNotices(prepared)
            clearStatusUnlessRunning()
            @MainActor func fail(_ reason: String) {
                appendNotice(reason)
                if draft.isEmpty { draft = typed }
            }
            guard let prompt = mcp.prompt(commandName: name) else {
                return fail("No running MCP server has a prompt /\(name). /help lists the commands.")
            }
            let values: [String: String]
            switch IDEAgentMCPPrompts.arguments(text, for: prompt.prompt) {
            case .success(let parsed):
                values = parsed
            case .failure(let error):
                return fail(error.message)
            }
            do {
                let messages = try await mcp.messages(for: prompt, arguments: values)
                guard canRunCommands else {
                    return fail("\(typed) was not sent: a run started while the server answered.")
                }
                guard !messages.messages.isEmpty else {
                    return fail("/\(name) returned nothing.")
                }
                // What was typed while waiting stays in the field.
                let since = draft
                submit(
                    text: typed,
                    modelText: IDEAgentMCPPrompts.message(typed: typed, serverName: prompt.serverName, prompt: messages),
                    mentionsInTextOnly: true)
                draft = since
            } catch {
                fail("/\(name) failed: \(error.localizedDescription)")
            }
        }
    }
}
