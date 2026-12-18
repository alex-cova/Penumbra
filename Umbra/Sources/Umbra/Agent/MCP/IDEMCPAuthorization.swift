import AgentKit
import AppKit
import AuthenticationServices
import CryptoKit
import SwiftUI

/// A remote server the user can sign in to, and where its credential is kept.
struct IDEMCPSignInTarget: Equatable, Sendable {
    var name: String
    var url: URL
    var headers: [String: String]
    /// Names the server's address from one origin (`IDEMCPStore.credentialKey`).
    var key: String
}

/// MCP credentials and client registrations as Keychain items.
struct IDEMCPOAuthKeychainStore: MCPOAuthStore {
    let keyStore: any IDEAgentKeyStore

    static func account(_ key: String) -> String { "mcp.oauth." + key }

    func load(_ key: String) -> Data? {
        guard let text = try? keyStore.load(account: Self.account(key)) else {
            return nil
        }
        return Data(text.utf8)
    }

    func save(_ data: Data, key: String) throws {
        try keyStore.save(String(bytes: data, encoding: .utf8) ?? "", account: Self.account(key))
    }

    func delete(_ key: String) { try? keyStore.delete(account: Self.account(key)) }
}

extension IDEMCPStore {
    /// A sign-in belongs to a server's address from one origin (`userScope` or a project), so another
    /// project that lists the same URL never uses it.
    nonisolated static func credentialKey(endpoint: URL, scope: String) -> String {
        SHA256.hash(data: Data((scope + "\n" + MCPOAuth.canonicalResource(endpoint)).utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// What can be signed in to: a remote server whose configuration does not set `Authorization`.
    nonisolated static func signInTarget(of config: MCPServerConfig, scope: String) -> IDEMCPSignInTarget? {
        guard case let .http(text, headers) = config.transport, let url = URL(string: text), MCPOAuth.isSecure(url),
              !headers.keys.contains(where: { $0.lowercased() == "authorization" })
        else { return nil }
        return IDEMCPSignInTarget(name: config.name, url: url, headers: headers, key: credentialKey(endpoint: url, scope: scope))
    }
}

/// The system's sign-in window. It takes the callback itself, so nothing listens on a port and no
/// URL type is registered for the app.
@MainActor
final class IDEMCPWebSignIn: NSObject, ASWebAuthenticationPresentationContextProviding {
    /// A private scheme in the app's own reverse-DNS name (RFC 8252).
    static var scheme: String { Bundle.main.bundleIdentifier ?? "com.umbra.editor" }
    static var redirectURI: String { "\(scheme):/mcp/oauth" }

    private let window: NSWindow
    private var session: ASWebAuthenticationSession?

    init(window: NSWindow) { self.window = window }

    func open(_ url: URL, scheme: String) async throws -> URL {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
                // The answer may arrive off the main thread.
                let session = ASWebAuthenticationSession(url: url, callback: .customScheme(scheme)) { @Sendable callback, error in
                    if let callback {
                        continuation.resume(returning: callback)
                    } else if let error = error as? ASWebAuthenticationSessionError, error.code == .canceledLogin {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        continuation.resume(throwing: MCPOAuthError.network(error?.localizedDescription ?? "the sign-in window closed"))
                    }
                }
                session.presentationContextProvider = self
                self.session = session
                if !session.start() {
                    // A session that does not start never calls its completion handler.
                    continuation.resume(throwing: MCPOAuthError.network("the sign-in window could not be opened"))
                }
            }
        } onCancel: {
            Task { @MainActor in self.session?.cancel() }
        }
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { window }
}

/// The transcript's line for a server that needs signing in, with the button that does it.
struct IDEAgentMCPSignInNotice: View {
    let entry: IDEAgentEntry
    let target: IDEMCPSignInTarget
    @Environment(IDEWorkspace.self) private var workspace
    @Environment(\.pinnedConversation) private var pinned

    private var agent: IDEAgentController { workspace.agent }

    var body: some View {
        VStack(alignment: .leading, spacing: IDEAppearance.Spacing.xs) {
            IDEAgentNoticeText(text: entry.text)
            Button("Sign In…") {
                let chat = agent.shown(pinned)
                Task { await chat.signInToMCP(target, entryID: entry.id) }
            }
            .controlSize(.small)
            .disabled(agent.mcp.signingIn.contains(target.key))
            .help("Sign in to \(target.url.host() ?? target.name) in a browser window")
        }
    }
}
