// swiftlint:disable file_length
import CryptoKit
import Foundation

// MCP authorization (2025-06-18): OAuth 2.1 with PKCE, protected-resource metadata (RFC 9728),
// authorization-server metadata (RFC 8414), dynamic client registration (RFC 7591), resource
// indicators (RFC 8707) and revocation (RFC 7009). The browser step and the storage are the host's.

/// Where `MCPHTTPTransport` gets a bearer token.
public protocol MCPAuthorizer: Sendable {
    /// The token to send, or `nil` to send none.
    func token() async -> String?
    /// The server refused `token`. Another one to try once, or `nil` when the user has to sign in.
    func rejected(token: String?) async -> String?
}

/// Where credentials are kept. The values are secrets: a host uses the Keychain.
public protocol MCPOAuthStore: Sendable {
    func load(_ key: String) -> Data?
    func save(_ data: Data, key: String) throws
    func delete(_ key: String)
}

public enum MCPOAuthError: Error, Equatable, LocalizedError {
    case insecureEndpoint(String)
    case discovery(String)
    case noRegistration(String)
    case denied(String)
    case invalidCallback(String)
    case token(String)
    case network(String)

    public var errorDescription: String? {
        switch self {
        case .insecureEndpoint(let url):
            "Signing in needs https, and “\(url)” is not."
        case .discovery(let detail):
            "Could not work out how to sign in: \(detail)"
        case .noRegistration(let host):
            "\(host) does not let apps register themselves, which Umbra needs to sign in."
        case .denied(let detail):
            "The sign-in was refused: \(detail)"
        case .invalidCallback(let detail):
            "The sign-in answer could not be used: \(detail)"
        case .token(let detail):
            "The server did not give a token: \(detail)"
        case .network(let detail):
            "Could not reach the sign-in server: \(detail)"
        }
    }
}

/// What a sign-in left behind.
public struct MCPOAuthCredential: Codable, Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    public var accessToken: String
    public var refreshToken: String?
    public var expiresAt: Date?
    public var clientID: String
    public var clientSecret: String?
    /// The client authenticates with a `Basic` header rather than in the body.
    public var usesBasicAuth: Bool
    public var issuer: String
    public var tokenEndpoint: URL
    public var revocationEndpoint: URL?
    public var scope: String?
    /// The canonical URL of the MCP server the tokens are for.
    public var resource: String

    public var description: String { "MCP credential" }
    public var debugDescription: String { description }

    /// Adds the client's own identification to a token or revocation request.
    func identifying(_ fields: [String: String]) -> (fields: [String: String], basic: (id: String, secret: String)?) {
        var fields = fields
        fields["client_id"] = clientID
        guard let clientSecret else {
            return (fields, nil)
        }
        if usesBasicAuth {
            return (fields, (clientID, clientSecret))
        }
        fields["client_secret"] = clientSecret
        return (fields, nil)
    }

    public static func load(from store: any MCPOAuthStore, key: String) -> Self? {
        store.load(key).flatMap { try? JSONDecoder().decode(Self.self, from: $0) }
    }

    func save(to store: any MCPOAuthStore, key: String) throws {
        try store.save(try JSONEncoder().encode(self), key: key)
    }
}

