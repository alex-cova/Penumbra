import Foundation

extension ACPV2Updates {
    static func chunkName(_ whole: String) -> String {
        whole == "agent_thought" ? "agent_thought_chunk" : whole + "_chunk"
    }

    static func wholeName(_ chunk: String) -> String {
        chunk == "agent_thought_chunk" ? "agent_thought" : String(chunk.dropLast("_chunk".count))
    }

    static func textChunk(_ name: String, _ text: String) -> JSONValue {
        .object(["sessionUpdate": .string(name), "content": .object(["type": "text", "text": .string(text)])])
    }

    /// v1 has no `paused` or `cancelled`: a paused call is still running, a cancelled one ended without a result.
    static func status(_ raw: String) -> String {
        switch raw {
        case "paused":
            "in_progress"
        case "cancelled":
            "failed"
        default:
            raw
        }
    }

    static func text(_ string: String) -> JSONValue {
        .object(["type": "content", "content": .object(["type": "text", "text": .string(string)])])
    }

    static func describeDiff(_ item: JSONValue) -> String {
        let changes = item["changes"]?.arrayValue ?? []
        let heading = changes.map { change -> String in
            let operation = change.string("operation") ?? "modify"
            let path = change.string("path") ?? "?"
            if let old = change.string("oldPath") {
                return "\(operation) \(old) → \(path)"
            }
            return "\(operation) \(path)"
        }.joined(separator: "\n")
        guard let patch = item["patch"], patch.string("format") == "git_patch", let body = patch.string("text") else {
            return heading
        }
        return heading.isEmpty ? body : heading + "\n" + body
    }

    static func planEntry(_ item: JSONValue) -> JSONValue {
        let status = item.string("status") == "cancelled" ? "completed" : item.string("status") ?? "pending"
        return .object([
            "content": item["content"] ?? "",
            "priority": .string(item.string("priority") ?? "medium"),
            "status": .string(status)
        ])
    }
}
