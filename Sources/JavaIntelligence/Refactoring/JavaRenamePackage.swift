import EditorIntelligence
import Foundation

/// Rename Package: renames a package and its subpackages, moves every `.java` file under the new
/// package directory, rewrites their `package` declarations, and updates imports and qualified
/// references to the package across the project. String literals and comments are left alone.
enum JavaRenamePackage {
    static let title = "Rename Package"

    private struct PackageDeclaration {
        let name: String
        let range: Range<Int>
        let text: String
    }

    private static func packageDeclaration(in tree: JavaSyntaxTree) -> PackageDeclaration? {
        guard let node = tree.rootNode.namedChildren.first(where: { $0.type == "package_declaration" }) else {
            return nil
        }
        let name = node.text
            .replacingOccurrences(of: #"^\s*package\s+"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s*;\s*$"#, with: "", options: .regularExpression)
            .filter { !$0.isWhitespace }
        guard !name.isEmpty else { return nil }
        return PackageDeclaration(name: name, range: node.byteRange, text: node.text)
    }

    static func packageName(of source: String) -> String? {
        guard let tree = JavaSyntaxParser().parse(source) else { return nil }
        return packageDeclaration(in: tree)?.name
    }

    static func isAvailable(source: String) -> Bool {
        packageName(of: source) != nil
    }

    static func plan(
        source: String, url: URL, targetPackage rawTarget: String, index: JavaIndex,
        environment: JavaReferenceEnvironment, isReadOnly: @Sendable (URL) -> Bool
    ) async -> WorkspaceEditPlan {
        guard let tree = JavaSyntaxParser().parse(source), let ownDeclaration = packageDeclaration(in: tree) else {
            return blocked("The file has no package declaration to rename.")
        }
        let oldPackage = ownDeclaration.name
        let newPackage = rawTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        if let problem = RenameTarget.validatePackageName(newPackage) { return blocked(problem) }
        if newPackage.isEmpty { return blocked("Enter a new package name.") }
        if newPackage == oldPackage { return blocked("The package is already named \(oldPackage).") }
        let root = JavaMoveClass.sourceRoot(of: url, packageName: oldPackage).standardizedFileURL

        // Every project source in this package or a subpackage moves.
        var movedURLs = Set<URL>([url.standardizedFileURL])
        for stub in await index.projectClassStubs() {
            guard case .source(let fileURL, _) = stub.origin else { continue }
            if stub.packageName == oldPackage || stub.packageName.hasPrefix(oldPackage + ".") {
                movedURLs.insert(fileURL.standardizedFileURL)
            }
        }
        let oldDirectory = root.appendingPathComponent(oldPackage.replacingOccurrences(of: ".", with: "/"), isDirectory: true)
        if let walker = FileManager.default.enumerator(
            at: oldDirectory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) {
            while let file = walker.nextObject() as? URL {
                if file.pathExtension == "java" { movedURLs.insert(file.standardizedFileURL) }
            }
        }

        var moved: [(url: URL, text: String, tree: JavaSyntaxTree, declaration: PackageDeclaration, newURL: URL, newPackage: String)] = []
        var destinations = Set<String>()
        for file in movedURLs.sorted(by: { $0.path < $1.path }) {
            if isReadOnly(file) { return blocked("\(file.lastPathComponent) is generated code and cannot be moved.") }
            let text: String
            if file == url.standardizedFileURL {
                text = source
            } else if let loaded = await environment.text(of: file) {
                text = loaded
            } else {
                continue
            }
            guard let fileTree = JavaSyntaxParser().parse(text), let declaration = packageDeclaration(in: fileTree) else { continue }
            guard declaration.name == oldPackage || declaration.name.hasPrefix(oldPackage + ".") else { continue }
            let suffix = declaration.name == oldPackage ? "" : String(declaration.name.dropFirst(oldPackage.count))
            let newName = newPackage + suffix
            let fileRoot = JavaMoveClass.sourceRoot(of: file, packageName: declaration.name)
            let targetURL = fileRoot
                .appendingPathComponent(newName.replacingOccurrences(of: ".", with: "/"), isDirectory: true)
                .appendingPathComponent(file.lastPathComponent)
            if FileManager.default.fileExists(atPath: targetURL.path) {
                return blocked("\(targetURL.lastPathComponent) already exists at \(newName).")
            }
            if !destinations.insert(targetURL.standardizedFileURL.path).inserted {
                return blocked("Two files would be moved to \(targetURL.lastPathComponent).")
            }
            moved.append((file, text, fileTree, declaration, targetURL.standardizedFileURL, newName))
        }
        guard !moved.isEmpty else { return blocked("No source files were found in \(oldPackage).") }

        var plan = WorkspaceEditPlan(title: title)
        var seen = Set<String>()
        func append(_ entry: WorkspaceEditPlanEntry) {
            guard seen.insert("\(entry.url.path):\(entry.range.start.utf16Offset):\(entry.range.end.utf16Offset):\(entry.newText)").inserted else { return }
            plan.entries.append(entry)
        }

        for file in moved {
            plan.fileRenames.append((from: file.url, to: file.newURL))
            append(JavaRefactoringText.planEntry(
                url: file.url, byteRange: file.declaration.range, oldText: file.declaration.text,
                newText: "package \(file.newPackage);", source: file.text, description: "Rename package to \(file.newPackage)"
            ))
        }

        // Update imports and qualified references across project sources (including the moved files).
        var referenceURLs = Set(moved.map(\.url))
        for stub in await index.projectClassStubs() {
            if case .source(let fileURL, _) = stub.origin { referenceURLs.insert(fileURL.standardizedFileURL) }
        }
        let movedTexts = Dictionary(moved.map { ($0.url, ($0.text, $0.tree)) }, uniquingKeysWith: { first, _ in first })
        for file in referenceURLs.sorted(by: { $0.path < $1.path }) {
            let text: String
            var fileTree: JavaSyntaxTree?
            if let known = movedTexts[file] {
                text = known.0
                fileTree = known.1
            } else {
                guard let loaded = await environment.text(of: file), loaded.contains(oldPackage) else { continue }
                text = loaded
                fileTree = JavaSyntaxParser().parse(text)
            }
            guard text.contains(oldPackage) else { continue }
            if isReadOnly(file) {
                plan.warnings.append("\(file.lastPathComponent) is generated and still names \(oldPackage).")
                continue
            }
            let skip = fileTree.flatMap(packageDeclaration)?.range
            for range in occurrences(of: oldPackage, in: text, skipping: skip.map { [$0] } ?? []) {
                let rest = text.utf8.count
                guard range.upperBound <= rest else { continue }
                let bytes = Array(text.utf8)
                let oldText = String(decoding: bytes[range], as: UTF8.self)
                append(JavaRefactoringText.planEntry(
                    url: file, byteRange: range, oldText: oldText, newText: newPackage,
                    source: text, description: "Update reference to \(oldPackage)"
                ))
            }
        }

        plan.entries.sort {
            $0.url.path != $1.url.path ? $0.url.path < $1.url.path : $0.range.start.utf16Offset < $1.range.start.utf16Offset
        }
        return plan
    }

    /// Byte ranges of `packageName` followed by `.` outside strings, characters, comments and
    /// `skipping` ranges, and not preceded by an identifier character or `.`.
    static func occurrences(of packageName: String, in source: String, skipping: [Range<Int>] = []) -> [Range<Int>] {
        let bytes = Array(source.utf8)
        let target = Array(packageName.utf8)
        guard !target.isEmpty, bytes.count >= target.count else { return [] }
        func isIdent(_ byte: UInt8) -> Bool {
            (byte >= 48 && byte <= 57) || (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122) || byte == 95 || byte == 36 || byte >= 128
        }
        var result: [Range<Int>] = []
        var index = 0
        while index < bytes.count {
            if skipping.contains(where: { $0.contains(index) }) {
                if let containing = skipping.first(where: { $0.contains(index) }) {
                    index = containing.upperBound
                    continue
                }
            }
            let byte = bytes[index]
            // Skip comments, strings, chars and text blocks.
            if byte == UInt8(ascii: "/") {
                if index + 1 < bytes.count, bytes[index + 1] == UInt8(ascii: "/") {
                    index += 2
                    while index < bytes.count, bytes[index] != 10 { index += 1 }
                    continue
                }
                if index + 1 < bytes.count, bytes[index + 1] == UInt8(ascii: "*") {
                    index += 2
                    while index + 1 < bytes.count, !(bytes[index] == UInt8(ascii: "*") && bytes[index + 1] == UInt8(ascii: "/")) { index += 1 }
                    index = min(bytes.count, index + 2)
                    continue
                }
            }
            if byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "'") {
                let quote = byte
                let triple = quote == UInt8(ascii: "\"") && index + 2 < bytes.count
                    && bytes[index + 1] == quote && bytes[index + 2] == quote
                if triple {
                    index += 3
                    while index + 2 < bytes.count {
                        if bytes[index] == UInt8(ascii: "\\") { index += 2; continue }
                        if bytes[index] == quote, bytes[index + 1] == quote, bytes[index + 2] == quote {
                            index += 3
                            break
                        }
                        index += 1
                    }
                } else {
                    index += 1
                    while index < bytes.count {
                        if bytes[index] == UInt8(ascii: "\\") { index += 2; continue }
                        if bytes[index] == quote { index += 1; break }
                        if bytes[index] == 10 { break }
                        index += 1
                    }
                }
                continue
            }
            if byte == target[0], index + target.count < bytes.count,
               bytes[index..<(index + target.count)].elementsEqual(target),
               bytes[index + target.count] == UInt8(ascii: "."),
               index == 0 || (!isIdent(bytes[index - 1]) && bytes[index - 1] != UInt8(ascii: ".")) {
                let range = index..<(index + target.count)
                if !skipping.contains(where: { $0.overlaps(range) }) {
                    result.append(range)
                    index += target.count
                    continue
                }
            }
            index += 1
        }
        return result
    }

    private static func blocked(_ message: String) -> WorkspaceEditPlan {
        WorkspaceEditPlan(blockingError: message, title: title)
    }
}
