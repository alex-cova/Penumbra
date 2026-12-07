import Foundation

/// Why a GitHub read or action failed, in terms a person can act on.
enum GitHubFailure: Equatable, Sendable {
    case cancelled
    case offline
    case sessionExpired
    case keychain
    case installationRequired(owner: String)
    case repositoryNotSelected(GitHubInstallation)
    /// A private repository without access and a missing one look the same.
    case notFoundOrHidden
    case insufficientPermission
    case rateLimited(until: Date?)
    case conflict
    case invalidInput
    case busy
    case serverFailure

    init(_ error: Error) {
        switch error {
        case is CancellationError: self = .cancelled
        case GitHubAuthorizationError.reauthorizationRequired, GitHubAccountError.signedOut,
             GitHubTransportError.httpStatus(401), GitHubTransportError.invalidCredential:
            self = .sessionExpired
        case is GitHubCredentialError: self = .keychain
        case GitHubTransportError.connectionFailed: self = .offline
        case GitHubTransportError.httpStatus(403): self = .insufficientPermission
        case GitHubTransportError.httpStatus(404): self = .notFoundOrHidden
        case GitHubTransportError.httpStatus(409): self = .conflict
        case GitHubTransportError.httpStatus(422), GitHubTransportError.invalidRequest: self = .invalidInput
        case GitHubTransportError.httpStatus(429): self = .rateLimited(until: nil)
        case GitHubTransportError.rateLimited(let until): self = .rateLimited(until: until)
        case GitHubTransportError.busy: self = .busy
        default: self = .serverFailure
        }
    }
}

/// What the person can do next about a failure.
enum GitHubRecovery: Equatable {
    case openSettings
    case installApp
    case configureInstallation(URL)
    case retry
    case none
}

extension GitHubFailure {
    var message: String {
        switch self {
        case .cancelled: "The request was cancelled."
        case .offline: "Umbra couldn’t reach GitHub. Check your connection and try again."
        case .sessionExpired: "Sign in again in GitHub settings."
        case .keychain: "Umbra couldn’t access your GitHub account in Keychain."
        case .installationRequired(let owner): "Umbra’s GitHub App isn’t installed for \(owner), or you need to request it."
        case .repositoryNotSelected: "The GitHub App installation doesn’t include this repository."
        case .notFoundOrHidden: "The repository wasn’t found, or this account can’t see it."
        case .insufficientPermission: "This account or the GitHub App doesn’t have permission for that."
        case .rateLimited(let until):
            if let until { "GitHub is limiting requests. Try again after \(until.formatted(date: .omitted, time: .shortened))." }
            else { "GitHub is limiting requests. Try again later." }
        case .conflict: "That conflicts with what is already on GitHub."
        case .invalidInput: "GitHub rejected the request."
        case .busy: "Too many GitHub requests are waiting. Try again in a moment."
        case .serverFailure: "GitHub couldn’t complete the request. Try again."
        }
    }

    var recovery: GitHubRecovery {
        switch self {
        case .sessionExpired, .keychain, .insufficientPermission: .openSettings
        case .installationRequired: .installApp
        case .repositoryNotSelected(let installation):
            installation.settingsURL.map(GitHubRecovery.configureInstallation) ?? .openSettings
        case .offline, .notFoundOrHidden, .rateLimited, .busy, .serverFailure: .retry
        case .cancelled, .conflict, .invalidInput: .none
        }
    }
}
