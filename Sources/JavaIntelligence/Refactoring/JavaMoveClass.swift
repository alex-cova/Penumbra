import EditorIntelligence
import Foundation

/// Moves a top-level type to another package, and optionally to another source root (another Gradle module):
/// updates the `package` declaration, qualified references across the project, and renames/moves the `.java` file.
/// A move to another module warns about every user, and every import of the moved file, that can no longer see
/// the other side.
enum JavaMoveClass {
    static let title = "Move Class"

    // MARK: - Availability

    static func isAvailable(
        source: String, caretOffset: Int, url: URL, environment: JavaReferenceEnvironment, index: JavaIndex
    ) async -> Bool {
        await resolveTopLevelType(
            source: source, caretOffset: caretOffset, url: url, environment: environment, index: index
        ) != nil
    }

    /// The source roots the type could move to, the one it is in marked; empty when the project is not a Gradle
    /// build with at least two of them (there is nothing to choose then).
    static func targetRoots(
        source: String, caretOffset: Int, url: URL, environment: JavaReferenceEnvironment, index: JavaIndex
    ) async -> [JavaMoveTargetRoot] {
        guard let model = environment.gradleModel,
              let resolved = await resolveTopLevelType(
                source: source, caretOffset: caretOffset, url: url, environment: environment, index: index
              ) else { return [] }
        let current = sourceRoot(of: resolved.declaringURL, packageName: resolved.stub.packageName).standardizedFileURL.path
        var roots: [JavaMoveTargetRoot] = []
        var seen = Set<String>()
        for subproject in model.subprojects {
            for sourceSet in subproject.sourceSets {
                for directory in sourceSet.sourceDirs {
                    let path = directory.standardizedFileURL.path
                    guard seen.insert(path).inserted else { continue }
                    let module = subproject.path == ":" ? "root" : subproject.path
                    roots.append(JavaMoveTargetRoot(label: "\(module) \(sourceSet.name)", path: path, isCurrent: path == current))
                }
            }
        }
        return roots.count >= 2 ? roots.sorted { $0.label < $1.label } : []
    }

    // MARK: - Plan

