import Foundation
import JavaIntelligence

/// A configuration the repository ships (`.umbra/runConfigurations`) brings its own VM options, environment and
/// JDK, any of which can run another program. It launches only in a folder trusted to run them.
extension IDEJavaRunProvider {
    static func untrustedMessage(_ configuration: JavaRunConfiguration) -> String {
        "“\(configuration.displayName)” is stored in this project, which isn't trusted, so it wasn't run."
    }

    func needsRunTrust(_ configuration: JavaRunConfiguration) -> Bool {
        guard configuration.storeAsProjectFile, let host, let root = host.projectRootURL else {
            return false
        }
        return !host.isRunTrusted(root)
    }

    /// `true` when `configuration` may launch, asking for the folder's trust when it needs it.
    func confirmRunTrust(_ configuration: JavaRunConfiguration) async -> Bool {
        guard needsRunTrust(configuration), let host, let root = host.projectRootURL else {
            return true
        }
        return await host.confirmRunTrust(for: root)
    }

    /// Runs `proceed` once the folder is trusted, and reports why not otherwise.
    func withRunTrust(_ configuration: JavaRunConfiguration, then proceed: @escaping @MainActor () -> Void) {
        Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            guard await self.confirmRunTrust(configuration) else {
                self.host?.reportRunProblem(Self.untrustedMessage(configuration))
                return
            }
            proceed()
        }
    }
}