public enum MCPOAuth {
    /// The server's URL as tokens are asked for it: no fragment, default port or bare slash.
    public static func canonicalResource(_ url: URL) -> String {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: true) else {
            return url.absoluteString
        }
        parts.scheme = parts.scheme?.lowercased()
        parts.host = parts.host?.lowercased()
        parts.fragment = nil
        if (parts.scheme == "https" && parts.port == 443) || (parts.scheme == "http" && parts.port == 80) { parts.port = nil }
        if parts.path == "/" { parts.path = "" }
        return parts.string ?? url.absoluteString
    }

    /// Tokens and codes travel only over https, or to this Mac.
    public static func isSecure(_ url: URL) -> Bool {
        switch url.scheme?.lowercased() {
        case "https":
            url.host?.isEmpty == false
        case "http":
            ["localhost", "127.0.0.1", "::1", "[::1]"].contains(url.host?.lowercased() ?? "")
        default:
            false
        }
    }

    static func origin(of url: URL) -> URL? {
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: true)
        parts?.path = ""
        parts?.query = nil
        parts?.fragment = nil
        parts?.user = nil
        parts?.password = nil
        return parts?.url
    }

    /// `expires_in`, which servers send as a number or as text.
    static func expiry(_ value: JSONValue?) -> Date? {
        let seconds: Double? = switch value {
        case .int(let number):
            Double(number)
        case .double(let number):
            number
        case .string(let text):
            Double(text)
        default:
            nil
        }
        return seconds.map { Date().addingTimeInterval($0) }
    }

    /// The `resource_metadata` URL of a `WWW-Authenticate: Bearer …` header, and its `scope`.
    static func challenge(_ header: String?) -> (resourceMetadata: String?, scope: String?) {
        guard let header else {
            return (nil, nil)
        }
        func value(_ name: String) -> String? {
            guard let regex = try? NSRegularExpression(pattern: "(?:^|[\\s,])\(name)\\s*=\\s*(?:\"([^\"]*)\"|([^\\s,]+))", options: .caseInsensitive)
            else { return nil }
            let text = header as NSString
            guard let match = regex.firstMatch(in: header, range: NSRange(location: 0, length: text.length)) else {
                return nil
            }
            for group in 1...2 where match.range(at: group).location != NSNotFound { return text.substring(with: match.range(at: group)) }
            return nil
        }
        return (value("resource_metadata"), value("scope"))
    }

    static func randomToken() -> String {
        var generator = SystemRandomNumberGenerator()
        return base64URL(Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) }))
    }

    static func challengeS256(_ verifier: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// The session every discovery and token request uses: no cookies, and no redirect is followed,
    /// so a code or a refresh token only ever reaches the address it was meant for.
    public static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 20
        return URLSession(configuration: configuration, delegate: MCPNoRedirects(), delegateQueue: nil)
    }()
}

private struct MCPOAuthReply: Sendable {
    var status: Int
    var headers: [String: String]
    var body: Data
}

/// The few HTTP calls OAuth needs, with bounded bodies.
struct MCPOAuthHTTP: Sendable {
    static let maxBodyBytes = 1_024 * 1_024
    let session: URLSession

    fileprivate func send(_ request: URLRequest) async throws -> MCPOAuthReply {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw MCPOAuthError.network(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse, data.count <= Self.maxBodyBytes else {
            throw MCPOAuthError.network("the answer was not usable HTTP")
        }
        var headers: [String: String] = [:]
        for (name, value) in http.allHeaderFields {
            if let name = name as? String, let value = value as? String { headers[name.lowercased()] = value }
        }
        return MCPOAuthReply(status: http.statusCode, headers: headers, body: data)
    }

    /// A JSON object at `url`, or `nil` when there is none there.
    func json(_ url: URL) async throws -> JSONValue? {
        guard MCPOAuth.isSecure(url) else { throw MCPOAuthError.insecureEndpoint(url.absoluteString) }
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let reply = try await send(request)
        guard reply.status == 200, let value = try? JSONValue(parsing: String(bytes: reply.body, encoding: .utf8) ?? ""),
              value.objectValue != nil
        else { return nil }
        return value
    }

    func form(_ url: URL, fields: [String: String], basic: (id: String, secret: String)? = nil) async throws -> (status: Int, json: JSONValue?) {
        guard MCPOAuth.isSecure(url) else { throw MCPOAuthError.insecureEndpoint(url.absoluteString) }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let basic {
            let value = Data("\(Self.encode(basic.id)):\(Self.encode(basic.secret))".utf8).base64EncodedString()
            request.setValue("Basic \(value)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = Data(fields.sorted { $0.key < $1.key }.map { "\(Self.encode($0.key))=\(Self.encode($0.value))" }
            .joined(separator: "&").utf8)
        let reply = try await send(request)
        return (reply.status, try? JSONValue(parsing: String(bytes: reply.body, encoding: .utf8) ?? ""))
    }

    private static func encode(_ text: String) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return text.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    }
}

/// One sign-in to one MCP server, started by the user.
public struct MCPOAuthFlow: Sendable {
    /// Opens the authorization page and returns the callback URL it redirected to.
    public typealias Browser = @Sendable (_ authorize: URL, _ callbackScheme: String) async throws -> URL

