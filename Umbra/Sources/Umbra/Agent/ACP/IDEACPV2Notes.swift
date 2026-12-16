import Foundation

/// What Umbra tells the user about ACP v2 (Preview) (`docs/ACP_V2_EVALUATION.md`).
enum IDEACPV2Notes {
    static let settingHelp = "Ask this agent for ACP v2, which is still a Preview. An agent that only speaks v1 keeps working as before."

    static let settingCaption = """
        Preview. With v2 the agent edits files and runs commands itself: Umbra no longer reads unsaved editor text \
        for it, no “files changed” card or Revert Run for its edits, and its commands are not in the commands drawer. \
        An agent that only speaks v1 is used as before.
        """

    /// Posted once per chat, when the agent really answered v2.
    static func negotiated(agent: String) -> String {
        "\(agent) is using ACP v2 (preview). It edits files and runs commands itself, so unsaved editor text, "
            + "Revert Run for its edits and Umbra's commands drawer do not apply to it."
    }

    /// Posted once per chat, when the row asks for v2 and the agent answered v1.
    static func fellBack(agent: String) -> String {
        "\(agent) did not offer ACP v2, so this chat uses v1 as usual."
    }
}
