import Penumbra
import TreeSitterPHP
import TreeSitterPHPQueries

public extension TreeSitterLanguage {
    static var php: TreeSitterLanguage {
        let highlightsQuery = TreeSitterLanguage.Query(contentsOf: TreeSitterPHPQueries.Query.highlightsFileURL)
        return TreeSitterLanguage(tree_sitter_php(), highlightsQuery: highlightsQuery, lineCommentPrefix: "//", blockCommentDelimiters: .cStyle)
    }
}
