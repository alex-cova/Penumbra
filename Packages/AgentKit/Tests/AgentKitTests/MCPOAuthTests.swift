@testable import AgentKit
import Foundation
import Testing

/// The sign-in server and the MCP server, as far as `URLSession` can tell.
private final class OAuthStub: URLProtocol, @unchecked Sendable {
    struct Request: Sendable {
        var method: String
        var url: String
        var headers: [String: String]
        var body: String
        var form: [String: String] {
            var items = URLComponents()
            items.percentEncodedQuery = body
            return Dictionary((items.queryItems ?? []).map { ($0.name, $0.value ?? "") }) { a, _ in a }
        }
    }
    struct Reply: Sendable {
        var status = 200
        var headers: [String: String] = [:]
        var body = ""
        static func json(_ value: JSONValue, status: Int = 200) -> Self {
            Self(status: status, headers: ["Content-Type": "application/json"], body: (try? value.serialized()) ?? "")
        }
        static let notFound = Self(status: 404)
    }

    nonisolated(unsafe) private static var handler: @Sendable (Request) -> Reply = { _ in Reply() }
    nonisolated(unsafe) private static var seen: [Request] = []
    private static let lock = NSLock()

    static func session(_ handler: @escaping @Sendable (Request) -> Reply) -> URLSession {
        lock.withLock {
            self.handler = handler
            seen = []
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OAuthStub.self]
        return URLSession(configuration: configuration)
    }

    static var requests: [Request] { lock.withLock { seen } }

    // swiftlint:disable:next static_over_final_class
    override class func canInit(with request: URLRequest) -> Bool { true }
    // swiftlint:disable:next static_over_final_class
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4_096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(buffer, count: count)
            }
        }
        let seenRequest = Request(
            method: request.httpMethod ?? "GET", url: request.url?.absoluteString ?? "",
            headers: request.allHTTPHeaderFields ?? [:], body: String(bytes: data, encoding: .utf8) ?? "")
        let reply = Self.lock.withLock {
            Self.seen.append(seenRequest)
            return Self.handler(seenRequest)
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

private final class MemoryOAuthStore: MCPOAuthStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]

    func load(_ key: String) -> Data? { lock.withLock { values[key] } }
    func save(_ data: Data, key: String) throws { lock.withLock { values[key] = data } }
    func delete(_ key: String) { lock.withLock { values[key] = nil } }
    var keys: [String] { lock.withLock { values.keys.sorted() } }
}

