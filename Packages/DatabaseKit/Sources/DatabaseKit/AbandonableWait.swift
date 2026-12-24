import DatabaseCore
import NIOConcurrencyHelpers

/// Waits for driver work that may never finish: the drivers ignore task cancellation, and a peer
/// that vanished without closing its socket (a dropped tunnel, a laptop that changed networks)
/// never answers. `abandon` ends the wait; the work itself is left to end with its connection.
final class AbandonableWait: Sendable {
    private struct State {
        var error: (any Error)?
        var stop: (@Sendable (any Error) -> Void)?
    }

    private let state = NIOLockedValueBox(State())

    func value<T: Sendable>(of work: Task<T, any Error>) async throws -> T {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, any Error>) in
                let pending = NIOLockedValueBox<CheckedContinuation<T, any Error>?>(continuation)
                let finish: @Sendable (Result<T, any Error>) -> Void = { result in
                    let waiting = pending.withLockedValue { value in
                        defer { value = nil }
                        return value
                    }
                    waiting?.resume(with: result)
                }
                let abandoned = state.withLockedValue { state in
                    state.stop = { finish(.failure($0)) }
                    return state.error
                }
                if let abandoned { finish(.failure(abandoned)) }
                Task { finish(await work.result) }
            }
        } onCancel: {
            work.cancel()
        }
    }

    func abandon(_ error: any Error) {
        let stop = state.withLockedValue { state in
            if state.error == nil { state.error = error }
            return state.stop
        }
        stop?(error)
    }

    /// Runs `body`, giving up after `limit`. What it produces after that goes to `discard`.
    static func run<T: Sendable>(
        limit: Duration, _ body: @escaping @Sendable () async throws -> T,
        discard: @escaping @Sendable (T) async -> Void = { _ in }
    ) async throws -> T {
        let work = Task { try await body() }
        let wait = AbandonableWait()
        let timer = Task {
            try await Task.sleep(for: limit)
            wait.abandon(DatabaseError.connectionTimedOut(Double(limit.components.seconds)))
        }
        defer { timer.cancel() }
        do {
            return try await wait.value(of: work)
        } catch {
            // Harmless when `work` is what failed: it has no value to discard.
            Task { if let late = try? await work.value { await discard(late) } }
            throw error
        }
    }
}