    private struct Server {
        var issuer: String
        var authorization: URL
        var token: URL
        var registration: URL?
        var revocation: URL?
        var scopes: [String]
    }

    private struct Client: Codable {
        var id: String
        var secret: String?
        var usesBasic: Bool
    }

    private let endpoint: URL
    private let headers: [String: String]
    private let redirectURI: String
    private let clientName: String
    private let store: any MCPOAuthStore
    private let http: MCPOAuthHTTP

    public init(
        endpoint: URL, headers: [String: String] = [:], redirectURI: String, clientName: String = "Umbra",
        store: any MCPOAuthStore, session: URLSession = MCPOAuth.session
    ) {
        self.endpoint = endpoint
        self.headers = headers
        self.redirectURI = redirectURI
        self.clientName = clientName
        self.store = store
        self.http = MCPOAuthHTTP(session: session)
    }

    /// Runs the authorization-code flow and saves the credential under `credentialKey`.
    @discardableResult
    public func signIn(credentialKey: String, browser: Browser) async throws -> MCPOAuthCredential {
        guard MCPOAuth.isSecure(endpoint) else { throw MCPOAuthError.insecureEndpoint(endpoint.absoluteString) }
        guard let scheme = URL(string: redirectURI)?.scheme else { throw MCPOAuthError.invalidCallback("no redirect scheme") }
        let challenge = try await probe()
        let (server, scopes) = try await discover(challenge: challenge)
        let registrationKey = "client|\(server.issuer)|\(redirectURI)"
        let known = store.load(registrationKey).flatMap { try? JSONDecoder().decode(Client.self, from: $0) }
        let client: Client
        if let known {
            client = known
        } else {
            client = try await register(at: server)
            try store.save(try JSONEncoder().encode(client), key: registrationKey)
        }

        let verifier = MCPOAuth.randomToken(), state = MCPOAuth.randomToken()
        let resource = MCPOAuth.canonicalResource(endpoint)
        let scope = challenge.scope ?? (scopes.isEmpty ? nil : scopes.joined(separator: " "))
        let authorize = try authorizeURL(server: server, clientID: client.id, verifier: verifier, state: state, scope: scope)

        let callback: URL
        do {
            callback = try await browser(authorize, scheme)
        } catch {
            // A server that forgot this app says so only in the browser: register again next time.
            if known != nil { store.delete(registrationKey) }
            throw error
        }
        let code = try Self.code(in: callback, redirectURI: redirectURI, state: state, issuer: server.issuer)

        var fields = [
            "grant_type": "authorization_code", "code": code, "redirect_uri": redirectURI, "client_id": client.id,
            "code_verifier": verifier, "resource": resource
        ]
        if let secret = client.secret, !client.usesBasic { fields["client_secret"] = secret }
        let reply = try await http.form(
            server.token, fields: fields, basic: client.usesBasic ? client.secret.map { (client.id, $0) } : nil)
        guard (200..<300).contains(reply.status), let access = reply.json?["access_token"]?.stringValue, !access.isEmpty else {
            if reply.json?["error"]?.stringValue == "invalid_client" { store.delete(registrationKey) }
            throw MCPOAuthError.token(reply.json?["error_description"]?.stringValue ?? reply.json?["error"]?.stringValue ?? "status \(reply.status)")
        }
        let credential = MCPOAuthCredential(
            accessToken: access, refreshToken: reply.json?["refresh_token"]?.stringValue,
            expiresAt: MCPOAuth.expiry(reply.json?["expires_in"]),
            clientID: client.id, clientSecret: client.secret, usesBasicAuth: client.usesBasic, issuer: server.issuer, tokenEndpoint: server.token,
            revocationEndpoint: server.revocation, scope: reply.json?["scope"]?.stringValue ?? scope, resource: resource)
        try credential.save(to: store, key: credentialKey)
        return credential
    }

