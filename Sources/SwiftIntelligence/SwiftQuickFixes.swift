import EditorIntelligence
import Foundation
import LanguageSyntax

/// ⌥↩ fixes the compiler has no fix-it for: import the module a name comes from, create a
/// missing function or property, and add a protocol's missing requirements.
///
/// Importing and creating are offered only where a diagnostic says the name does not resolve: the
/// resolver is syntactic and knows little of the SDK, so its silence alone proves nothing.
struct SwiftQuickFixes {
    let index: SwiftIndex
    let parsed: SwiftParsed
    let url: URL?
    let caret: Int
    let diagnostics: [Diagnostic]
    let compilerOffersStubs: Bool

    private var model: SwiftFileModel { parsed.model }
    private var resolver: SwiftResolver { SwiftResolver(index: index, model: model, url: url) }

    func actions() async -> [CodeAction] {
        var actions: [CodeAction] = []
        if let use = model.uses.first(where: { $0.bytes.lowerBound <= caret && caret <= $0.bytes.upperBound }),
           isDiagnosed(use) {
            actions += await imports(for: use)
            actions += await creations(for: use)
        }
        actions += await protocolStubs()
        return actions
    }

    private func isDiagnosed(_ use: SwiftFileModel.Use) -> Bool {
        let range = parsed.text.utf16Range(bytes: use.bytes)
        return diagnostics.contains { diagnostic in
            diagnostic.range.start.utf16Offset <= range.upperBound && range.lowerBound <= diagnostic.range.end.utf16Offset
                && (diagnostic.message.contains("cannot find") || diagnostic.message.contains("has no member"))
        }
    }

    // MARK: Import

    /// SDK names worth an import, by module.
    static let frameworkNames: [String: [String]] = [
        "Foundation": ["URL", "Data", "Date", "UUID", "FileManager", "JSONDecoder", "JSONEncoder", "URLSession",
                       "UserDefaults", "Bundle", "Notification", "NotificationCenter", "Locale", "Calendar",
                       "DateFormatter", "URLRequest", "Process", "Timer", "IndexSet", "Decimal", "NSString", "NSError"],
        "SwiftUI": ["View", "Text", "Button", "VStack", "HStack", "ZStack", "Color", "State", "Binding", "List",
                    "Image", "NavigationStack", "Scene", "WindowGroup", "Environment", "ForEach", "Spacer", "Toggle"],
        "AppKit": ["NSView", "NSWindow", "NSApplication", "NSColor", "NSImage", "NSViewController", "NSEvent", "NSFont"],
        "UIKit": ["UIView", "UIViewController", "UIColor", "UIImage", "UILabel", "UIApplication", "UIButton"],
        "Combine": ["AnyCancellable", "PassthroughSubject", "CurrentValueSubject", "AnyPublisher", "Publisher"],
        "XCTest": ["XCTestCase", "XCTAssertEqual", "XCTAssertTrue", "XCTAssertNil", "XCTUnwrap", "XCTFail"],
        "Observation": ["Observable"]
    ]

    private func imports(for use: SwiftFileModel.Use) async -> [CodeAction] {
        switch use.role {
        case .value, .type: break
        case .member, .implicitMember: return []
        }
        let current = url.flatMap { $0 }
        var currentModule: String?
        if let current { currentModule = await index.module(of: current) }
        let imported = Set(model.imports.map(\.module))
        var modules = Set<String>()
        let types = await index.types(named: use.name, visibleFrom: url)
        let tops = await index.topLevel(named: use.name, visibleFrom: url)
        for ref in types + tops {
            guard let module = ref.module, module != currentModule else { return [] }
            if !imported.contains(module) { modules.insert(module) }
        }
        if types.isEmpty, tops.isEmpty {
            for (module, names) in Self.frameworkNames where names.contains(use.name) && !imported.contains(module) {
                modules.insert(module)
            }
        }
        let completion = SwiftCompletionProvider(index: index)
        return modules.sorted().map {
            CodeAction(title: "Import '\($0)'", kind: "quickfix", edits: completion.importEdit(module: $0, parsed: parsed))
        }
    }

    // MARK: Create

    private struct Request {
        var name: String
        var isCall: Bool
        var parameters: [(label: String, name: String, type: String)] = []
        var type: String?
        var isStatic = false
    }