private final class Box<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T
    init(_ value: T) { stored = value }
    var value: T {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

private let endpoint = URL(string: "https://mcp.test/mcp")!
private let redirect = "com.example.umbra:/mcp/oauth"

private let metadata: JSONValue = [
    "issuer": "https://auth.test", "authorization_endpoint": "https://auth.test/authorize",
    "token_endpoint": "https://auth.test/token", "registration_endpoint": "https://auth.test/register",
    "revocation_endpoint": "https://auth.test/revoke", "code_challenge_methods_supported": ["S256"]
]

/// A server that speaks all of it: challenge, protected resource, authorization server, tokens.
private func wellBehaved(_ request: OAuthStub.Request) -> OAuthStub.Reply {
    switch request.url {
    case "https://mcp.test/mcp":
        return OAuthStub.Reply(status: 401, headers: [
            "WWW-Authenticate": #"Bearer error="invalid_token", resource_metadata="https://mcp.test/meta", scope="files:read""#
        ])
    case "https://mcp.test/meta":
        return .json(["resource": "https://mcp.test/mcp", "authorization_servers": ["https://auth.test"]])
    case "https://auth.test/.well-known/oauth-authorization-server":
        return .json(metadata)
    case "https://auth.test/register":
        return .json(["client_id": "client-1"], status: 201)
    case "https://auth.test/token":
        return .json(["access_token": "access-1", "refresh_token": "refresh-1", "expires_in": 3_600, "scope": "files:read"])
    case "https://auth.test/revoke":
        return OAuthStub.Reply()
    default:
        return .notFound
    }
}

/// Answers the authorization page as the user saying yes.
private func approving(_ seen: Box<URL?>? = nil, extra: String = "") -> MCPOAuthFlow.Browser {
    { authorize, _ in
        seen?.value = authorize
        let state = URLComponents(url: authorize, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "state" }?.value ?? ""
        return URL(string: "\(redirect)?code=the-code&state=\(state)\(extra)")!
    }
}

private func flow(_ store: MemoryOAuthStore, _ session: URLSession) -> MCPOAuthFlow {
    MCPOAuthFlow(endpoint: endpoint, redirectURI: redirect, store: store, session: session)
}

private func stored(
    _ store: MemoryOAuthStore, expiresIn: TimeInterval? = 3_600, refresh: String? = "refresh-1", resource: String = "https://mcp.test/mcp"
) throws {
    try MCPOAuthCredential(
        accessToken: "access-1", refreshToken: refresh, expiresAt: expiresIn.map { Date().addingTimeInterval($0) },
        clientID: "client-1", clientSecret: nil, usesBasicAuth: false, issuer: "https://auth.test",
        tokenEndpoint: URL(string: "https://auth.test/token")!, revocationEndpoint: URL(string: "https://auth.test/revoke")!,
        scope: nil, resource: resource
    ).save(to: store, key: "k")
}

/// Serialized: the stub's handler is shared.
@Suite(.serialized) struct MCPOAuthTests {
    @Test func aChallengeAndACanonicalResourceAreRead() {
        let parsed = MCPOAuth.challenge(#"Bearer realm="x", resource_metadata="https://a.test/m", scope="read write""#)
        #expect(parsed.resourceMetadata == "https://a.test/m")
        #expect(parsed.scope == "read write")
        #expect(MCPOAuth.challenge("Bearer").resourceMetadata == nil)
        #expect(MCPOAuth.canonicalResource(URL(string: "HTTPS://MCP.Test:443/")!) == "https://mcp.test")
        #expect(MCPOAuth.canonicalResource(URL(string: "https://mcp.test:8443/mcp#x")!) == "https://mcp.test:8443/mcp")
        #expect(MCPOAuth.isSecure(URL(string: "http://127.0.0.1:9/x")!))
        #expect(!MCPOAuth.isSecure(URL(string: "http://mcp.test/x")!))
        // RFC 7636, appendix B.
        #expect(MCPOAuth.challengeS256("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk") == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }

    @Test func aSignInDiscoversRegistersAndExchangesTheCodeWithPKCE() async throws {
        let store = MemoryOAuthStore()
        let session = OAuthStub.session(wellBehaved)
        let authorize = Box<URL?>(nil)
        let credential = try await flow(store, session).signIn(credentialKey: "k", browser: approving(authorize))

        let opened = try #require(authorize.value)
        let items = try #require(URLComponents(url: opened, resolvingAgainstBaseURL: false)?.queryItems)
        let query = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
        #expect(query["client_id"] == "client-1")
        #expect(query["redirect_uri"] == redirect)
        #expect(query["code_challenge_method"] == "S256")
        #expect(query["resource"] == "https://mcp.test/mcp")
        #expect(query["scope"] == "files:read")

        let token = try #require(OAuthStub.requests.first { $0.url == "https://auth.test/token" })
        #expect(token.form["code"] == "the-code")
        #expect(token.form["grant_type"] == "authorization_code")
        #expect(token.form["resource"] == "https://mcp.test/mcp")
        #expect(MCPOAuth.challengeS256(try #require(token.form["code_verifier"])) == query["code_challenge"])

        #expect(credential.accessToken == "access-1")
        #expect(MCPOAuthCredential.load(from: store, key: "k") == credential)
        #expect("\(credential)" == "MCP credential", "a token never reaches a log")

        // The registration is kept: signing in again does not register another client.
        _ = try await flow(store, session).signIn(credentialKey: "k", browser: approving())
        #expect(OAuthStub.requests.filter { $0.url == "https://auth.test/register" }.count == 1)
    }

    @Test func anOlderServerIsItsOwnSignInServer() async throws {
        let store = MemoryOAuthStore()
        let session = OAuthStub.session { request in
            switch request.url {
            case "https://mcp.test/mcp":
                OAuthStub.Reply(status: 401)
            case "https://mcp.test/register":
                .json(["client_id": "c"])
            case "https://mcp.test/token":
                .json(["access_token": "a", "expires_in": "60"])
            default:
                .notFound
            }
        }
        let authorize = Box<URL?>(nil)
        let credential = try await flow(store, session).signIn(credentialKey: "k", browser: approving(authorize))
        #expect(authorize.value?.path == "/authorize")
        #expect(credential.tokenEndpoint.absoluteString == "https://mcp.test/token")
        #expect(credential.refreshToken == nil)
        #expect(credential.expiresAt != nil, "expires_in as text")
    }

    @Test func whatCannotBeTrustedStopsTheSignIn() async throws {
        let store = MemoryOAuthStore()
        func refused(
            _ browser: @escaping MCPOAuthFlow.Browser = approving(),
            _ change: @escaping @Sendable (OAuthStub.Request) -> OAuthStub.Reply?
        ) async -> MCPOAuthError? {
            let session = OAuthStub.session { change($0) ?? wellBehaved($0) }
            do {
                _ = try await flow(store, session).signIn(credentialKey: "k", browser: browser)
                return nil
            } catch {
                return error as? MCPOAuthError
            }
        }
        func authorizationServer(_ key: String, _ value: JSONValue) -> @Sendable (OAuthStub.Request) -> OAuthStub.Reply? {
            { request in
                guard request.url == "https://auth.test/.well-known/oauth-authorization-server", var object = metadata.objectValue else {
                    return nil
                }
                object[key] = value
                return .json(.object(object))
            }
        }
        let otherIssuer = await refused(approving(), authorizationServer("issuer", "https://evil.test"))
        #expect(otherIssuer?.errorDescription?.contains("another issuer") == true)
        let plainHTTP = await refused(approving(), authorizationServer("token_endpoint", "http://auth.test/token"))
        #expect(plainHTTP == .insecureEndpoint("http://auth.test/token"))
        let noPKCE = await refused(approving(), authorizationServer("code_challenge_methods_supported", ["plain"]))
        #expect(noPKCE?.errorDescription?.contains("PKCE") == true)
        let otherResource = await refused(approving()) { request in
            request.url == "https://mcp.test/meta"
                ? .json(["resource": "https://other.test/mcp", "authorization_servers": ["https://auth.test"]])
                : nil
        }
        #expect(otherResource?.errorDescription?.contains("other.test") == true)
        let forged = await refused({ _, _ in URL(string: "\(redirect)?code=x&state=forged")! }, { _ in nil })
        #expect(forged == .invalidCallback("it belongs to another request"))
        let mixedUp = await refused(approving(extra: "&iss=https://evil.test")) { _ in nil }
        #expect(mixedUp == .invalidCallback("it came from another server"))
        #expect(OAuthStub.requests.allSatisfy { $0.url != "https://auth.test/token" }, "no code is exchanged")
        #expect(MCPOAuthCredential.load(from: store, key: "k") == nil)
    }

    @Test func aTokenIsRefreshedOnceWhenItExpiresOrIsRefused() async throws {
        let store = MemoryOAuthStore()
        let session = OAuthStub.session { _ in .json(["access_token": "access-2", "expires_in": 3_600]) }
        let authorizer = MCPOAuthAuthorizer(store: store, key: "k", endpoint: endpoint, session: session)
        #expect(await authorizer.token() == nil, "not signed in")

        try stored(store)
        #expect(await authorizer.token() == "access-1")
        #expect(OAuthStub.requests.isEmpty)

        // Several requests refused at once: one refresh.
        let tokens = await withTaskGroup(of: String?.self) { group in
            for _ in 0..<5 { group.addTask { await authorizer.rejected(token: "access-1") } }
            return await group.reduce(into: [String?]()) { $0.append($1) }
        }
        #expect(tokens == Array(repeating: "access-2", count: 5))
        #expect(OAuthStub.requests.count == 1)
        #expect(OAuthStub.requests[0].form["grant_type"] == "refresh_token")
        #expect(OAuthStub.requests[0].form["resource"] == "https://mcp.test/mcp")
        #expect(MCPOAuthCredential.load(from: store, key: "k")?.refreshToken == "refresh-1", "kept when no new one is sent")

        try stored(store, expiresIn: 10)
        #expect(await authorizer.token() == "access-2", "about to expire: refreshed before it is sent")
    }

    @Test func aSpentRefreshTokenAndAnotherServersCredentialAreNotUsed() async throws {
        let store = MemoryOAuthStore()
        let session = OAuthStub.session { _ in .json(["error": "invalid_grant"], status: 400) }
        let authorizer = MCPOAuthAuthorizer(store: store, key: "k", endpoint: endpoint, session: session)
        try stored(store)
        #expect(await authorizer.rejected(token: "access-1") == nil)
        #expect(await authorizer.rejected(token: "access-1") == nil)
        #expect(OAuthStub.requests.count == 1, "a spent refresh token is not sent twice")

        try stored(store, resource: "https://other.test/mcp")
        #expect(await authorizer.token() == nil, "a token is only for the server it was asked for")
    }

    @Test func signingOutForgetsAndRevokes() async throws {
        let store = MemoryOAuthStore()
        let session = OAuthStub.session { _ in OAuthStub.Reply() }
        let authorizer = MCPOAuthAuthorizer(store: store, key: "k", endpoint: endpoint, session: session)
        try stored(store)
        await authorizer.signOut()
        #expect(store.keys.isEmpty)
        #expect(OAuthStub.requests.map { $0.form["token"] } == ["refresh-1", "access-1"])
        #expect(await authorizer.token() == nil)
    }

    @Test func aServerThatNeedsSigningInSaysSoAndASignedInOneConnects() async throws {
        let store = MemoryOAuthStore()
        let session = OAuthStub.session { request in
            guard request.headers["Authorization"] == "Bearer access-1" else {
                return OAuthStub.Reply(status: 401)
            }
            guard let message = try? JSONValue(parsing: request.body), let id = message["id"] else {
                return OAuthStub.Reply(status: 202)
            }
            let result: JSONValue = message["method"]?.stringValue == "initialize"
                ? ["protocolVersion": "2025-06-18", "capabilities": ["tools": [:]]]
                : ["tools": [["name": "echo", "inputSchema": ["type": "object"]]]]
            return .json(["jsonrpc": "2.0", "id": id, "result": result])
        }
        func hub() -> MCPHub {
            MCPHub(servers: [MCPServerConfig(name: "docs", url: endpoint.absoluteString)]) { _ in
                MCPHTTPTransport(
                    url: endpoint, authorizer: MCPOAuthAuthorizer(store: store, key: "k", endpoint: endpoint, session: session),
                    session: session)
            }
        }
        let signedOut = hub()
        #expect(await signedOut.start().map(\.state) == [.needsAuthorization])
        #expect(await signedOut.tools.isEmpty)
        await signedOut.close()

        try stored(store)
        let signedIn = hub()
        #expect(await signedIn.start().map(\.state) == [.connected(tools: 1)])
        await signedIn.close()
    }
}
