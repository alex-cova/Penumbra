import Foundation

/// What the strip above the message box says about the run, decided in one place. Before this the decision bar,
/// the retry banner, the status line, the lingering banner and the toast each looked at the chat on their own, so
/// two of them could show at once and nothing said which mattered. Pure: built from plain values, so every
/// combination is a test (`IDEAgentRunPresentationTests`).
///
/// It is built from values the composer may read without following the transcript: while a run streams, the
/// transcript's entries change on every flush, so the entry-based inputs are only filled in when no run is going.
struct IDEAgentRunPresentation: Equatable {
    struct Inputs: Equatable {
        /// The card the run waits on (approval, question, plan), if any.
        var pendingDecision: IDEAgentEntry?
        /// Whether that card is on screen; the strip only stands in for one the user cannot see.
        var isPendingCardVisible = true
        var retry: IDEAgentRetryState?
        var isRunning = false
        /// The transcript's last entry. Only given when no run is going.
        var finalEntry: IDEAgentEntry?
        /// The last run was ended with Stop. Only given when no run is going.
        var endedByStop = false
        /// Files the last turn changed, from its changes card. Only given when no run is going.
        var changedFilesInLastTurn = 0
        /// What the run is doing, from `IDEAgentActivityText` (or the provider's own status).
        var status: String?
        var lingeringCount = 0
        var isStoppingSubagents = false
        var queueCount = 0
    }

    /// The one thing the strip shows, in priority order.
    enum Lane: Equatable {
        /// An approval, question or plan whose card has scrolled out of view.
        case decision(IDEAgentEntry)
        /// A request that failed and waits to be sent again.
        case retry(IDEAgentRetryState)
        /// The run ended with an error: the text, and what can be done about it.
        case failed(entryID: UUID, text: String, canRetry: Bool, canResume: Bool)
        /// The run is working; the line says on what.
        case working(String)
        /// The reply ended but helpers it started have not.
        case lingering(count: Int, isStopping: Bool)
        /// Stopped with changes already made.
        case stopped(changedFiles: Int)
        case absent
    }

    /// Which lane, without its details: what a change of lane is detected by.
    enum Kind: Equatable {
        case decision(UUID)
        case retry
        case failed(UUID)
        case working
        case lingering
        case stopped
        case absent
    }

    var lane: Lane
    var queueCount: Int
    /// A toast waits while the user has to decide something: it would sit over the question and time out unseen.
    var allowsToast: Bool

    var kind: Kind {
        switch lane {
        case .decision(let entry):
            .decision(entry.id)
        case .retry:
            .retry
        case .failed(let id, _, _, _):
            .failed(id)
        case .working:
            .working
        case .lingering:
            .lingering
        case .stopped:
            .stopped
        case .absent:
            .absent
        }
    }

    /// What VoiceOver is told when the lane changes to this one. Nil for a lane that is not news (progress is
    /// never announced: it would talk over the user all the way through a run).
    var announcement: String? {
        switch lane {
        case .decision(let entry):
            if let request = entry.approval {
                return "The agent asks to \(request.title)"
            }
            if entry.question != nil || entry.elicitation != nil {
                return "The agent is asking a question"
            }
            if entry.plan != nil {
                return "A plan is waiting for your approval"
            }
            return "The agent is waiting for you"
        case .retry(let state):
            return state.title
        case .failed(_, let text, _, _):
            return "The run failed. \(Self.firstLine(text))"
        case let .lingering(count, isStopping):
            return isStopping ? "Stopping subagents" : count == 1 ? "1 subagent is still working" : "\(count) subagents are still working"
        case .stopped:
            return "Stopped. Changes already made are kept."
        case .working, .absent:
            return nil
        }
    }

    static func make(_ inputs: Inputs) -> Self {
        Self(
            lane: lane(for: inputs), queueCount: inputs.queueCount, allowsToast: inputs.pendingDecision == nil)
    }

    private static func lane(for inputs: Inputs) -> Lane {
        if let entry = inputs.pendingDecision {
            // The card is the answer when it can be seen; the strip is for when it cannot. The run is waiting for
            // the user then, not working, so no progress line either.
            return inputs.isPendingCardVisible ? .absent : .decision(entry)
        }
        if let retry = inputs.retry {
            return .retry(retry)
        }
        if inputs.isRunning {
            if let status = inputs.status, !status.isEmpty {
                return .working(status)
            }
            return .working("Working…")
        }
        if let entry = inputs.finalEntry, entry.kind == .error {
            return .failed(entryID: entry.id, text: entry.text, canRetry: entry.canRetry, canResume: entry.canResume)
        }
        if inputs.lingeringCount > 0 {
            return .lingering(count: inputs.lingeringCount, isStopping: inputs.isStoppingSubagents)
        }
        if inputs.endedByStop, inputs.changedFilesInLastTurn > 0, inputs.finalEntry?.kind != .user {
            return .stopped(changedFiles: inputs.changedFilesInLastTurn)
        }
        return .absent
    }

    private static func firstLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
    }
}
