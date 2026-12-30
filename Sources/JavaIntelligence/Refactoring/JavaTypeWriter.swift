import EditorIntelligence
import Foundation

/// Writes types as source in one file. A class is written by its simple name where that name already means it,
/// or an import can be added without rebinding anything; otherwise by its qualified name.
struct JavaTypeWriter {
    private let tree: JavaSyntaxTree
    private let fileStubs: JavaSourceFileStubs
    private let index: JavaIndex
    private let list: JavaImportList
    private let inserter: JavaImportInserter
    private let usedNames: Set<String>
    private var additions: [String] = []

    init(source: String, tree: JavaSyntaxTree, fileStubs: JavaSourceFileStubs, index: JavaIndex) {
        self.tree = tree
        self.fileStubs = fileStubs
        self.index = index
        list = JavaImportList(tree: tree)
        inserter = JavaImportInserter(text: source, bytes: tree.sourceBytes, tree: tree, fileStubs: fileStubs)
        usedNames = JavaUnusedImports.referencedSimpleNames(in: tree)
    }

    mutating func text(for type: JavaTypeRef) async -> String {
        switch type {
        case .primitive, .void, .typeVariable:
            return JavaRefactoringText.typeSourceText(type)
        case .array(let element):
            return await text(for: element) + "[]"
        case .wildcard(let bound):
            switch bound {
            case .none:
                return "?"
            case .extends(let type)?:
                return "? extends " + (await text(for: type))
            case .superBound(let type)?:
                return "? super " + (await text(for: type))
            }
        case let .unresolved(name, arguments):
            return name + (await argumentList(arguments))
        case let .classType(qualifiedName, arguments, outer):
            let generics = await argumentList(arguments)
            if let outer {
                let owner = await text(for: outer)
                return owner + "." + type.simpleDisplayName + generics
            }
            return await name(of: qualifiedName) + generics
        }
    }

    /// The imports the types written so far need.
    func importEntries(url: URL, source: String) -> [WorkspaceEditPlanEntry] {
        guard !additions.isEmpty else {
            return []
        }
        let containers = (list.entries.map(\.qualifiedName) + additions).map(JavaImportOrganizer.importContainer)
        let edits = JavaImportOrganizer.editsAdding(
            additions.map { ($0, false) }, list: list, bytes: tree.sourceBytes, policy: .intellij,
            keeping: Set(containers)
        )
        let ns = source as NSString
        return edits.map { edit in
            let start = min(max(0, edit.range.start.utf16Offset), ns.length)
            let end = min(max(start, edit.range.end.utf16Offset), ns.length)
            let bytes = JavaNavigationText.utf8ByteOffset(forUTF16Offset: start, in: source)
                ..< JavaNavigationText.utf8ByteOffset(forUTF16Offset: end, in: source)
            return JavaRefactoringText.planEntry(
                url: url, byteRange: bytes, oldText: ns.substring(with: NSRange(location: start, length: end - start)),
                newText: edit.replacement, source: source, description: "Add import"
            )
        }
    }

    private mutating func argumentList(_ arguments: [JavaTypeArgument]) async -> String {
        guard !arguments.isEmpty else {
            return ""
        }
        var written: [String] = []
        for argument in arguments {
            switch argument {
            case .type(let type):
                written.append(await text(for: type))
            case .wildcard(let bound):
                written.append(await text(for: .wildcard(bound: bound)))
            }
        }
        return "<\(written.joined(separator: ", "))>"
    }

    private mutating func name(of qualifiedName: String) async -> String {
        let declared = fileStubs.classes.first { $0.qualifiedName == qualifiedName }
        var found = declared
        if found == nil { found = await index.classStub(qualifiedName: qualifiedName) }
        guard let stub = found else {
            return qualifiedName
        }
        // A nested class declared here is visible by its simple name only inside its outer class.
        if declared != nil, stub.outerQualifiedName != nil {
            return stub.packageName.isEmpty ? qualifiedName : String(qualifiedName.dropFirst(stub.packageName.count + 1))
        }
        let simple = stub.simpleName
        let shadowed = list.entries.contains { entry in
            !entry.isStatic && !entry.isOnDemand && entry.qualifiedName != qualifiedName && entry.qualifiedName.hasSuffix(".\(simple)")
        }
        if shadowed {
            return qualifiedName
        }
        let samePackage = fileStubs.packageName.isEmpty ? simple : "\(fileStubs.packageName).\(simple)"
        if samePackage != qualifiedName, await index.classStub(qualifiedName: samePackage) != nil {
            return qualifiedName
        }
        switch inserter.decision(for: stub) {
        case .none:
            return simple
        case .useQualifiedName:
            return qualifiedName
        case .addImport:
            // A name the file already uses means something else today; an import would change that.
            let taken = additions.contains { $0 != qualifiedName && $0.hasSuffix(".\(simple)") }
            if taken || usedNames.contains(simple) {
                return qualifiedName
            }
            if !additions.contains(qualifiedName) { additions.append(qualifiedName) }
            return simple
        }
    }
}