    private func creations(for use: SwiftFileModel.Use) async -> [CodeAction] {
        if model.binding(named: use.name, at: use.bytes.lowerBound) != nil { return [] }
        // `Foo(…)` that does not resolve is a missing type, not a missing function.
        if use.name.first?.isUppercase == true { return [] }
        var request = Request(name: use.name, isCall: use.isCall)
        let node = SwiftNames.name(atByte: use.bytes.lowerBound, in: parsed.tree)
        if use.isCall, let node { request.parameters = await parameters(of: node, labels: use.callLabels) }
        request.type = await resultType(of: use, node: node)

        switch use.role {
        case .member(let chain):
            guard let value = await resolver.value(of: chain, at: use.bytes.lowerBound) else { return [] }
            let typeName: String
            switch value {
            case .instance(let name): typeName = SwiftTypeNames.unwrappedOptional(name)
            case .metatype(let name): typeName = name; request.isStatic = true
            case .module, .callable: return []
            }
            return await create(request, in: typeName).map { [$0] } ?? []
        case .value:
            var actions: [CodeAction] = []
            if let type = model.enclosingTypes(at: use.bytes.lowerBound).last {
                request.isStatic = model.enclosingMember(at: use.bytes.lowerBound)?.isStatic ?? false
                if let action = await create(request, in: type.name) { actions.append(action) }
            }
            if use.isCall {
                request.isStatic = false
                let block = Self.lines(for: request, kind: nil, unit: unit(parsed))
                let end = parsed.text.position(atByte: parsed.text.utf8.count)
                let lead = parsed.text.utf8.last == 0x0A ? "\n" : "\n\n"
                actions.append(CodeAction(
                    title: "Create function '\(use.name)'", kind: "quickfix",
                    edits: [TextEdit(
                        range: EditorIntelligence.TextRange(start: end, end: end),
                        replacement: lead + block.joined(separator: "\n") + "\n")]))
            }
            return actions
        case .type, .implicitMember:
            return []
        }
    }

    /// Adds the member at the end of `typeName`'s body, in whichever project file declares it.
    private func create(_ request: Request, in typeName: String) async -> CodeAction? {
        let refs = await index.types(named: typeName, visibleFrom: url)
        let ownFile = model.declarations.first { $0.name == typeName && $0.kind.isNominalType }
        let target: (url: URL?, parsed: SwiftParsed, declaration: SwiftFileModel.Declaration)
        if let ownFile {
            target = (url, parsed, ownFile)
        } else {
            guard let ref = refs.first(where: { $0.declaration.kind.isNominalType }),
                  let source = await index.source(for: ref.url), let other = SwiftAnalysis.parseTransient(source),
                  let declaration = other.model.declaration(atNameBytes: ref.declaration.nameBytes) else { return nil }
            target = (ref.url, other, declaration)
        }
        let kind = target.declaration.kind
        if kind == .protocol { return nil }
        let block = Self.lines(for: request, kind: kind, unit: unit(target.parsed))
        let insertion = Self.insertion(block, into: target.declaration, of: target.parsed, unit: unit(target.parsed))
        let what = request.isCall ? "method" : "property"
        let title = "Create \(request.isStatic ? "static " : "")\(what) '\(request.name)' in '\(typeName)'"
        let position = target.parsed.text.position(atByte: insertion.byte)
        let range = EditorIntelligence.TextRange(start: position, end: position)
        if target.url?.standardizedFileURL == url?.standardizedFileURL {
            return CodeAction(title: title, kind: "quickfix", edits: [TextEdit(range: range, replacement: insertion.text)])
        }
        guard let file = target.url else { return nil }
        let entry = WorkspaceEditPlanEntry(
            url: file, range: range, oldText: "", newText: insertion.text, lineText: block.first ?? "",
            description: title)
        return CodeAction(
            title: title, kind: "quickfix", edits: [], workspacePlan: WorkspaceEditPlan(entries: [entry], title: title))
    }