    static func plan(
        source: String, caretOffset: Int, url: URL, targetPackage: String, targetRoot: URL? = nil,
        index: JavaIndex, candidates: any JavaUsageCandidateSource, roots: [URL],
        environment: JavaReferenceEnvironment, isReadOnly: @Sendable (URL) -> Bool
    ) async -> WorkspaceEditPlan {
        if let problem = RenameTarget.validatePackageName(targetPackage) {
            return blocked(problem)
        }
        guard let resolved = await resolveTopLevelType(
            source: source, caretOffset: caretOffset, url: url, environment: environment, index: index
        ) else {
            return blocked("Place the caret on a top-level class, interface, enum, record, or annotation.")
        }

        let stub = resolved.stub
        let oldPackage = stub.packageName
        let normalizedTarget = normalizePackage(targetPackage)
        let declaringURL = resolved.declaringURL
        let currentRoot = sourceRoot(of: declaringURL, packageName: oldPackage).standardizedFileURL
        let newRoot = targetRoot?.standardizedFileURL ?? currentRoot
        let changesRoot = newRoot.path != currentRoot.path
        if changesRoot, let model = environment.gradleModel,
           !model.subprojects.contains(where: { $0.sourceSets.contains { $0.sourceDirs.contains { $0.standardizedFileURL.path == newRoot.path } } }) {
            return blocked("\(newRoot.lastPathComponent) is not a source root of the project.")
        }
        if normalizedTarget == oldPackage && !changesRoot {
            return blocked("\(stub.simpleName) is already in \(packageDescription(normalizedTarget)).")
        }

        let oldQualified = stub.qualifiedName
        let newQualified = normalizedTarget.isEmpty ? stub.simpleName : "\(normalizedTarget).\(stub.simpleName)"

        if isReadOnly(declaringURL) {
            return blocked("\(stub.simpleName) is declared in generated code and cannot be moved.")
        }

        let newURL = targetFileURL(root: newRoot, targetPackage: normalizedTarget, simpleName: stub.simpleName)
        if FileManager.default.fileExists(atPath: newURL.path) {
            return blocked("\(newURL.lastPathComponent) already exists at the destination.")
        }
        if newQualified != oldQualified, await index.classStub(qualifiedName: newQualified) != nil {
            return blocked("A type named \(stub.simpleName) already exists in \(packageDescription(normalizedTarget)).")
        }

        var plan = WorkspaceEditPlan(title: title)
        let id = JavaSymbolID.type(qualifiedName: oldQualified)
        let searchRoots = roots.isEmpty ? [declaringURL.deletingLastPathComponent()] : roots
        guard let declaringText = await environment.text(of: declaringURL) else {
            return blocked("Could not read \(declaringURL.lastPathComponent).")
        }

        // Same package under another root: the file moves, nothing it says or that says it changes.
        let rewritesReferences = newQualified != oldQualified
        if rewritesReferences {
            guard let packageEntry = packageDeclarationEntry(in: declaringText, url: declaringURL, newPackage: normalizedTarget) else {
                return blocked("Could not find a package declaration to update in \(declaringURL.lastPathComponent).")
            }
            plan.entries.append(packageEntry)
        }

        var usages = await JavaUsageSearch.collect(
            id, candidates: candidates, roots: searchRoots, environment: environment, includeDeclarations: true
        )
        var seenFiles = Set(usages.map { $0.url.standardizedFileURL.path })
        var extra = [declaringURL]
        if url.standardizedFileURL != declaringURL { extra.append(url.standardizedFileURL) }
        for file in extra where seenFiles.insert(file.path).inserted {
            guard let text = await environment.text(of: file) else { continue }
            usages += await JavaFileUsageResolver.usages(of: id, source: text, url: file, environment: environment)
        }

        var seen = Set<String>()
        func append(_ entry: WorkspaceEditPlanEntry) {
            let key = "\(entry.url.path):\(entry.range.start.utf16Offset):\(entry.oldText)"
            guard seen.insert(key).inserted else { return }
            plan.entries.append(entry)
        }

        if rewritesReferences {
            guard let check = JavaMovePackageCheck(
                environment: environment, candidates: candidates, roots: searchRoots, moved: stub,
                declaringURL: declaringURL, declaringText: declaringText, newPackage: normalizedTarget
            ) else { return blocked("Could not read \(declaringURL.lastPathComponent).") }
            do {
                let needed = try await check.importsForMovedFile()
                try await check.checkUsers(usages)
                plan.entries += importEntries(needed, to: declaringURL, text: declaringText, readOnly: false)
                for file in try await check.usersNeedingImport(usages) {
                    guard let text = await environment.text(of: file) else { continue }
                    plan.entries += importEntries([newQualified], to: file, text: text, readOnly: isReadOnly(file))
                }
            } catch let refusal as JavaMovePackageCheck.Refusal {
                return blocked(refusal.reason)
            } catch {
                return blocked("Could not analyze \(stub.simpleName).")
            }
        }

        for usage in usages where rewritesReferences {
            guard usage.kind != .declaration || usage.url.standardizedFileURL == declaringURL else { continue }
            guard let text = await environment.text(of: usage.url) else { continue }
            if let entry = referenceEntry(
                usage: usage, source: text, url: usage.url,
                oldQualifiedName: oldQualified, newQualifiedName: newQualified, readOnly: isReadOnly(usage.url)
            ) {
                append(entry)
            }
        }

        var fileSet = Set(await candidates.candidateFiles(containing: stub.simpleName, in: searchRoots).map(\.standardizedFileURL))
        fileSet.insert(declaringURL)
        for file in fileSet.sorted(by: { $0.path < $1.path }) where rewritesReferences {
            guard let text = await environment.text(of: file), text.contains(stub.simpleName) else { continue }
            for usage in JavaRenameProvider.importUsages(qualifiedName: oldQualified, in: text, url: file) {
                if let entry = importEntry(
                    usage: usage, source: text, url: file,
                    oldQualifiedName: oldQualified, newQualifiedName: newQualified,
                    readOnly: isReadOnly(file)
                ) {
                    append(entry)
                }
            }
            for usage in moveJavadocUsages(
                stub: stub, oldQualifiedName: oldQualified, in: text, url: file
            ) {
                if let entry = referenceEntry(
                    usage: usage, source: text, url: file,
                    oldQualifiedName: oldQualified, newQualifiedName: newQualified, readOnly: isReadOnly(file)
                ) {
                    append(entry)
                }
            }
        }

        if changesRoot, let model = environment.gradleModel {
            plan.warnings += await visibilityWarnings(
                model: model, simpleName: stub.simpleName, source: declaringText, newURL: newURL, declaringURL: declaringURL,
                usageFiles: Set(usages.map { $0.url.standardizedFileURL }), index: index
            )
        }

        plan.entries.sort {
            $0.url.path != $1.url.path ? $0.url.path < $1.url.path : $0.range.start.utf16Offset < $1.range.start.utf16Offset
        }
        plan.fileRenames = [(from: declaringURL, to: newURL)]
        if plan.entries.contains(where: \.isReadOnly) {
            plan.warnings.append("Some usages are in generated files and will not be changed.")
        }
        return plan
    }

