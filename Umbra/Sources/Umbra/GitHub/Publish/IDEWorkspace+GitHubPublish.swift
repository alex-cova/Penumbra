import Foundation

extension IDEWorkspace {
    /// Publish to GitHub…, from the GitHub sidebar and the palette.
    func publishToGitHub() {
        guard let repository = gitStatus.repository else { return promptCreateRepository() }
        gitStatus.registerAskPass(active: true)
        let model = IDEGitHubPublishModel(
            accounts: .shared, workspace: IDEGitHubPublishWorkspace(status: gitStatus),
            folderName: repository.root.lastPathComponent
        )
        gitStatus.sheets.present(.githubPublish(IDEGitHubPublishRequest(model: model)))
    }
}
