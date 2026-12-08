import Foundation

extension IDEWorkspace {
    /// File ▸ Clone from GitHub…. Works with no folder open.
    func browseGitHub() {
        let request = IDEGitHubBrowseRequest(model: IDEGitHubBrowseModel(accounts: .shared))
        gitStatus.sheets.present(.githubBrowse(request))
    }

    /// Hands over to the ordinary clone sheet. Git signs in the way it always has: no GitHub
    /// token goes to git.
    func cloneFromGitHub(_ remote: GitHubRemote, using cloneProtocol: GitHubCloneProtocol, userID: Int64) {
        GitHubAccountHints().remember(userID, for: remote)
        promptClone(url: cloneProtocol.url(for: remote))
    }
}