    static func code(in callback: URL, redirectURI: String, state: String, issuer: String) throws -> String {
        guard let parts = URLComponents(url: callback, resolvingAgainstBaseURL: true),
              let expected = URLComponents(string: redirectURI),
              parts.scheme?.lowercased() == expected.scheme?.lowercased(), parts.path == expected.path
        else { throw MCPOAuthError.invalidCallback("it is not the address Umbra asked for") }
        func value(_ name: String) -> String? { parts.queryItems?.first { $0.name == name }?.value }
        guard value("state") == state else { throw MCPOAuthError.invalidCallback("it belongs to another request") }
        if let from = value("iss"), from != issuer { throw MCPOAuthError.invalidCallback("it came from another server") }
        if let error = value("error") { throw MCPOAuthError.denied(value("error_description") ?? error) }
        guard let code = value("code"), !code.isEmpty else { throw MCPOAuthError.invalidCallback("it has no code") }
        return code
    }

    /// Asks the server without a token, to read what its refusal points at.
    private func probe() async throws -> (resourceMetadata: String?, scope: String?) {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        let body: JSONValue = ["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": [
            "protocolVersion": .string(MCPClient.supportedVersions[0]), "capabilities": [:],
            "clientInfo": ["name": .string(clientName), "version": "1.0"]
        ]]
        request.httpBody = Data(try body.serialized().utf8)
        let reply = try await http.send(request)
        return MCPOAuth.challenge(reply.headers["www-authenticate"])
    }

    /// The authorization server for the endpoint, and the scopes to ask for.
    private func discover(challenge: (resourceMetadata: String?, scope: String?)) async throws -> (Server, [String]) {
        guard let origin = MCPOAuth.origin(of: endpoint) else { throw MCPOAuthError.discovery("the server's address is not usable") }
        let path = endpoint.path == "/" ? "" : endpoint.path
        var candidates: [URL] = []
        if let named = challenge.resourceMetadata.flatMap({ URL(string: $0) }) { candidates.append(named) }
        if !path.isEmpty { candidates.append(origin.appendingPathComponent(".well-known/oauth-protected-resource" + path)) }
        candidates.append(origin.appendingPathComponent(".well-known/oauth-protected-resource"))

        for candidate in candidates {
            guard let metadata = try await http.json(candidate) else { continue }
            // RFC 9728: the document must be about this server, or a token could be asked for another.
            if let resource = metadata["resource"]?.stringValue, !covers(resource) {
                throw MCPOAuthError.discovery("its metadata describes \(resource), not \(endpoint.absoluteString)")
            }
            guard let issuer = metadata["authorization_servers"]?.arrayValue?.first?.stringValue, let url = URL(string: issuer) else { continue }
            guard let server = try await authorizationServer(issuer: url) else {
                throw MCPOAuthError.discovery("\(issuer) publishes no authorization server metadata")
            }
            let scopes = metadata["scopes_supported"]?.arrayValue?.compactMap(\.stringValue) ?? server.scopes
            return (server, scopes)
        }

        // A 2025-03-26 server is its own authorization server, with metadata or at fixed paths.
        if let server = try await authorizationServer(issuer: origin) {
            return (server, server.scopes)
        }
        return (Server(
            issuer: origin.absoluteString, authorization: origin.appendingPathComponent("authorize"),
            token: origin.appendingPathComponent("token"), registration: origin.appendingPathComponent("register"),
            revocation: nil, scopes: []), [])
    }

    private func covers(_ resource: String) -> Bool {
        guard let url = URL(string: resource), let theirs = MCPOAuth.origin(of: url), let ours = MCPOAuth.origin(of: endpoint),
              MCPOAuth.canonicalResource(theirs) == MCPOAuth.canonicalResource(ours)
        else { return false }
        let path = url.path == "/" ? "" : url.path
        return path.isEmpty || endpoint.path == path || endpoint.path.hasPrefix(path + "/")
    }

