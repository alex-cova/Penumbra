@testable import AgentKit
import Foundation
import Testing

/// `ACPVersionProbe` asks an agent for protocol 2 with one `initialize` and nothing else (P2.4).
@Suite struct ACPVersionProbeTests {
    /// The agent's side; `connection` is held so it keeps running.
    private struct Peer {
        let transport: ACPInMemoryTransport
        let methods: ACPLocked<[String]>
        let params: ACPLocked<JSONValue?>
        let connection: ACPConnection
    }

    /// An agent that answers `initialize` with whatever the closure says and records every method it receives.
    private func agent(
        _ answer: @escaping @Sendable (JSONValue?) -> Result<JSONValue, JSONRPCError>
    ) async -> Peer {
        let (client, peer) = acpPair()
        let methods = ACPLocked<[String]>([])
        let params = ACPLocked<JSONValue?>(nil)
        let connection = ACPConnection(transport: peer)
        await connection.setRequestHandler { method, requestParams in
            methods.mutate { $0.append(method) }
            if method == "initialize" {
                params.set(requestParams)
                return answer(requestParams)
            }
            return .failure(.methodNotFound(method))
        }
        await connection.start()
        return Peer(transport: client, methods: methods, params: params, connection: connection)
    }

    @Test func aV2AgentIsAcceptedAndNothingElseIsSent() async {
        let response: JSONValue = .object([
            "protocolVersion": 2,
            "info": .object(["name": "Adapter", "version": "9"]),
            "capabilities": .object([
                "cancel": .object([:]),
                "session": .object(["prompt": .object(["image": .object([:])]), "resume": .object([:])])
            ]),
            "authMethods": .array([])
        ])
        let peer = await agent { _ in .success(response) }
        let (methods, params) = (peer.methods, peer.params)
        let outcome = await ACPVersionProbe.run(transport: peer.transport)
        _ = peer.connection
        #expect(outcome == .accepted(version: 2, response: response))
        #expect(methods.get() == ["initialize"])
        #expect(params.get()?["protocolVersion"] == .int(2))
        #expect(params.get()?["info"]?.string("name") != nil)
        #expect(params.get()?["capabilities"] == .object([:]))
        #expect(params.get()?["clientInfo"] == nil)
        #expect(params.get()?["clientCapabilities"] == nil)
        #expect(ACPVersionProbe.capabilityNames(in: response) == ["cancel", "session.prompt", "session.resume"])
    }

    @Test func anAgentThatEchoesTheVersionInTheOldShapeIsNotAV2Agent() async {
        let response: JSONValue = .object([
            "protocolVersion": 2, "agentCapabilities": .object(["loadSession": true]), "authMethods": .array([])
        ])
        let peer = await agent { _ in .success(response) }
        let outcome = await ACPVersionProbe.run(transport: peer.transport)
        _ = peer.connection
        #expect(outcome == .claimedWithoutShape(version: 2, response: response))
    }

    /// Answers captured from the installed adapters on 2026-12-15 (`ACPV2LiveProbeTests`).
    @Test(arguments: ["v2-initialize-claude-code.json", "v2-initialize-codex.json"])
    func aCapturedAdapterAnswerIsAV2Answer(name: String) throws {
        let response = try JSONValue(parsing: fixtureText("ACP/\(name)"))
        #expect(ACPVersionProbe.classify(response: response, requested: 2) == .accepted(version: 2, response: response))
        #expect(response["clientInfo"] == nil && response["agentInfo"] == nil)
        #expect(response["info"]?.string("name") != nil)
        #expect(ACPVersionProbe.capabilityNames(in: response).contains("session.prompt"))
    }

    @Test func aV1OnlyAgentAnswersLower() async {
        let response: JSONValue = .object([
            "protocolVersion": 1, "agentCapabilities": .object(["loadSession": true]), "authMethods": .array([])
        ])
        let peer = await agent { _ in .success(response) }
        let outcome = await ACPVersionProbe.run(transport: peer.transport)
        _ = peer.connection
        #expect(outcome == .answeredLower(version: 1, response: response))
        #expect(ACPVersionProbe.capabilityNames(in: response) == ["loadSession"])
    }

    @Test func aRejectionNamesTheVersionsTheAgentSupports() async {
        let peer = await agent { _ in
            .failure(JSONRPCError(
                code: -32_022, message: "Unsupported protocol version",
                data: .object(["requested": 2, "supported": .array([3])])))
        }
        let outcome = await ACPVersionProbe.run(transport: peer.transport)
        _ = peer.connection
        #expect(outcome == .rejected(requested: 2, supported: [3], message: "Unsupported protocol version"))
    }

    @Test func anotherErrorIsAFailure() async {
        let peer = await agent { _ in .failure(JSONRPCError(code: -32_602, message: "Invalid params")) }
        let outcome = await ACPVersionProbe.run(transport: peer.transport)
        _ = peer.connection
        guard case .failed(let reason) = outcome else {
            Issue.record("expected a failure: \(outcome)")
            return
        }
        #expect(reason.contains("Invalid params"))
    }

    @Test func aResultWithoutAVersionIsAFailure() async {
        let peer = await agent { _ in .success(.object(["authMethods": .array([])])) }
        let outcome = await ACPVersionProbe.run(transport: peer.transport)
        _ = peer.connection
        guard case .failed = outcome else {
            Issue.record("expected a failure: \(outcome)")
            return
        }
    }

    @Test func aSilentAgentTimesOut() async {
        let (client, _) = acpPair()
        let outcome = await ACPVersionProbe.run(transport: client, timeout: .milliseconds(100))
        guard case .failed = outcome else {
            Issue.record("expected a failure: \(outcome)")
            return
        }
    }
}