    // MARK: - Visibility across modules

    private typealias SourceSetMatch = (subproject: JavaGradleProjectModel.Subproject, sourceSet: JavaGradleProjectModel.SourceSet)

    /// Whether code in `from` can name a type declared in `to`: the same source set, a test set looking at its own
    /// project's `main`, or a declared project dependency.
    private static func sees(_ from: SourceSetMatch, _ to: SourceSetMatch) -> Bool {
        if from.subproject.path == to.subproject.path {
            if from.sourceSet.name == to.sourceSet.name || to.sourceSet.name == "main" { return true }
        }
        return from.sourceSet.projectDependencies.contains {
            $0.projectPath == to.subproject.path && ($0.sourceSetName == to.sourceSet.name || to.sourceSet.name == "main")
        }
    }

    private static func describe(_ match: SourceSetMatch) -> String {
        "\(match.subproject.path == ":" ? "root" : match.subproject.path) \(match.sourceSet.name)"
    }

    /// Warnings for a move into another source root: users that cannot see the new place, and imports of the moved
    /// file that the new place cannot see. A warning, not a block: the build decides, and the user may be fixing
    /// the dependencies in the same change.
    private static func visibilityWarnings(
        model: JavaGradleProjectModel, simpleName: String, source: String, newURL: URL, declaringURL: URL,
        usageFiles: Set<URL>, index: JavaIndex
    ) async -> [String] {
        guard let target = model.sourceSet(containing: newURL) else { return [] }
        var warnings: [String] = []
        var blind: [String] = []
        for file in usageFiles.sorted(by: { $0.path < $1.path }) where file != declaringURL {
            guard let user = model.sourceSet(containing: file), !sees(user, target) else { continue }
            blind.append("\(file.lastPathComponent) (\(describe(user)))")
        }
        if !blind.isEmpty {
            let shown = blind.prefix(3).joined(separator: ", ") + (blind.count > 3 ? " and \(blind.count - 3) more" : "")
            warnings.append("\(describe(target)) is not visible from \(shown): \(simpleName) will not resolve there.")
        }
        var missing: [String] = []
        for imported in importedTypes(in: source) {
            guard let stub = await index.classStub(qualifiedName: imported),
                  case .source(let file, _) = stub.origin,
                  let home = model.sourceSet(containing: file), !sees(target, home) else { continue }
            missing.append("\(imported) (\(describe(home)))")
        }
        if !missing.isEmpty {
            let shown = missing.prefix(3).joined(separator: ", ") + (missing.count > 3 ? " and \(missing.count - 3) more" : "")
            warnings.append("\(simpleName) imports \(shown), which \(describe(target)) cannot see.")
        }
        return warnings
    }

