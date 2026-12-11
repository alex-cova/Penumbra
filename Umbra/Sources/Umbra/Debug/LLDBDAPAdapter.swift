import Foundation
import SubprocessKit

/// Finds `lldb-dap`: a user path first, then `xcrun --find lldb-dap`.
enum LLDBDAPAdapter {
    static func discover(userPath: String?) async -> String? {
        if let userPath, FileManager.default.isExecutableFile(atPath: userPath) {
            return userPath
        }
        return await xcrunFind("lldb-dap")
    }

    private static func xcrunFind(_ tool: String) async -> String? {
        var request = SubprocessRequest(executable: "/usr/bin/xcrun", arguments: ["--find", tool])
        request.stdoutCapture = .bounded(head: 2_048, tail: 0)
        request.stderrCapture = .discard
        request.timeout = .seconds(15)
        guard let result = try? await SubprocessRunner.run(request), result.exit.succeeded else {
            return nil
        }
        let path = result.stdout.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty, FileManager.default.isExecutableFile(atPath: path) else {
            return nil
        }
        return path
    }
}
