import EditorIntelligence
import Foundation

/// Rename with "search in comments and strings": after the semantic plan is made, every whole-word occurrence of the
/// old name inside a comment or a string literal that the plan does not already change is added as a text
/// occurrence. They are matches, not references, so each carries ``WorkspaceEditPlanEntry/isTextOccurrence`` (checked,
/// but the preview always opens) and a description saying where it was found.
extension JavaRenameProvider {
    public func rename(_ context: NavigationContext, to newName: String, options: RenameOptions) async throws -> RenamePlan {
        var plan = try await rename(context, to: newName)
        guard options.includesTextOccurrences, plan.blockingError == nil else { return plan }
        let source = JavaNavigationText.fullText(of: context.document)
        guard let (token, id) = await symbolTarget(for: context, source: source) else { return plan }
        // A local never leaves its file and is named in prose far too often to guess.
        if case .local = id { return plan }
        let oldName = Self.text(of: token, in: source)
        let environment = makeEnvironment(for: context)

        var files = Set(plan.entries.map { $0.url.standardizedFileURL })
        if let document = context.document.url?.standardizedFileURL { files.insert(document) }
        let scan = JavaTextScanCandidateSource(textProvider: openBuffer, extraFiles: Array(files))
        let searchRoots = roots.isEmpty ? Array(files) : roots
        files.formUnion(await scan.candidateFiles(containing: oldName, in: searchRoots))

        var covered: [String: [Range<Int>]] = [:]
        for entry in plan.entries {
            covered[entry.url.standardizedFileURL.path, default: []].append(entry.range.start.utf16Offset..<entry.range.end.utf16Offset)
        }
        var found: [RenamePlanEntry] = []
        for file in files.sorted(by: { $0.path < $1.path }) {
            if Task.isCancelled { break }
            guard let text = await readText(of: file, environment: environment), text.contains(oldName) else { continue }
            found += Self.textOccurrences(
                of: oldName, replacingWith: newName, in: text, url: file,
                covered: covered[file.path] ?? [], readOnly: isReadOnly(file)
            )
        }
        plan.entries = (plan.entries + found).sorted {
            $0.url.path != $1.url.path ? $0.url.path < $1.url.path : $0.range.start.utf16Offset < $1.range.start.utf16Offset
        }
        if !found.isEmpty {
            plan.warnings.append("\(found.count) text occurrence\(found.count == 1 ? "" : "s") in comments and strings: check them in the preview.")
        }
        return plan
    }

    /// Whole-word matches of `oldName` inside comments and string literals of `text`, skipping any that overlap a
    /// range (UTF-16) the plan already edits.
    static func textOccurrences(
        of oldName: String, replacingWith newName: String, in text: String, url: URL, covered: [Range<Int>], readOnly: Bool
    ) -> [RenamePlanEntry] {
        guard let tree = JavaSyntaxParser().parse(text),
              let word = try? NSRegularExpression(pattern: "(?<![\\p{L}\\p{N}_$])\(NSRegularExpression.escapedPattern(for: oldName))(?![\\p{L}\\p{N}_$])")
        else { return [] }
        var entries: [RenamePlanEntry] = []
        var stack = [tree.rootNode]
        while let node = stack.popLast() {
            let place: String
            switch node.type {
            case "line_comment", "block_comment": place = "comment"
            case "string_literal": place = "string"
            default:
                stack.append(contentsOf: node.children)
                continue
            }
            let nodeText = node.text
            let ns = nodeText as NSString
            let nodeStart = JavaNavigationText.utf16Offset(forByte: node.startByte, in: text)
            for match in word.matches(in: nodeText, range: NSRange(location: 0, length: ns.length)) {
                let start = nodeStart + match.range.location
                let range = start..<(start + match.range.length)
                if covered.contains(where: { $0.overlaps(range) }) { continue }
                let byteStart = JavaNavigationText.utf8ByteOffset(forUTF16Offset: start, in: text)
                let byteRange = byteStart..<(byteStart + oldName.utf8.count)
                let base = JavaRefactoringText.planEntry(
                    url: url, byteRange: byteRange, oldText: oldName, newText: newName, source: text,
                    description: "text in \(place)"
                )
                entries.append(RenamePlanEntry(
                    id: base.id, url: base.url, range: base.range, oldText: base.oldText, newText: base.newText,
                    lineText: base.lineText, description: base.description, isAmbiguous: false, isReadOnly: readOnly,
                    isTextOccurrence: true
                ))
            }
        }
        return entries
    }
}
