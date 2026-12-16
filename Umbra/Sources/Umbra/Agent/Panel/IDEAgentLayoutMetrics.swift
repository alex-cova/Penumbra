import SwiftUI

/// The distances the agent conversation shares in every placement (the docked panel, the expanded page and
/// AI mode), so the transcript, the banners and the composer line up and turns read as turns
/// (`docs/AGENT_CHAT_UX_PLAN.md`, phase 4). Starting values, tuned against the baseline pictures.
enum IDEAgentLayoutMetrics {
    /// The horizontal margin of the transcript, the banner and toast lanes and the message box.
    static let gutter: CGFloat = IDEAppearance.Spacing.md
    /// The widest the conversation gets in AI mode, on the expanded page and in Chat: long lines stay readable.
    static let readingColumn: CGFloat = 760
    /// Between rows that belong together: a message and the work it did, the calls of one group.
    static let groupSpacing: CGFloat = IDEAppearance.Spacing.sm
    /// Between one turn and the next (a turn starts with the user's message).
    static let turnSpacing: CGFloat = 20
    /// The narrowest the docked panel may be dragged to. Below this the message box's controls and a wide
    /// table no longer fit, and the transcript clips.
    static let dockMinWidth: Double = 300
}
