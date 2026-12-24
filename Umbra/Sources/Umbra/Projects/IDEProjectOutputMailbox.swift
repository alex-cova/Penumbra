import Foundation
import JavaIntelligence

/// Lines on their way from a process's reader to the main actor.
///
/// A runner that reports one line at a time would need a main-actor task, a console change and an
/// evaluation of the console view for each. The first line to arrive asks for a delivery; the ones that
/// follow before it runs go with it, in order.
final class IDEProjectOutputMailbox: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [GradleOutputLine] = []

    /// Adds a line. True when nothing was waiting, so the caller has to schedule a `takeAll()`.
    func add(_ line: GradleOutputLine) -> Bool {
        lock.withLock {
            waiting.append(line)
            return waiting.count == 1
        }
    }

    func takeAll() -> [GradleOutputLine] {
        lock.withLock {
            defer { waiting = [] }
            return waiting
        }
    }
}