    private func authorizationServer(issuer: URL) async throws -> Server? {
        guard MCPOAuth.isSecure(issuer) else { throw MCPOAuthError.insecureEndpoint(issuer.absoluteString) }
        guard let origin = MCPOAuth.origin(of: issuer) else {
            return nil
        }
        var path = issuer.path
        while path.hasSuffix("/") { path.removeLast() }
        var candidates = [
            origin.appendingPathComponent(".well-known/oauth-authorization-server" + path),
            origin.appendingPathComponent(".well-known/openid-configuration" + path)
        ]
        if !path.isEmpty { candidates.append(issuer.appendingPathComponent(".well-known/openid-configuration")) }
        for candidate in candidates {
            guard let metadata = try await http.json(candidate) else { continue }
            func address(_ key: String) -> URL? { metadata[key]?.stringValue.flatMap { URL(string: $0) } }
            guard let claimed = metadata["issuer"]?.stringValue, Self.trimmed(claimed) == Self.trimmed(issuer.absoluteString) else {
                throw MCPOAuthError.discovery("\(candidate.absoluteString) names another issuer")
            }
            guard let authorization = address("authorization_endpoint"), let token = address("token_endpoint") else {
                throw MCPOAuthError.discovery("\(claimed) names no sign-in addresses")
            }
            for url in [authorization, token, address("registration_endpoint"), address("revocation_endpoint")].compactMap({ $0 })
            where !MCPOAuth.isSecure(url) {
                throw MCPOAuthError.insecureEndpoint(url.absoluteString)
            }
            if let methods = metadata["code_challenge_methods_supported"]?.arrayValue?.compactMap(\.stringValue), !methods.contains("S256") {
                throw MCPOAuthError.discovery("\(claimed) does not support PKCE with SHA-256")
            }
            return Server(
                issuer: claimed, authorization: authorization, token: token, registration: address("registration_endpoint"),
                revocation: address("revocation_endpoint"), scopes: metadata["scopes_supported"]?.arrayValue?.compactMap(\.stringValue) ?? [])
        }
        return nil
    }

    private static func trimmed(_ text: String) -> String {
        var text = text
        while text.hasSuffix("/") { text.removeLast() }
        return text
    }

    private func register(at server: Server) async throws -> Client {
        let host = URL(string: server.issuer)?.host ?? server.issuer
        guard let registration = server.registration else { throw MCPOAuthError.noRegistration(host) }
        guard MCPOAuth.isSecure(registration) else { throw MCPOAuthError.insecureEndpoint(registration.absoluteString) }
        var request = URLRequest(url: registration)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let body: JSONValue = [
            "client_name": .string(clientName), "redirect_uris": [.string(redirectURI)], "token_endpoint_auth_method": "none",
            "grant_types": ["authorization_code", "refresh_token"], "response_types": ["code"]
        ]
        request.httpBody = Data(try body.serialized().utf8)
        let reply = try await http.send(request)
        let json = try? JSONValue(parsing: String(bytes: reply.body, encoding: .utf8) ?? "")
        guard (200..<300).contains(reply.status), let id = json?["client_id"]?.stringValue, !id.isEmpty else {
            if reply.status == 404 || reply.status == 405 { throw MCPOAuthError.noRegistration(host) }
            throw MCPOAuthError.denied(json?["error_description"]?.stringValue ?? "registration failed with status \(reply.status)")
        }
        let secret = json?["client_secret"]?.stringValue
        return Client(id: id, secret: secret, usesBasic: secret != nil && json?["token_endpoint_auth_method"]?.stringValue == "client_secret_basic")
    }
}

extension MCPOAuthFlow {
    private func authorizeURL(server: Server, clientID: String, verifier: String, state: String, scope: String?) throws -> URL {
        guard var parts = URLComponents(url: server.authorization, resolvingAgainstBaseURL: true) else {
            throw MCPOAuthError.discovery("the authorization address is not usable")
        }
        let resource = MCPOAuth.canonicalResource(endpoint)
        var items = parts.queryItems ?? []
        items += [
            URLQueryItem(name: "response_type", value: "code"), URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI), URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: MCPOAuth.challengeS256(verifier)),
            URLQueryItem(name: "code_challenge_method", value: "S256"), URLQueryItem(name: "resource", value: resource)
        ]
        if let scope { items.append(URLQueryItem(name: "scope", value: scope)) }
        parts.queryItems = items
        guard let authorize = parts.url else { throw MCPOAuthError.discovery("the authorization address is not usable") }
        return authorize
    }
}