    private static func lines(for request: Request, kind: SwiftFileModel.Kind?, unit: String) -> [String] {
        let prefix = request.isStatic ? "static " : ""
        if request.isCall {
            let parameters = request.parameters.map { parameter in
                let spelled = parameter.label == parameter.name ? parameter.name
                    : "\(parameter.label) \(parameter.name)"
                return "\(spelled): \(parameter.type)"
            }.joined(separator: ", ")
            let result = request.type.map { $0 == "Void" ? "" : " -> \($0)" } ?? ""
            let body = result.isEmpty ? [] : [unit + "fatalError(\"Not implemented\")"]
            return ["\(prefix)func \(request.name)(\(parameters))\(result) {"] + body + ["}"]
        }
        let type = request.type ?? "Any"
        // An extension or enum has no stored instance properties.
        if kind == .enum && !request.isStatic {
            return ["var \(request.name): \(type) {", unit + "fatalError(\"Not implemented\")", "}"]
        }
        let value: String? = switch type {
        case "Int", "Double", "Float", "CGFloat": "0"
        case "String": "\"\""
        case "Bool": "false"
        default: type.hasPrefix("[") && !type.hasSuffix("?") ? (type.contains(":") ? "[:]" : "[]") : nil
        }
        let optional = type.hasSuffix("?") ? type : type + "?"
        return [value.map { "\(prefix)var \(request.name): \(type) = \($0)" } ?? "\(prefix)var \(request.name): \(optional)"]
    }

    private func parameters(of name: SyntaxNode, labels: [String]) async -> [(label: String, name: String, type: String)] {
        var node = name
        for _ in 0..<4 where node.type != "call_expression" { node = node.parent ?? node }
        guard node.type == "call_expression",
              let suffix = node.namedChildren.first(where: { $0.type == "call_suffix" }),
              let list = suffix.namedChildren.first(where: { $0.type == "value_arguments" }) else { return [] }
        var result: [(label: String, name: String, type: String)] = []
        var taken = Set<String>()
        for (position, argument) in list.namedChildren.filter({ $0.type == "value_argument" }).enumerated() {
            let label = position < labels.count ? labels[position] : "_"
            let value = argument.child(byFieldName: "value") ?? argument.namedChildren.last ?? argument
            var parameter = label != "_" ? label : value.type == "simple_identifier" ? value.text : "value"
            while !taken.insert(parameter).inserted { parameter += "\(position + 1)" }
            result.append((label, parameter, await type(of: value) ?? "Any"))
        }
        return result
    }

    private func type(of value: SyntaxNode) async -> String? {
        switch value.type {
        case "integer_literal": return "Int"
        case "real_literal": return "Double"
        case "boolean_literal": return "Bool"
        case "line_string_literal", "multi_line_string_literal": return "String"
        case "simple_identifier":
            if let binding = model.binding(named: value.text, at: value.startByte), let written = binding.typeText ?? binding.typeName {
                return written
            }
        default: break
        }
        let chain = SwiftModelWalker(tree: parsed.tree, text: parsed.text).makeChain(value)
        if case .instance(let type)? = await resolver.value(of: chain, at: value.startByte) { return type }
        return nil
    }

    /// What the text around the use asks for; `Void` for a call that stands alone.
    private func resultType(of use: SwiftFileModel.Use, node: SyntaxNode?) async -> String? {
        var expression = node
        while let current = expression, let parent = current.parent,
              ["navigation_expression", "navigation_suffix", "call_expression", "directly_assignable_expression"].contains(parent.type) {
            expression = parent
        }
        if let current = expression, let parent = current.parent {
            if use.isCall, parent.type == "statements" { return "Void" }
            if parent.type == "assignment", parent.namedChildren.first?.startByte == current.startByte,
               let value = parent.namedChildren.last, value.startByte != current.startByte {
                return await type(of: value)
            }
        }
        guard let found = expression else { return nil }
        return await SwiftExpectedType.find(at: found.startByte, parsed: parsed, resolver: resolver)
    }

    // MARK: Protocol stubs

