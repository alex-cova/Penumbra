import Foundation

/// A free check of which ACP protocol version an agent speaks (P2.4, `docs/ACP_V2_EVALUATION.md`).
///
/// It sends one `initialize` that asks for `requestedVersion` (2) in that version's shape, reads the answer and
/// closes the transport. It never creates a session, authenticates or sends a prompt, so it costs nothing and
/// leaves nothing in the agent's history. It is not part of any chat: `ACPClientSession` is untouched.
public enum ACPVersionProbe {
    public enum Outcome: Sendable, Equatable {
        /// The agent accepted the requested version. `response` is its `initialize` result, verbatim.
        case accepted(version: Int, response: JSONValue)
        /// The agent said it speaks the requested version but answered in the older shape (`agentCapabilities`
        /// and no `info`/`capabilities`): Kiro does this. A client cannot rely on the number alone.
        case claimedWithoutShape(version: Int, response: JSONValue)
        /// The agent answered with a lower version (a v1-only agent answers 1).
        case answeredLower(version: Int, response: JSONValue)
        /// `-32022`: the agent supports none of the requested versions, and says which it does.
        case rejected(requested: Int?, supported: [Int], message: String)
        /// Any other JSON-RPC error, a timeout, a closed transport or an answer that is not an initialize result.
        case failed(String)
    }

    /// The `initialize` params of ACP v2 (`info` and `capabilities` replace `clientInfo` and `clientCapabilities`;
    /// nothing is advertised, since the probe does not use any client method).
    public static func requestParams(version: Int, name: String = "AgentKit probe", clientVersion: String = "1") -> JSONValue {
        .object([
            "protocolVersion": .int(version),
            "info": .object(["name": .string(name), "version": .string(clientVersion)]),
            "capabilities": .object([:])
        ])
    }

    public static func run(
        transport: any ACPTransport, requestedVersion: Int = 2, timeout: Duration = .seconds(15)
    ) async -> Outcome {
        let connection = ACPConnection(transport: transport)
        // An agent may ask the client for something; the probe supports no client method.
        await connection.setRequestHandler { method, _ in .failure(.methodNotFound(method)) }
        await connection.start()
        let outcome: Outcome
        do {
            let response = try await connection.request(
                method: "initialize", params: requestParams(version: requestedVersion), timeout: timeout)
            outcome = classify(response: response, requested: requestedVersion)
        } catch let error as ACPError {
            if case .agentError(let rpc) = error, rpc.code == -32_022 {
                outcome = .rejected(
                    requested: rpc.data?.int("requested"),
                    supported: rpc.data?["supported"]?.arrayValue?.compactMap(\.intValue) ?? [],
                    message: rpc.message)
            } else {
                outcome = .failed(error.localizedDescription)
            }
        } catch {
            outcome = .failed(error.localizedDescription)
        }
        await connection.close()
        return outcome
    }

    static func classify(response: JSONValue, requested: Int) -> Outcome {
        guard let version = response.int("protocolVersion") else {
            return .failed("The initialize result has no protocolVersion.")
        }
        if version < requested {
            return .answeredLower(version: version, response: response)
        }
        // v2's `info` is required and `capabilities` replaces `agentCapabilities`.
        guard response["info"] != nil, response["capabilities"] != nil, response["agentCapabilities"] == nil else {
            return .claimedWithoutShape(version: version, response: response)
        }
        return .accepted(version: version, response: response)
    }

    /// Names only, never values: what a log or a doc table may say about an `initialize` result.
    public static func capabilityNames(in response: JSONValue) -> [String] {
        // v2 calls it `capabilities` (`agentCapabilities` in v1).
        guard let capabilities = response["capabilities"] ?? response["agentCapabilities"],
              case .object(let object) = capabilities else { return [] }
        var names: [String] = []
        for key in object.keys.sorted() {
            if case .object(let inner) = object[key], !inner.isEmpty {
                names += inner.keys.sorted().map { "\(key).\($0)" }
            } else {
                names.append(key)
            }
        }
        return names
    }
}
