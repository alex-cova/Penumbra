import Foundation
import SubprocessKit

enum JavaDebugProcessError: Error, Sendable {
    case adapterNotFound
    case launchFailed(String)
    case disconnected
}

extension JavaDebugProcessError: LocalizedError {
    /// Without it the panel shows "The operation couldn't be completed. (…error 0.)".
    var errorDescription: String? {
        switch self {
        case .adapterNotFound: "Umbra's Java debugger is missing from the app. Reinstall Umbra to restore it."
        case .launchFailed(let message): message
        case .disconnected: "The debug adapter disconnected."
        }
    }
}

/// A running adapter: write requests through `handle`, read its stdout from `output`, which ends
/// when the process does.
struct JavaDebugAdapterProcess: Sendable {
    let handle: SubprocessHandle
    let output: AsyncStream<Data>
}

/// Spawns the JDI debug adapter.
struct JavaDebugProcessLauncher: Sendable {
    func adapterJarURL() -> URL? {
        let bundled = Bundle.main.url(forResource: "java-debug-adapter", withExtension: "jar")
        if let bundled, FileManager.default.fileExists(atPath: bundled.path) { return bundled }
        let dev = IDEDevelopmentPaths.sourceRoot.appendingPathComponent("Tools/JavaDebugAdapter/build/java-debug-adapter.jar")
        return FileManager.default.fileExists(atPath: dev.path) ? dev : nil
    }

    func startAdapter(javaHome: URL) throws -> JavaDebugAdapterProcess {
        guard let jar = adapterJarURL() else { throw JavaDebugProcessError.adapterNotFound }
        return try Self.start(executable: javaHome.appendingPathComponent("bin/java").path, arguments: ["-jar", jar.path])
    }

    /// Starts any program that speaks the adapter's line protocol; tests start a shell script.
    static func start(executable: String, arguments: [String]) throws -> JavaDebugAdapterProcess {
        var request = SubprocessRequest(executable: executable, arguments: arguments)
        request.standardInput = .interactive
        request.stdoutCapture = .discard
        request.stderrCapture = .discard
        let (stream, continuation) = AsyncStream<Data>.makeStream()
        let handle: SubprocessHandle
        do {
            handle = try SubprocessRunner.start(request) { data, source in
                if source == .stdout { continuation.yield(data) }
            }
        } catch {
            continuation.finish()
            throw JavaDebugProcessError.launchFailed(error.localizedDescription)
        }
        Task {
            _ = await handle.result
            continuation.finish()
        }
        return JavaDebugAdapterProcess(handle: handle, output: stream)
    }
}
