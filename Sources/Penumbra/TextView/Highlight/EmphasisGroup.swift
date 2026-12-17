import Foundation

/// Known emphasis group identifiers used by built-in editor features.
public enum EmphasisGroup {
    public static let brackets = "penumbra.bracketPairs"
    public static let find = "penumbra.find"
    public static let diagnostics = "penumbra.diagnostics"
    public static let occurrences = "penumbra.occurrences"
    /// Cmd-hover underline for a symbol that can be navigated to.
    public static let navigation = "penumbra.navigation"
    /// The code an in-place refactoring (rename, extract) is about to change.
    public static let refactoring = "penumbra.refactoring"
    /// The text a predicted next edit would replace (see `EditPredictionController`).
    public static let editPrediction = "penumbra.editPrediction"
    /// The selection inline assist is rewriting, then the code it wrote.
    public static let inlineAssist = "penumbra.inlineAssist"
}
