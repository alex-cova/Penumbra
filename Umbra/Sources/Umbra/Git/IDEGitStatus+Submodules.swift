import Foundation
import GitIntelligence

/// Submodule status, initialization, synchronization and update.
extension IDEGitStatusModel {
    func loadSubmodules() {
        guard let rootURL else { return }
        Task { [weak self] in
            guard let self, let repo = try? await IDEGitSupport.repository(for: rootURL, existing: self.repository) else { return }
            let list = (try? await repo.submodules()) ?? []
            guard self.rootURL == rootURL, list != self.submodules else { return }
            self.submodules = list
        }
    }

    /// Copies the URLs from `.gitmodules` into the local config; nothing is downloaded.
    func initializeSubmodules(_ paths: [String] = []) {
        runGitAction({ repo in
            try await repo.submoduleInit(paths: paths)
            return paths.isEmpty ? "Initialized submodules" : "Initialized \(paths.count) \(paths.count == 1 ? "submodule" : "submodules")"
        }, onSuccess: { [weak self] in self?.loadSubmodules() })
    }

    /// Checks each out at the commit this repository records, cloning the ones not cloned yet. This
    /// reaches the network and may ask for credentials.
    func updateSubmodules(_ paths: [String] = []) {
        afterSaving(before: "updating submodules") { [self] in
            runGitAction({ repo in
                try await repo.submoduleUpdate(paths: paths)
                return paths.isEmpty ? "Updated submodules" : "Updated \(paths.count) \(paths.count == 1 ? "submodule" : "submodules")"
            }, network: true, credentials: true, activity: "Updating submodules…", onSuccess: { [weak self] in
                self?.loadSubmodules()
                self?.onWorkingTreeChanged?()
            })
        }
    }

    /// Copies each URL in `.gitmodules` into the submodule's own config.
    func syncSubmodules(_ paths: [String] = []) {
        runGitAction({ repo in
            try await repo.submoduleSync(paths: paths)
            return "Synchronized submodule URLs"
        }, onSuccess: { [weak self] in self?.loadSubmodules() })
    }
}

/// Words for a submodule row. Pure.
enum IDEGitSubmodulePresentation {
    static func stateText(_ module: GitSubmodule) -> String {
        switch module.state {
        case .uninitialized: "Not cloned"
        case .upToDate: module.describe.map { "At the recorded commit (\($0))" } ?? "At the recorded commit"
        case .modified: "Checked out at a different commit than this repository records"
        case .conflicted: "Has merge conflicts"
        }
    }

    /// What the primary action does for this state, or nil when there is nothing to do.
    static func actionTitle(_ module: GitSubmodule) -> String? {
        switch module.state {
        case .uninitialized: "Initialize and Update"
        case .modified: "Update"
        case .upToDate, .conflicted: nil
        }
    }

    static func summary(_ modules: [GitSubmodule]) -> String {
        guard !modules.isEmpty else { return "No submodules" }
        let behind = modules.filter { $0.state == .uninitialized || $0.state == .modified }.count
        return behind == 0 ? "\(modules.count) \(modules.count == 1 ? "submodule" : "submodules"), all at the recorded commit"
            : "\(behind) of \(modules.count) need an update"
    }
}
