import Foundation

public enum AgentState: Sendable, Equatable {
    case idle
    case streaming
    case runningTools([String])
    /// A command is waiting for the user's decision.
    case awaitingApproval(callID: String)
    /// `ask_user` is waiting for the user's answer.
    case awaitingAnswer(callID: String)
    /// `exit_plan_mode` is waiting for the user to approve the plan or ask for changes.
    case awaitingPlanApproval(callID: String)
}

/// Why a run ended. Every ending leaves the session valid, so the next message continues it.
public enum RunEnding: Sendable, Equatable {
    case completed
    /// The model hit its output limit; the UI offers Continue.
    case lengthLimit
    case contentFiltered
    /// The model degenerated (an endless repeat, or it wrote the user's next turn) and the client cut it off.
    case degenerateOutput
    /// Paused, not failed: the UI offers Continue.
    case iterationCap
    /// Paused because the run spent its token, time or cost budget. The UI offers Continue.
    case budget
    case stopped
    /// The same call a fourth time.
    case repeatedCall(String)
    case failed(String)
}

public enum ContinuationReason: Sendable, Equatable {
    case outputLimit
    case interrupted
}

/// A child session an external agent announced (ACP `subagent_update`). Its own events arrive as
/// `.subagent(id:event:)` with this `id`, a grandchild's too: parentage is in `parentID`.
public struct SubagentSessionStatus: Sendable, Equatable, Identifiable {
    public enum Activity: Sendable, Equatable {
        case running
        case requiresAction
        case idle(stopReason: String?, error: String?)
        case unknown
        case other(String)
    }

    public var id: String
    /// The session that announced it: the run's own session or another child.
    public var parentID: String
    public var title: String?
    public var description: String?
    /// Nil when nothing current confirms it (never reported, cleared, or only replayed).
    public var activity: Activity?
    /// Whether the agent currently allows cancelling this child.
    public var canCancel: Bool
    public var cwd: String?
    public var additionalDirectories: [String]
    /// The first parent tool call whose content pointed at this child. Display only.
    public var linkedCallID: String?
    /// The latest message another session sent it, capped.
    public var lastMessage: String?
    /// Paths the child wrote through the client, or reported editing in a call that completed. Capped.
    public var changedFiles: [String]
    /// False for a child known only from replayed history, or after the connection dropped.
    public var isLive: Bool

    public init(
        id: String, parentID: String, title: String? = nil, description: String? = nil, activity: Activity? = nil,
        canCancel: Bool = false, cwd: String? = nil, additionalDirectories: [String] = [], linkedCallID: String? = nil,
        lastMessage: String? = nil, changedFiles: [String] = [], isLive: Bool = false
    ) {
        self.id = id
        self.parentID = parentID
        self.title = title
        self.description = description
        self.activity = activity
        self.canCancel = canCancel
        self.cwd = cwd
        self.additionalDirectories = additionalDirectories
        self.linkedCallID = linkedCallID
        self.lastMessage = lastMessage
        self.changedFiles = changedFiles
        self.isLive = isLive
    }
}

public enum AgentEvent: Sendable, Equatable {
    /// First event of a run. Its checkpoints, if it changes files, are filed under this id.
    case runStarted(RunID)
    case stateChanged(AgentState)
    case textDelta(String)
    case reasoningDelta(String)
    /// The turn is being resent after a transient failure: drop the streamed text and calls of this turn.
    case turnRestarted
    /// Follows `.turnRestarted`: the provider failed with something worth retrying and the request is
    /// sent again after `delay` seconds. `attempt` counts the tries, from 1. A host shows the wait.
    case retryScheduled(attempt: Int, delay: TimeInterval)
    /// What the provider says is left of its rate limit. A host keeps the latest to explain a wait.
    case rateLimit(RateLimitStatus)
    /// The finished assistant text of a turn, once.
    case assistantMessage(String)
    case toolCallStarted(id: String, name: String)
    case toolCallArguments(id: String, name: String, arguments: String)
    case toolCallFinished(id: String, name: String, output: ToolOutput)
    /// Live output of a running tool, for the transcript only.
    case toolCallOutput(id: String, chunk: String)
    /// A bounded terminal buffer replaces its previous snapshot, including after truncation.
    case toolCallOutputSnapshot(id: String, text: String)
    /// The run is paused until `AgentSession.resolveApproval` is called for this call.
    case approvalRequested(ApprovalRequest)
    /// The run is paused until `AgentSession.answerQuestion` is called for this call.
    case questionAsked(UserQuestion)
    /// The model submitted a plan; the run is paused until `AgentSession.resolvePlan` is called for this call.
    case planProposed(callID: String, plan: String)
    /// The model wrote a tool call that could not be read; it has been told and will try again.
    case unreadableToolCall(detail: String)
    /// The model changed its checklist.
    case todosUpdated([TodoItem])
    case usage(TokenUsage)
    /// The same tokens tagged with the model id that produced them, so a host can split a mixed
    /// run (main vs helper model) for per-model accounting. Always follows its `.usage`.
    case usageDetailed(model: String, usage: TokenUsage)
    /// The conversation was shortened to fit the window. The host's transcript is unaffected.
    case compacted(CompactionReport)
    /// The last response was cut short (the output limit, or a dropped connection after output began)
    /// and the loop is asking the model to carry on. `attempt` counts the consecutive tries, from 1.
    case continuing(reason: ContinuationReason, attempt: Int)
    /// A model turn and the outputs of all its tool calls are in the history: no call is left open, so
    /// a host can save `items` as they stand, and a run cut short here can be resumed. Emitted after
    /// each step that ran tools (a run ending is announced by `.runEnded`).
    case stepFinished(items: [ConversationItem])
    /// The Stop gate's check ran. `passed` is false when it blocked the ending or the cap ended it.
    case stopGateChecked(passed: Bool, summary: String)
    /// An event from a child subagent session, for progress UI. The parent's own run still ends
    /// with exactly one top-level `.runEnded`.
    indirect case subagent(id: String, event: AgentEvent)
    /// An external agent announced a child session or changed what it says about one.
    case subagentSession(SubagentSessionStatus)
    /// A subagent started with `background` finished. Its report is on its way to the model as a note
    /// at the next turn boundary; `summary` is for the transcript.
    case subagentFinished(sessionID: String, agent: String, description: String, summary: String, ending: RunEnding)
    case runEnded(RunEnding)
}
