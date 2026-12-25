import Foundation
@_spi(Benchmarks) import Penumbra

/// Who made a whole-buffer copy during a scenario.
final class CopyStacks: @unchecked Sendable {
    private let lock = NSLock()
    private var stacks: [[String]] = []

    func add(_ symbols: [String]) {
        lock.withLock { stacks.append(Array(symbols.dropFirst(2).prefix(25))) }
    }

    func dump() -> String {
        lock.withLock { stacks.map { $0.joined(separator: "\n") }.joined(separator: "\n---\n") }
    }
}

/// Who exported the text during a scenario, and how long after it began. The shared text is built in a task of
/// its own, so its `built` entry names no caller; the `sharedTextRequested` entry before it does.
final class ExportStacks: @unchecked Sendable {
    private let lock = NSLock()
    private let start = ContinuousClock.now
    private var entries: [String] = []

    func add(_ event: DocumentTextExportStatistics.Event, symbols: [String]) {
        let elapsed = ContinuousClock.now - start
        let frames = symbols.dropFirst(2).prefix(25).joined(separator: "\n")
        lock.withLock { entries.append("\(event) after \(elapsed)\n" + frames) }
    }

    func dump() -> String {
        lock.withLock { entries.joined(separator: "\n---\n") }
    }
}
