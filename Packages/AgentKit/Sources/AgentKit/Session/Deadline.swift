import Foundation
import os

/// A bounded wait for work the session does not control (a host callback, a process).
enum Deadline {
    /// Runs `body` on its own task, so the caller being cancelled does not cancel it, and returns
    /// `nil` once `seconds` have passed even if `body` ignores cancellation.
    static func run<T: Sendable>(_ seconds: TimeInterval, _ body: @escaping @Sendable () async -> T) async -> T? {
        await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
            let gate = ResumeOnce(continuation)
            gate.tasks = [
                Task.detached { gate.resume(await body()) },
                Task.detached {
                    try? await Task.sleep(for: .seconds(seconds))
                    gate.resume(nil)
                },
            ]
        }
    }
}

/// Resumes a continuation once, from whichever of two tasks gets there first, and cancels both.
private final class ResumeOnce<T: Sendable>: Sendable {
    private struct State {
        var continuation: CheckedContinuation<T?, Never>?
        var tasks: [Task<Void, Never>] = []
    }
    private let state: OSAllocatedUnfairLock<State>

    /// The tasks to cancel on the first resume; set after they start, so already-finished means
    /// they are cancelled at once.
    var tasks: [Task<Void, Never>] {
        get { state.withLock { $0.tasks } }
        set {
            let finished = state.withLock { state -> Bool in
                state.tasks = newValue
                return state.continuation == nil
            }
            if finished { newValue.forEach { $0.cancel() } }
        }
    }

    init(_ continuation: CheckedContinuation<T?, Never>) {
        state = OSAllocatedUnfairLock(initialState: State(continuation: continuation))
    }

    func resume(_ value: T?) {
        let (taken, toCancel) = state.withLock { state -> (CheckedContinuation<T?, Never>?, [Task<Void, Never>]) in
            defer { state.continuation = nil }
            return (state.continuation, state.tasks)
        }
        toCancel.forEach { $0.cancel() }
        taken?.resume(returning: value)
    }
}