    /// The qualified names of the plain (non-static, non-star) imports of a file.
    private static func importedTypes(in source: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: #"(?m)^[ \t]*import[ \t]+([A-Za-z_$][\w$]*(?:\.[A-Za-z_$][\w$]*)+)[ \t]*;"#) else { return [] }
        let ns = source as NSString
        return regex.matches(in: source, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range(at: 1)) }
    }

    // MARK: - Resolution

    struct ResolvedType {
        let stub: JavaClassStub
        let declaringURL: URL
    }

    static func resolveTopLevelType(
        source: String, caretOffset: Int, url: URL, environment: JavaReferenceEnvironment, index: JavaIndex
    ) async -> ResolvedType? {
        guard var id = await JavaSymbolIdentity.symbolID(
            at: caretOffset, in: source, url: url, environment: environment
        ) else { return nil }
        if case .constructor(let declaringClass, _) = id { id = .type(qualifiedName: declaringClass) }
        guard case .type(let qualifiedName) = id else { return nil }
        guard let tokenRange = JavaRefactoringText.identifierToken(atUTF16Offset: caretOffset, in: source)?.0.byteRange else { return nil }
        let name = JavaRenameProvider.text(of: tokenRange, in: source)
        guard String(qualifiedName.split(separator: ".").last ?? "") == name else { return nil }
        guard let stub = await index.classStub(qualifiedName: qualifiedName), stub.outerQualifiedName == nil else { return nil }
        guard case .source(let declaringFile, _) = stub.origin else { return nil }
        return ResolvedType(stub: stub, declaringURL: declaringFile.standardizedFileURL)
    }

    // MARK: - Package and paths

    private static func normalizePackage(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func packageDescription(_ package: String) -> String {
        package.isEmpty ? "the default package" : "package \(package)"
    }

    static func sourceRoot(of declaringURL: URL, packageName: String) -> URL {
        if packageName.isEmpty { return declaringURL.deletingLastPathComponent() }
        let packagePath = packageName.replacingOccurrences(of: ".", with: "/")
        let directory = declaringURL.deletingLastPathComponent()
        let path = directory.path
        let suffix = "/" + packagePath
        if path.hasSuffix(suffix) {
            let rootPath = String(path.dropLast(suffix.count))
            return URL(fileURLWithPath: rootPath, isDirectory: true)
        }
        return directory.deletingLastPathComponent()
    }

    static func targetFileURL(root: URL, targetPackage: String, simpleName: String) -> URL {
        let directory = targetPackage.isEmpty
            ? root
            : root.appendingPathComponent(targetPackage.replacingOccurrences(of: ".", with: "/"), isDirectory: true)
        return directory.appendingPathComponent("\(simpleName).java")
    }

    private static func packageDeclarationEntry(
        in source: String, url: URL, newPackage: String
    ) -> WorkspaceEditPlanEntry? {
        let ns = source as NSString
        if newPackage.isEmpty {
            let pattern = #"(?m)^[ \t]*package[ \t]+[\w.]+[ \t]*;\n?"#
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: source, range: NSRange(location: 0, length: ns.length)) else {
                return nil
            }
            let oldText = ns.substring(with: match.range)
            let byteRange = JavaRenameProvider.byteRange(match.range, in: source)
            return JavaRefactoringText.planEntry(
                url: url, byteRange: byteRange, oldText: oldText, newText: "",
                source: source, description: "Remove package declaration"
            )
        }
        let pattern = #"(?m)^[ \t]*package[ \t]+([\w.]*)[ \t]*;"#
        if let regex = try? NSRegularExpression(pattern: pattern),
           let match = regex.firstMatch(in: source, range: NSRange(location: 0, length: ns.length)) {
            let oldText = ns.substring(with: match.range)
            let newText = "package \(newPackage);"
            let byteRange = JavaRenameProvider.byteRange(match.range, in: source)
            return JavaRefactoringText.planEntry(
                url: url, byteRange: byteRange, oldText: oldText, newText: newText,
                source: source, description: "Update package"
            )
        }
        let insertion = "package \(newPackage);\n\n"
        return JavaRefactoringText.planEntry(
            url: url, byteRange: 0..<0, oldText: "", newText: insertion,
            source: source, description: "Insert package declaration"
        )
    }

    // MARK: - Reference edits

    private static func importEntry(
        usage: JavaUsage, source: String, url: URL,
        oldQualifiedName: String, newQualifiedName: String, readOnly: Bool
    ) -> WorkspaceEditPlanEntry? {
        guard let span = importReplacementSpan(
            usage: usage, source: source, oldQualifiedName: oldQualifiedName, newQualifiedName: newQualifiedName
        ) else { return nil }
        return WorkspaceEditPlanEntry(
            url: url.standardizedFileURL,
            range: JavaRefactoringText.textRange(for: span.range, in: source),
            oldText: span.oldText, newText: span.newText,
            lineText: usage.lineText, description: "Update import", isReadOnly: readOnly
        )
    }

    private static func referenceEntry(
        usage: JavaUsage, source: String, url: URL,
        oldQualifiedName: String, newQualifiedName: String, readOnly: Bool
    ) -> WorkspaceEditPlanEntry? {
        guard let span = referenceReplacementSpan(
            usage: usage, source: source, oldQualifiedName: oldQualifiedName, newQualifiedName: newQualifiedName
        ) else { return nil }
        guard span.oldText != span.newText else { return nil }
        return WorkspaceEditPlanEntry(
            url: url.standardizedFileURL,
            range: JavaRefactoringText.textRange(for: span.range, in: source),
            oldText: span.oldText, newText: span.newText,
            lineText: usage.lineText,
            description: usage.kind == .import ? "Update import" : "Update reference",
            isAmbiguous: usage.confidence == .ambiguous,
            isReadOnly: readOnly
        )
    }

    private struct TextSpan {
        let range: Range<Int>
        let oldText: String
        let newText: String
    }

    private static func importReplacementSpan(
        usage: JavaUsage, source: String, oldQualifiedName: String, newQualifiedName: String
    ) -> TextSpan? {
        let ns = source as NSString
        let simpleName = String(oldQualifiedName.split(separator: ".").last ?? "")
        let prefixLength = (oldQualifiedName as NSString).length - (simpleName as NSString).length
        let range = NSRange(location: usage.utf16Range.location - prefixLength, length: (oldQualifiedName as NSString).length)
        guard range.location >= 0, NSMaxRange(range) <= ns.length, ns.substring(with: range) == oldQualifiedName else {
            return nil
        }
        let start = JavaNavigationText.utf8ByteOffset(forUTF16Offset: range.location, in: source)
        let end = JavaNavigationText.utf8ByteOffset(forUTF16Offset: NSMaxRange(range), in: source)
        return TextSpan(range: start..<end, oldText: oldQualifiedName, newText: newQualifiedName)
    }

    private static func importEntries(
        _ qualifiedNames: [String], to url: URL, text: String, readOnly: Bool
    ) -> [WorkspaceEditPlanEntry] {
        guard !qualifiedNames.isEmpty, let tree = JavaSyntaxParser().parse(text) else {
            return []
        }
        let edits = JavaImportOrganizer.insertionEdits(qualifiedNames, list: JavaImportList(tree: tree), bytes: tree.sourceBytes)
        return edits.map { edit in
            WorkspaceEditPlanEntry(
                url: url.standardizedFileURL, range: edit.range, oldText: "", newText: edit.replacement,
                lineText: "", description: "Add import", isReadOnly: readOnly
            )
        }
    }

    private static func referenceReplacementSpan(
        usage: JavaUsage, source: String, oldQualifiedName: String, newQualifiedName: String
    ) -> TextSpan? {
        let simpleName = String(oldQualifiedName.split(separator: ".").last ?? "")
        let bytes = Array(source.utf8)
        let tokenStart = usage.byteRange.lowerBound
        let tokenEnd = usage.byteRange.upperBound
        guard tokenEnd <= bytes.count else { return nil }

        if usage.kind == .import {
            return importReplacementSpan(
                usage: usage, source: source, oldQualifiedName: oldQualifiedName, newQualifiedName: newQualifiedName
            )
        }

        if tokenStart > 0, bytes[tokenStart - 1] == 46 {
            var qualStart = tokenStart - 1
            while qualStart > 0, isIdentByte(bytes[qualStart - 1]) || bytes[qualStart - 1] == 46 { qualStart -= 1 }
            let oldText = String(decoding: bytes[qualStart..<tokenEnd], as: UTF8.self)
            if oldText == oldQualifiedName {
                return TextSpan(range: qualStart..<tokenEnd, oldText: oldText, newText: newQualifiedName)
            }
        }

        let oldText = String(decoding: bytes[tokenStart..<tokenEnd], as: UTF8.self)
        guard oldText == simpleName else { return nil }
        return TextSpan(range: tokenStart..<tokenEnd, oldText: oldText, newText: simpleName)
    }

    private static func moveJavadocUsages(
        stub: JavaClassStub, oldQualifiedName: String, in text: String, url: URL
    ) -> [JavaUsage] {
        let escapedOld = NSRegularExpression.escapedPattern(for: oldQualifiedName)
        let escapedSimple = NSRegularExpression.escapedPattern(for: stub.simpleName)
        guard text.contains("/**"),
              let comments = try? NSRegularExpression(pattern: #"/\*\*[\s\S]*?\*/"#),
              let tags = try? NSRegularExpression(
                pattern: #"@(?:link|linkplain|see|throws|exception|value)\s+(?:[A-Za-z_$][\w$]*\.)*("# + escapedOld + #"|"# + escapedSimple + #")(?![\w$])"#
              ),
              let tree = JavaSyntaxParser().parse(text) else { return [] }
        let ns = text as NSString
        let locator = JavaUsageLocator(url: url, text: text)
        var result: [JavaUsage] = []
        for comment in comments.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let start = JavaRenameProvider.byteRange(NSRange(location: comment.range.location, length: 0), in: text).lowerBound
            guard tree.node(atByteOffset: start).type.contains("comment") else { continue }
            for tag in tags.matches(in: text, range: comment.range) {
                result.append(locator.usage(
                    byteRange: JavaRenameProvider.byteRange(tag.range(at: 1), in: text),
                    kind: .typeReference, confidence: .exact
                ))
            }
        }
        return result
    }

    // MARK: - Helpers

    private static func isIdentByte(_ byte: UInt8) -> Bool {
        (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122) || byte == 95 || byte == 36
            || (byte >= 48 && byte <= 57)
    }

    private static func blocked(_ message: String) -> WorkspaceEditPlan {
        WorkspaceEditPlan(blockingError: message, title: title)
    }
}
