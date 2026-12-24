import Foundation
import Observation

/// What the chrome around a console needs to know about it: whether there is output, when the run started and
/// ended, and whether a log on disk backs it.
///
/// `IDEProjectSystem.console` changes with every batch of build output, and a view that reads any part of it is
/// evaluated again each time. The menu bar (Show Output), the tab strip, the bottom panel and the console's
/// buttons only ask these questions, whose answers change a few times per run, so they read this instead. The
/// console view, which draws the lines, reads `console`.
@MainActor
@Observable
final class IDEProjectConsoleStatus {
    private(set) var hasOutput = false
    private(set) var startedAt: Date?
    private(set) var finishedAt: Date?
    private(set) var hasSessionLog = false

    init() {}

    init(following log: IDEProjectConsoleLog) {
        follow(log)
    }

    /// Takes over the log's state, writing only what differs: a write is what evaluates the readers again.
    func follow(_ log: IDEProjectConsoleLog) {
        let hasOutput = !log.lines.isEmpty
        if self.hasOutput != hasOutput { self.hasOutput = hasOutput }
        if startedAt != log.startedAt { startedAt = log.startedAt }
        if finishedAt != log.finishedAt { finishedAt = log.finishedAt }
        let hasSessionLog = log.sessionLog != nil
        if self.hasSessionLog != hasSessionLog { self.hasSessionLog = hasSessionLog }
    }
}