    private func protocolStubs() async -> [CodeAction] {
        guard let declaration = model.enclosingTypes(at: caret).last, declaration.kind != .protocol,
              caret >= declaration.fullBytes.lowerBound, caret < declaration.bodyBytes.lowerBound,
              !declaration.inherits.isEmpty else { return [] }
        if compilerOffersStubs, diagnostics.contains(where: { $0.message.contains("does not conform to protocol") }) {
            return []
        }
        // What the type and its superclasses already declare.
        var provided = Set<String>()
        var types = [declaration.name]
        var seenTypes = Set<String>()
        while let name = types.popLast(), seenTypes.insert(name).inserted {
            for member in await index.declaredMembers(ofType: name, visibleFrom: url) {
                provided.insert(Self.key(member.declaration))
            }
            for parent in await index.supertypes(of: name, visibleFrom: url) {
                let refs = await index.types(named: parent, visibleFrom: url)
                if refs.contains(where: { $0.declaration.kind == .class }) { types.append(parent) }
            }
        }
        var protocols = declaration.inherits
        var seen = Set<String>()
        var missing: [SwiftFileModel.Declaration] = []
        var names: [String] = []
        while !protocols.isEmpty {
            let name = protocols.removeFirst()
            guard seen.insert(name).inserted,
                  let ref = await index.types(named: name, visibleFrom: url).first(where: { $0.declaration.kind == .protocol })
            else { continue }
            protocols += ref.declaration.inherits
            let defaults = Set(await index.declaredMembers(ofType: name, visibleFrom: url)
                .filter(\.isInExtension).map { Self.key($0.declaration) })
            for member in ref.declaration.members
            where [.function, .property, .initializer].contains(member.kind)
                && !provided.contains(Self.key(member)) && !defaults.contains(Self.key(member)) {
                provided.insert(Self.key(member))
                missing.append(member)
                if !names.contains(name) { names.append(name) }
            }
        }
        guard !missing.isEmpty else { return [] }
        let step = unit(parsed)
        var block: [String] = []
        for member in missing {
            if !block.isEmpty { block.append("") }
            block += Self.stub(member, in: declaration, unit: step)
        }
        let insertion = Self.insertion(block, into: declaration, of: parsed, unit: step)
        let position = parsed.text.position(atByte: insertion.byte)
        return [CodeAction(
            title: "Add stubs for \(names.map { "'\($0)'" }.joined(separator: ", "))", kind: "quickfix",
            edits: [TextEdit(range: EditorIntelligence.TextRange(start: position, end: position), replacement: insertion.text)])]
    }

    private static func key(_ member: SwiftFileModel.Declaration) -> String {
        member.kind == .property ? member.name
            : member.name + "(" + member.parameters.map { $0.label ?? "_" }.joined(separator: ":") + ")"
    }

    private static func stub(_ member: SwiftFileModel.Declaration, in type: SwiftFileModel.Declaration, unit: String) -> [String] {
        var header = member.signature
        var settable = false
        if member.kind == .property, let brace = header.firstIndex(of: "{") {
            settable = header[brace...].contains("set")
            header = String(header[..<brace]).trimmingCharacters(in: .whitespaces)
        }
        if type.access >= .public { header = "public " + header }
        if member.kind == .initializer, type.kind == .class { header = "required " + header }
        let fail = "fatalError(\"Not implemented\")"
        if settable {
            return ["\(header) {", "\(unit)get { \(fail) }", "\(unit)set { \(fail) }", "}"]
        }
        return ["\(header) {", unit + fail, "}"]
    }

    // MARK: Layout

    private func unit(_ parsed: SwiftParsed) -> String {
        let lines = parsed.text.source.split(separator: "\n", omittingEmptySubsequences: true)
        for line in lines.prefix(400) {
            if line.first == "\t" { return "\t" }
            let spaces = line.prefix { $0 == " " }.count
            if spaces == 2 || spaces == 4 { return String(repeating: " ", count: spaces) }
        }
        return "    "
    }

    /// `block` at the end of `declaration`'s body, indented one level in from it.
    private static func insertion(
        _ block: [String], into declaration: SwiftFileModel.Declaration, of parsed: SwiftParsed, unit: String
    ) -> (byte: Int, text: String) {
        let bytes = parsed.text.utf8
        let close = min(declaration.bodyBytes.upperBound, bytes.count)
        var start = min(declaration.fullBytes.lowerBound, bytes.count)
        while start > 0, bytes[start - 1] != 0x0A { start -= 1 }
        let outer = String(decoding: bytes[start...].prefix { $0 == 0x20 || $0 == 0x09 }, as: UTF8.self)
        let text = block.map { $0.isEmpty ? "" : outer + unit + $0 }.joined(separator: "\n")
        var line = close
        while line > 0, bytes[line - 1] == 0x20 || bytes[line - 1] == 0x09 { line -= 1 }
        let hasMembers = !declaration.members.isEmpty
        if line > 0, bytes[line - 1] == 0x0A {
            return (line, (hasMembers ? "\n" : "") + text + "\n")
        }
        return (close, "\n" + text + "\n" + outer)
    }
}
