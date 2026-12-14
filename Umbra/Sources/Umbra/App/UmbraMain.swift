import Darwin
import Foundation

/// The program's entry point. Git runs `$GIT_ASKPASS` / `$SSH_ASKPASS` to ask for a password or a
/// passphrase, and Umbra is that program: when the environment says so, answer the prompt through
/// the running app (`IDEGitAskPassClient`) and exit, before any AppKit or SwiftUI state exists.
@main
enum UmbraMain {
    static func main() {
        if IDEGitAskPassClient.isAskPassInvocation() {
            let status = IDEGitAskPassClient.run(arguments: CommandLine.arguments) { text in
                FileHandle.standardOutput.write(Data(text.utf8))
            }
            exit(status)
        }
        #if DEBUG
        if IDERecoveryHarness.stepPath != nil {
            MainActor.assumeIsolated {
                IDERecoveryHarness.installIfRequested()
            }
        }
        if CommandLine.arguments.contains("--acp-ui-test") {
            MainActor.assumeIsolated {
                IDEACPUITestBootstrap.installIfRequested()
            }
        }
        #endif
        #if DEBUG || UMBRA_AUDIT_PROBE
        // `audit/intellij` drives the window from a script. Not in shipped builds; refuses to run
        // unless the profile is a disposable one (`IDEAuditProbe.isolationProblem`).
        if IDEAuditProbe.scriptPath != nil {
            MainActor.assumeIsolated {
                IDEAuditProbe.installIfRequested()
            }
        }
        #endif
        // Opening a folder parses these on a background queue. Tests leave the flags off and read
        // the model before `projectDidChange` returns.
        IDESwiftPMProjectSystem.readsOffTheMainThread = true
        IDEXcodeProjectSystem.readsOffTheMainThread = true
        IDENpmProjectSystem.readsOffTheMainThread = true
        IDELaunchSignposts.event("main")
        // Opt-in (`--stall-monitor`): logs main-thread stalls, e.g. after a project opens.
        IDEMainThreadStallMonitor.shared.startIfRequested()
        UmbraApp.main()
    }
}
