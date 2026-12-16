@testable import AgentKit
import Foundation
import Testing

/// `ACPV2Updates` turns v2 upserts into the v1 updates the session already understands.
@Suite struct ACPV2UpdatesTests {
    private func update(_ json: String) throws -> JSONValue { try JSONValue(parsing: json) }

    private func convert(_ converter: inout ACPV2Updates, _ json: String, session: String = "s1") throws -> [JSONValue] {
        converter.convert(sessionId: session, update: try update(json)).updates
    }

    @Test func aMessageUpsertSendsOnlyWhatIsNew() throws {
        var converter = ACPV2Updates()
        let first = try convert(&converter, #"{"sessionUpdate":"agent_message","messageId":"m","content":[{"type":"text","text":"Hel"}]}"#)
        let second = try convert(&converter, #"{"sessionUpdate":"agent_message","messageId":"m","content":[{"type":"text","text":"Hello"}]}"#)
        let repeated = try convert(&converter, #"{"sessionUpdate":"agent_message","messageId":"m","content":[{"type":"text","text":"Hello"}]}"#)
        #expect(first.first?["content"]?.string("text") == "Hel")
        #expect(second.first?["content"]?.string("text") == "lo")
        #expect(repeated.isEmpty)
        #expect(second.first?.string("sessionUpdate") == "agent_message_chunk")
    }

    @Test func aRewriteThatIsNotAnExtensionIsNotAppendedAgain() throws {
        var converter = ACPV2Updates()
        _ = try convert(&converter, #"{"sessionUpdate":"agent_message","messageId":"m","content":[{"type":"text","text":"abc"}]}"#)
        let rewritten = try convert(&converter, #"{"sessionUpdate":"agent_message","messageId":"m","content":[{"type":"text","text":"xyz"}]}"#)
        #expect(rewritten.isEmpty)
    }

    @Test func whatWasKeptForAMessageIsDroppedWhenTheTurnEnds() throws {
        var converter = ACPV2Updates()
        let json = #"{"sessionUpdate":"agent_message","messageId":"m","content":[{"type":"text","text":"same"}]}"#
        #expect(try convert(&converter, json).count == 1)
        #expect(try convert(&converter, json).isEmpty)
        _ = converter.convert(sessionId: "s1", update: try update(#"{"sessionUpdate":"state_update","state":"idle","stopReason":"end_turn"}"#))
        #expect(try convert(&converter, json).count == 1)
    }

    @Test func chunksCountTowardALaterUpsertAndMessagesOfDifferentKindsStaySeparate() throws {
        var converter = ACPV2Updates()
        _ = try convert(&converter, #"{"sessionUpdate":"agent_message_chunk","messageId":"m","content":{"type":"text","text":"A"}}"#)
        let upsert = try convert(&converter, #"{"sessionUpdate":"agent_message","messageId":"m","content":[{"type":"text","text":"AB"}]}"#)
        let thought = try convert(&converter, #"{"sessionUpdate":"agent_thought","messageId":"m","content":[{"type":"text","text":"hm"}]}"#)
        #expect(upsert.first?["content"]?.string("text") == "B")
        #expect(thought.first?.string("sessionUpdate") == "agent_thought_chunk")
        #expect(thought.first?["content"]?.string("text") == "hm")
    }

    @Test func theFirstToolCallUpdateCreatesTheCallAndLaterOnesPatchIt() throws {
        var converter = ACPV2Updates()
        let created = try convert(&converter, #"{"sessionUpdate":"tool_call_update","toolCallId":"c","title":"Read","kind":"read"}"#)
        let patched = try convert(&converter, #"{"sessionUpdate":"tool_call_update","toolCallId":"c","status":"completed"}"#)
        #expect(created.first?.string("sessionUpdate") == "tool_call")
        #expect(created.first?.string("status") == "pending")
        #expect(patched.first?.string("sessionUpdate") == "tool_call_update")
        #expect(patched.first?["title"] == nil)
        #expect(patched.first?["content"] == nil)
    }

    @Test func aToolCallIdIsScopedToItsSession() throws {
        var converter = ACPV2Updates()
        _ = try convert(&converter, #"{"sessionUpdate":"tool_call_update","toolCallId":"c","title":"Parent"}"#, session: "parent")
        let child = try convert(&converter, #"{"sessionUpdate":"tool_call_update","toolCallId":"c","title":"Child"}"#, session: "child")
        #expect(child.first?.string("sessionUpdate") == "tool_call")
    }

    @Test func statusesV1DoesNotHaveAreMapped() throws {
        var converter = ACPV2Updates()
        _ = try convert(&converter, #"{"sessionUpdate":"tool_call_update","toolCallId":"c"}"#)
        let paused = try convert(&converter, #"{"sessionUpdate":"tool_call_update","toolCallId":"c","status":"paused"}"#)
        let cancelled = try convert(&converter, #"{"sessionUpdate":"tool_call_update","toolCallId":"c","status":"cancelled"}"#)
        #expect(paused.first?.string("status") == "in_progress")
        #expect(cancelled.first?.string("status") == "failed")
    }

    @Test func contentChunksAccumulateAndAnUpdateReplacesThem() throws {
        var converter = ACPV2Updates()
        _ = try convert(&converter, #"{"sessionUpdate":"tool_call_update","toolCallId":"c"}"#)
        _ = try convert(
            &converter,
            #"{"sessionUpdate":"tool_call_content_chunk","toolCallId":"c","#
                + #""content":{"type":"content","content":{"type":"text","text":"a"}}}"#)
        let two = try convert(
            &converter,
            #"{"sessionUpdate":"tool_call_content_chunk","toolCallId":"c","#
                + #""content":{"type":"content","content":{"type":"text","text":"b"}}}"#)
        #expect(two.first?["content"]?.arrayValue?.count == 2)
        let replaced = try convert(
            &converter,
            #"{"sessionUpdate":"tool_call_update","toolCallId":"c","content":["#
                + #"{"type":"content","content":{"type":"text","text":"z"}}]}"#)
        #expect(replaced.first?["content"]?.arrayValue?.count == 1)
        let cleared = try convert(&converter, #"{"sessionUpdate":"tool_call_update","toolCallId":"c","content":null}"#)
        #expect(cleared.first?["content"]?.arrayValue?.isEmpty == true)
    }

    @Test func aChunkForAnUnseenCallCreatesIt() throws {
        var converter = ACPV2Updates()
        let out = try convert(
            &converter,
            #"{"sessionUpdate":"tool_call_content_chunk","toolCallId":"new","#
                + #""content":{"type":"content","content":{"type":"text","text":"x"}}}"#)
        #expect(out.first?.string("sessionUpdate") == "tool_call")
    }

    @Test func aDiffIsShownAsItsPatch() throws {
        var converter = ACPV2Updates()
        let json = #"{"sessionUpdate":"tool_call_update","toolCallId":"c","kind":"edit","content":[{"type":"diff","#
            + #""changes":[{"operation":"modify","path":"/p/a.swift"},{"operation":"move","path":"/p/b.swift","#
            + #""oldPath":"/p/c.swift"}],"patch":{"format":"git_patch","text":"diff --git /p/a.swift /p/a.swift\n"#
            + #"@@ -1 +1 @@\n-old\n+new\n"}}]}"#
        let out = try convert(&converter, json)
        let text = out.first?["content"]?.arrayValue?.first?["content"]?.string("text")
        #expect(text?.contains("modify /p/a.swift") == true)
        #expect(text?.contains("move /p/c.swift → /p/b.swift") == true)
        #expect(text?.contains("+new") == true)
    }

    @Test func aDiffWithoutAPatchStillNamesTheFiles() {
        let item: JSONValue = .object([
            "type": "diff",
            "changes": .array([.object(["operation": "add", "path": "/p/new.bin", "fileType": "binary"])])
        ])
        #expect(ACPV2Updates.describeDiff(item) == "add /p/new.bin")
    }

    @Test func anAgentOwnedTerminalIsShownAsItsOutputAndKeepsUpdating() throws {
        var converter = ACPV2Updates()
        _ = try convert(
            &converter,
            #"{"sessionUpdate":"tool_call_update","toolCallId":"c","kind":"execute","#
                + #""content":[{"type":"terminal","terminalId":"t"}]}"#)
        let hello = Data("hello ".utf8).base64EncodedString()
        let world = Data("world\n".utf8).base64EncodedString()
        _ = try convert(&converter, #"{"sessionUpdate":"terminal_output_chunk","terminalId":"t","data":"\#(hello)"}"#)
        let second = try convert(&converter, #"{"sessionUpdate":"terminal_output_chunk","terminalId":"t","data":"\#(world)"}"#)
        #expect(second.first?.string("toolCallId") == "c")
        #expect(second.first?["content"]?.arrayValue?.first?["content"]?.string("text") == "hello world\n")
        let exited = try convert(&converter, #"{"sessionUpdate":"terminal_update","terminalId":"t","exitStatus":{"exitCode":0}}"#)
        #expect(exited.first?["content"]?.arrayValue?.first?["content"]?.string("text") == "hello world\n[exit code 0]")
        // A snapshot replaces what was kept.
        let snapshot = Data("fresh".utf8).base64EncodedString()
        let replaced = try convert(&converter, #"{"sessionUpdate":"terminal_update","terminalId":"t","output":{"data":"\#(snapshot)"}}"#)
        #expect(replaced.first?["content"]?.arrayValue?.first?["content"]?.string("text")?.hasPrefix("fresh") == true)
    }

    @Test func terminalOutputThatArrivesBeforeItsToolCallIsStillShown() throws {
        var converter = ACPV2Updates()
        let data = Data("early".utf8).base64EncodedString()
        let first = try convert(&converter, #"{"sessionUpdate":"terminal_output_chunk","terminalId":"t","data":"\#(data)"}"#)
        #expect(first.isEmpty)
        let call = try convert(&converter, #"{"sessionUpdate":"tool_call_update","toolCallId":"c","content":[{"type":"terminal","terminalId":"t"}]}"#)
        #expect(call.first?["content"]?.arrayValue?.first?["content"]?.string("text") == "early")
    }

    @Test func terminalOutputIsBounded() throws {
        var converter = ACPV2Updates()
        _ = try convert(&converter, #"{"sessionUpdate":"tool_call_update","toolCallId":"c","content":[{"type":"terminal","terminalId":"t"}]}"#)
        let big = Data(repeating: UInt8(ascii: "x"), count: ACPV2Updates.maximumTerminalBytes * 2).base64EncodedString()
        let out = try convert(&converter, #"{"sessionUpdate":"terminal_output_chunk","terminalId":"t","data":"\#(big)"}"#)
        let text = out.first?["content"]?.arrayValue?.first?["content"]?.string("text")
        #expect(text?.utf8.count == ACPV2Updates.maximumTerminalBytes)
    }

    @Test func plansAndTheirRemovalMapToV1Plans() throws {
        var converter = ACPV2Updates()
        let plan = try convert(
            &converter,
            #"{"sessionUpdate":"plan_update","planId":"p","plan":{"type":"items","entries":["#
                + #"{"content":"a","priority":"high","status":"cancelled"}]}}"#)
        #expect(plan.first?.string("sessionUpdate") == "plan")
        #expect(plan.first?["entries"]?.arrayValue?.first?.string("status") == "completed")
        let removed = try convert(&converter, #"{"sessionUpdate":"plan_removed","planId":"p"}"#)
        #expect(removed.first?["entries"]?.arrayValue?.isEmpty == true)
    }

    @Test func aStateUpdateIsReportedAndNotForwarded() throws {
        var converter = ACPV2Updates()
        let result = converter.convert(
            sessionId: "s",
            update: try update(
                #"{"sessionUpdate":"state_update","state":"idle","stopReason":"error","#
                    + #""error":{"code":-32000,"message":"boom"}}"#))
        #expect(result.updates.isEmpty)
        #expect(result.state == ACPV2Updates.StateSignal(state: "idle", stopReason: "error", error: JSONRPCError(code: -32_000, message: "boom")))
    }

    @Test func unknownAndSharedUpdatesPassThrough() throws {
        var converter = ACPV2Updates()
        let usage = try convert(&converter, #"{"sessionUpdate":"usage_update","used":10,"size":100}"#)
        let future = try convert(&converter, #"{"sessionUpdate":"something_new","x":1}"#)
        let replay = try convert(&converter, #"{"sessionUpdate":"replay_complete"}"#)
        #expect(usage.first?.string("sessionUpdate") == "usage_update")
        #expect(future.first?.string("sessionUpdate") == "something_new")
        #expect(replay.isEmpty)
    }

    @Test func aModeOptionChangeAlsoReportsTheModeV1Knows() throws {
        var converter = ACPV2Updates()
        let options = ACPV2Updates.configOptions(.array([FakeACPV2Agent.modeOption]))
        let modes = converter.modes(from: options)
        #expect(modes?.string("currentModeId") == "default")
        #expect(converter.modeConfigID == "mode")
        let changed = try convert(
            &converter,
            #"{"sessionUpdate":"config_option_update","configOptions":[{"configId":"mode","name":"Mode","#
                + #""category":"mode","type":"select","currentValue":"plan","options":[{"value":"default","#
                + #""name":"Default"},{"value":"plan","name":"Plan"}]}]}"#)
        #expect(changed.map { $0.string("sessionUpdate") } == ["config_option_update", "current_mode_update"])
        #expect(changed.last?.string("currentModeId") == "plan")
        #expect(changed.first?["configOptions"]?.arrayValue?.first?.string("id") == "mode")
    }
}
