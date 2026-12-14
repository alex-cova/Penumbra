import Penumbra
import TreeSitterLua
import TreeSitterLuaQueries

public extension TreeSitterLanguage {
    static var lua: TreeSitterLanguage {
        let highlightsQuery = TreeSitterLanguage.Query(contentsOf: TreeSitterLuaQueries.Query.highlightsFileURL)
        return TreeSitterLanguage(tree_sitter_lua(), highlightsQuery: highlightsQuery, lineCommentPrefix: "--")
    }
}
