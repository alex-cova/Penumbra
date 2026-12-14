import Penumbra
import TreeSitterTerraform
import TreeSitterTerraformQueries

public extension TreeSitterLanguage {
    static var terraform: TreeSitterLanguage {
        let highlightsQuery = TreeSitterLanguage.Query(contentsOf: TreeSitterTerraformQueries.Query.highlightsFileURL)
        return TreeSitterLanguage(tree_sitter_terraform(), highlightsQuery: highlightsQuery, lineCommentPrefix: "#", blockCommentDelimiters: .cStyle)
    }
}