/// Hands the stored token to the transport, refreshes it, and signs out. It never opens a browser.
/// A host shares one per credential, so two windows do not refresh the same token at once.
public actor MCPOAuthAuthorizer: MCPAuthorizer {
    /// A token this close to expiry is refreshed before it is sent.
    static let expiryMargin: TimeInterval = 60

    private let store: any MCPOAuthStore
    private let key: String
    private let resource: String
    private let http: MCPOAuthHTTP
    private var refreshing: Task<String?, Never>?

    public init(store: any MCPOAuthStore, key: String, endpoint: URL, session: URLSession = MCPOAuth.session) {
        self.store = store
        self.key = key
        self.resource = MCPOAuth.canonicalResource(endpoint)
        self.http = MCPOAuthHTTP(session: session)
    }

    /// The credential, when there is one for this very server.
    private var credential: MCPOAuthCredential? {
        guard let found = MCPOAuthCredential.load(from: store, key: key), found.resource == resource else {
            return nil
        }
        return found
    }

    public func token() async -> String? {
        guard let credential else {
            return nil
        }
        if let expiresAt = credential.expiresAt, expiresAt.timeIntervalSinceNow < Self.expiryMargin, credential.refreshToken != nil {
            return await refresh() ?? credential.accessToken
        }
        return credential.accessToken
    }

    public func rejected(token: String?) async -> String? {
        guard let credential else {
            return nil
        }
        // Another request already got a new one, or the user signed in since.
        if credential.accessToken != token {
            return credential.accessToken
        }
        return await refresh()
    }

    private func refresh() async -> String? {
        if let refreshing {
            return await refreshing.value
        }
        let task = Task { await performRefresh() }
        refreshing = task
        let token = await task.value
        refreshing = nil
        return token
    }

    private func performRefresh() async -> String? {
        guard var credential, let refreshToken = credential.refreshToken else {
            return nil
        }
        let request = credential.identifying(["grant_type": "refresh_token", "refresh_token": refreshToken, "resource": resource])
        guard let reply = try? await http.form(credential.tokenEndpoint, fields: request.fields, basic: request.basic) else {
            return nil
        }
        // Signed out, or signed in again, while the server was answering: that decision stands.
        guard self.credential?.refreshToken == refreshToken else {
            return nil
        }
        guard (200..<300).contains(reply.status), let access = reply.json?["access_token"]?.stringValue, !access.isEmpty else {
            // Spent for good: forget it, so the next attempt does not try again.
            if reply.json?["error"]?.stringValue == "invalid_grant" {
                credential.refreshToken = nil
                credential.expiresAt = nil
                try? credential.save(to: store, key: key)
            }
            return nil
        }
        credential.accessToken = access
        credential.refreshToken = reply.json?["refresh_token"]?.stringValue ?? refreshToken
        credential.expiresAt = MCPOAuth.expiry(reply.json?["expires_in"])
        try? credential.save(to: store, key: key)
        return access
    }

    /// Forgets the credential, then asks the server to revoke it (best effort).
    public func signOut() async {
        _ = await refreshing?.value
        let old = credential
        store.delete(key)
        guard let old, let revocation = old.revocationEndpoint else {
            return
        }
        for (token, hint) in [(old.refreshToken, "refresh_token"), (old.accessToken, "access_token")] {
            guard let token else { continue }
            let request = old.identifying(["token": token, "token_type_hint": hint])
            _ = try? await http.form(revocation, fields: request.fields, basic: request.basic)
        }
    }
}
