import EditorIntelligence
import Foundation

/// Relevance buckets for ``CompletionItem/priority``, highest first -- the ordering IntelliJ uses
/// within one match tier: locals, then members declared by the receiver's own class, inherited
/// members, and `Object`'s members last.
///
/// The ranking features, in the order they dominate (each is named where it is applied, and
/// each has corpus cases under `Fixtures/JavaCompletionCorpus/cases`):
/// 1. match tier and first-letter case (``DefaultRanker``, `CompletionMatcher`);
/// 2. expected type (``expectedTypeBonus``, `preselect`);
/// 3. scope bucket (the constants below);
/// 4. package affinity for classes (`classPriority`: same package or single import > `java.lang` >
///    on-demand import; `java.*` > libraries > JDK internals), preferred implementation after
///    `new` (``affinityStep``);
/// 5. name affinity (`memberAdjustment`: the assigned variable's name, `void` sinking in
///    expressions);
/// 6. deprecation (``deprecatedPenalty``);
/// 7. recency, kind, then shorter and alphabetical labels (``DefaultRanker``).
enum JavaCompletionPriority {
    static let local = 4.0
    static let ownMember = 3.0
    static let inheritedMember = 2.0
    static let staticImport = 2.0
    static let outerMember = 1.5
    static let classInScope = 1.5
    static let classOther = 1.0
    static let keyword = 0.5
    static let objectMember = 0.25
    static let deprecatedPenalty = -3.0
    static let expectedTypeBonus = 5.0
    /// One step of package affinity between classes in the same scope bucket.
    static let affinityStep = 0.25
}

/// Builds ``CompletionItem``s for Java members, locals, classes and keywords with IntelliJ-style
/// presentation: the method's parameter list as the dimmed tail, its return type (or a field's
/// type, or a class's package) on the right, deprecated items struck through.
struct JavaCompletionItemFactory {
    let range: EditorIntelligence.TextRange
    let source: String

    // MARK: - Members

    func memberItem(
        _ member: JavaResolvedMember, receiverQualifiedName: String?, basePriority: Double? = nil,
        expectedMatch: Bool = false, asMethodReference: Bool = false, priorityAdjustment: Double = 0,
        additionalEdits: [TextEdit] = [], insertTextOverride: String? = nil
    ) -> CompletionItem {
        let declaringClass = member.declaringClass
        var priority: Double
        if let basePriority {
            priority = basePriority
        } else if declaringClass == "java.lang.Object" {
            priority = JavaCompletionPriority.objectMember
        } else if declaringClass == receiverQualifiedName || receiverQualifiedName == nil {
            priority = JavaCompletionPriority.ownMember
        } else {
            priority = JavaCompletionPriority.inheritedMember
        }
        let deprecated = member.modifiers.contains(.deprecatedFlag)
        if deprecated { priority += JavaCompletionPriority.deprecatedPenalty }
        // Inherited members name the type they come from; the receiver's own members don't.
        let origin: String? = receiverQualifiedName == nil || declaringClass == receiverQualifiedName || declaringClass == "<array>"
            ? nil
            : String(declaringClass.split(separator: ".").last ?? Substring(declaringClass))
        if expectedMatch { priority += JavaCompletionPriority.expectedTypeBonus }
        priority += priorityAdjustment

        switch member {
        case .field(let field, _):
            return CompletionItem(
                label: field.name,
                insertText: insertTextOverride ?? field.name,
                kind: field.modifiers.contains(.enumConstant) ? .enumMember : .field,
                range: range,
                source: source,
                documentation: field.javadoc,
                detail: Self.display(field.type),
                isDeprecated: deprecated,
                additionalEdits: additionalEdits,
                priority: priority,
                preselect: expectedMatch,
                origin: origin
            )
        case .method(let method, _):
            let hasParameters = !method.parameters.isEmpty
            let insertText = insertTextOverride ?? (asMethodReference ? method.name : "\(method.name)()")
            return CompletionItem(
                label: method.name,
                insertText: insertText,
                kind: .method,
                range: range,
                source: source,
                documentation: method.javadoc,
                filterText: method.name,
                detail: Self.display(method.returnType),
                labelDetail: Self.parameterList(method),
                isDeprecated: deprecated,
                additionalEdits: additionalEdits,
                priority: priority,
                caretOffset: !asMethodReference && hasParameters ? (insertText as NSString).length - 1 : nil,
                triggersSignatureHelp: !asMethodReference && hasParameters,
                statementCaretInsideParens: !asMethodReference && hasParameters,
                preselect: expectedMatch,
                origin: origin
            )
        }
    }

    func localItem(_ local: JavaLocalVariable, expectedMatch: Bool) -> CompletionItem {
        CompletionItem(
            label: local.name,
            insertText: local.name,
            kind: .variable,
            range: range,
            source: source,
            detail: local.isVarDeclaration ? nil : Self.display(local.type),
            priority: JavaCompletionPriority.local + (expectedMatch ? JavaCompletionPriority.expectedTypeBonus : 0),
            preselect: expectedMatch
        )
    }

    // MARK: - Classes

    func classItem(
        _ stub: JavaClassStub, importDecision: JavaImportInserter.Decision, priority: Double, expectedMatch: Bool = false
    ) -> CompletionItem {
        var edits: [TextEdit] = []
        var insertText = stub.simpleName
        switch importDecision {
        case .none:
            break
        case .addImport(let edit):
            edits = [edit]
        case .useQualifiedName:
            insertText = stub.qualifiedName
        }
        let deprecated = stub.modifiers.contains(.deprecatedFlag)
        var finalPriority = priority
        if deprecated { finalPriority += JavaCompletionPriority.deprecatedPenalty }
        if expectedMatch { finalPriority += JavaCompletionPriority.expectedTypeBonus }
        return CompletionItem(
            label: stub.simpleName,
            insertText: insertText,
            kind: Self.kind(of: stub),
            range: range,
            source: source,
            documentation: stub.javadoc,
            filterText: stub.simpleName,
            detail: nil,
            labelDetail: Self.classTail(stub),
            isDeprecated: deprecated,
            additionalEdits: edits,
            priority: finalPriority,
            preselect: expectedMatch,
            allowsAutoInsert: false
        )
    }

    /// `new Foo|` → `Foo()` / `Foo<>()`, caret inside the parentheses when a constructor takes
    /// arguments.
    func constructorItem(
        _ stub: JavaClassStub, importDecision: JavaImportInserter.Decision, priority: Double, expectedMatch: Bool,
        anonymous: Bool = false
    ) -> CompletionItem {
        var name = stub.simpleName
        var edits: [TextEdit] = []
        switch importDecision {
        case .none: break
        case .addImport(let edit): edits = [edit]
        case .useQualifiedName: name = stub.qualifiedName
        }
        let constructors = stub.methods.filter { $0.isConstructor && !$0.modifiers.contains(.privateFlag) }
        let diamond = stub.typeParameters.isEmpty ? "" : "<>"
        let takesArguments = constructors.contains { !$0.parameters.isEmpty }
        let insertText = anonymous ? "\(name)\(diamond)() {\n    $0\n}" : "\(name)\(diamond)()"
        let tail: String
        if constructors.count == 1, let only = constructors.first {
            tail = "\(Self.parameterList(only))\(Self.classTail(stub))"
        } else {
            tail = Self.classTail(stub)
        }
        let deprecated = stub.modifiers.contains(.deprecatedFlag)
        var finalPriority = priority
        if stub.kind == .interfaceKind || stub.modifiers.contains(.abstractFlag) { finalPriority -= 1 }
        if deprecated { finalPriority += JavaCompletionPriority.deprecatedPenalty }
        if expectedMatch { finalPriority += JavaCompletionPriority.expectedTypeBonus }
        return CompletionItem(
            label: stub.simpleName,
            insertText: insertText,
            kind: Self.kind(of: stub),
            range: range,
            source: source,
            documentation: stub.javadoc,
            filterText: stub.simpleName,
            labelDetail: tail,
            isDeprecated: deprecated,
            insertTextIsSnippet: anonymous,
            additionalEdits: edits,
            priority: finalPriority,
            caretOffset: anonymous || !takesArguments ? nil : (insertText as NSString).length - 1,
            triggersSignatureHelp: !anonymous && takesArguments,
            statementCaretInsideParens: !anonymous && takesArguments,
            preselect: expectedMatch,
            allowsAutoInsert: false
        )
    }

    func packageItem(_ qualifiedPackage: String) -> CompletionItem {
        let segment = String(qualifiedPackage.split(separator: ".").last ?? Substring(qualifiedPackage))
        return CompletionItem(
            label: segment, insertText: segment, kind: .package, range: range, source: source,
            detail: qualifiedPackage, priority: JavaCompletionPriority.classInScope
        )
    }

    func keywordItem(_ keyword: String, priority: Double = JavaCompletionPriority.keyword, insertText: String? = nil) -> CompletionItem {
        CompletionItem(
            label: keyword, insertText: insertText ?? keyword, kind: .keyword, range: range, source: source,
            priority: priority
        )
    }

    /// An `@Override` stub for a supertype method, inserted as a snippet with the caret in its body.
    /// The signature keeps method type parameter bounds and `throws`, qualifies types whose simple
    /// name would clash (`qualifiedNames`), and adds imports through `additionalEdits`, so the
    /// inserted method compiles.
    func overrideItem(
        _ method: JavaMethodStub, isInterfaceMethod: Bool, indentation: String,
        declaringTypeName: String? = nil, qualifiedNames: Set<String> = [], additionalEdits: [TextEdit] = []
    ) -> CompletionItem {
        let visibility = method.modifiers.contains(.publicFlag) || isInterfaceMethod ? "public " : method.modifiers.contains(.protectedFlag) ? "protected " : ""
        var parameterNames: [String] = []
        let parameters = method.parameters.enumerated().map { position, parameter -> String in
            let name = parameter.name ?? Self.defaultParameterName(for: parameter.type, position: position)
            parameterNames.append(name)
            let isVarargs = method.modifiers.contains(.varargs) && position == method.parameters.count - 1
            if isVarargs, case .array(let element) = parameter.type {
                return "\(Self.signatureType(element, qualifiedNames: qualifiedNames))... \(name)"
            }
            return "\(Self.signatureType(parameter.type, qualifiedNames: qualifiedNames)) \(name)"
        }
        let typeParameters: String
        if method.typeParameters.isEmpty {
            typeParameters = ""
        } else {
            let declared = method.typeParameters.map { parameter -> String in
                guard !parameter.bounds.isEmpty else { return parameter.name }
                let bounds = parameter.bounds.map { Self.signatureType($0, qualifiedNames: qualifiedNames) }
                return "\(parameter.name) extends \(bounds.joined(separator: " & "))"
            }
            typeParameters = "<\(declared.joined(separator: ", "))> "
        }
        let throwsClause: String
        if method.thrownTypes.isEmpty {
            throwsClause = ""
        } else {
            let types = method.thrownTypes.map { Self.signatureType($0, qualifiedNames: qualifiedNames) }
            throwsClause = " throws \(types.joined(separator: ", "))"
        }
        let signature = "\(visibility)\(typeParameters)\(Self.signatureType(method.returnType, qualifiedNames: qualifiedNames)) \(method.name)(\(parameters.joined(separator: ", ")))\(throwsClause)"
        let isAbstract = method.modifiers.contains(.abstractFlag) || (isInterfaceMethod && !method.modifiers.contains(.defaultMethod))
        let body: String
        if isAbstract || isInterfaceMethod {
            // An interface default method cannot be called with `super.m()` from a class that only
            // implements an indirect subinterface; the default body compiles everywhere.
            body = Self.defaultReturnStatement(for: method.returnType).map { "$0\($0)" } ?? "$0"
        } else {
            let call = "super.\(Self.escapeSnippet(method.name))(\(parameterNames.map(Self.escapeSnippet).joined(separator: ", ")))"
            body = method.returnType == .void ? "\(call);$0" : "return \(call);$0"
        }
        let unit = "    "
        let snippet = "@Override\n\(indentation)\(Self.escapeSnippet(signature)) {\n\(indentation)\(unit)\(body)\n\(indentation)}"
        return CompletionItem(
            label: method.name,
            insertText: snippet,
            kind: .method,
            range: range,
            source: source,
            documentation: method.javadoc,
            filterText: method.name,
            detail: isAbstract ? "implement" : "override",
            labelDetail: Self.parameterList(method),
            isDeprecated: method.modifiers.contains(.deprecatedFlag),
            insertTextIsSnippet: true,
            additionalEdits: additionalEdits,
            priority: JavaCompletionPriority.inheritedMember
        )
    }

    /// Every named type mentioned by a method's signature, for planning imports with it.
    static func referencedTypeNames(of method: JavaMethodStub) -> [String] {
        var names: [String] = []
        func collect(_ type: JavaTypeRef) {
            switch type {
            case .classType(let qualifiedName, let arguments, let outer):
                names.append(qualifiedName)
                for argument in arguments { collect(argument) }
                if let outer { collect(outer) }
            case .unresolved(_, let arguments):
                for argument in arguments { collect(argument) }
            case .array(let element):
                collect(element)
            case .wildcard(let bound):
                if case .extends(let inner)? = bound { collect(inner) }
                if case .superBound(let inner)? = bound { collect(inner) }
            case .primitive, .void, .typeVariable:
                break
            }
        }
        func collect(_ argument: JavaTypeArgument) {
            switch argument {
            case .type(let type): collect(type)
            case .wildcard(let bound):
                if case .extends(let inner)? = bound { collect(inner) }
                if case .superBound(let inner)? = bound { collect(inner) }
            }
        }
        collect(method.returnType)
        for parameter in method.parameters { collect(parameter.type) }
        for thrown in method.thrownTypes { collect(thrown) }
        for parameter in method.typeParameters {
            for bound in parameter.bounds { collect(bound) }
        }
        return names
    }

    /// A type as written in a generated signature: simple when imported, qualified when its simple
    /// name would be ambiguous, with generic arguments and bounds.
    private static func signatureType(_ type: JavaTypeRef, qualifiedNames: Set<String>) -> String {
        switch type {
        case .primitive(let p): return p.rawValue
        case .void: return "void"
        case .typeVariable(let name): return name
        case .array(let element): return "\(signatureType(element, qualifiedNames: qualifiedNames))[]"
        case .wildcard(let bound):
            switch bound {
            case nil: return "?"
            case .extends(let inner)?: return "? extends \(signatureType(inner, qualifiedNames: qualifiedNames))"
            case .superBound(let inner)?: return "? super \(signatureType(inner, qualifiedNames: qualifiedNames))"
            }
        case .classType(let qualifiedName, let arguments, _):
            let simple = String(qualifiedName.split(separator: ".").last ?? Substring(qualifiedName))
            let base = qualifiedNames.contains(qualifiedName) ? qualifiedName : simple
            return arguments.isEmpty ? base : "\(base)<\(arguments.map { signatureType($0, qualifiedNames: qualifiedNames) }.joined(separator: ", "))>"
        case .unresolved(let simpleName, let arguments):
            return arguments.isEmpty ? simpleName : "\(simpleName)<\(arguments.map { signatureType($0, qualifiedNames: qualifiedNames) }.joined(separator: ", "))>"
        }
    }

    private static func signatureType(_ argument: JavaTypeArgument, qualifiedNames: Set<String>) -> String {
        switch argument {
        case .type(let type): return signatureType(type, qualifiedNames: qualifiedNames)
        case .wildcard(let bound):
            switch bound {
            case nil: return "?"
            case .extends(let inner)?: return "? extends \(signatureType(inner, qualifiedNames: qualifiedNames))"
            case .superBound(let inner)?: return "? super \(signatureType(inner, qualifiedNames: qualifiedNames))"
            }
        }
    }

    // MARK: - Display

    static func kind(of stub: JavaClassStub) -> CompletionItemKind {
        switch stub.kind {
        case .classKind, .recordKind: return .class
        case .interfaceKind: return .interface
        case .enumKind: return .enum
        case .annotationKind: return .annotation
        }
    }

    static func classTail(_ stub: JavaClassStub) -> String {
        let generics = stub.typeParameters.isEmpty ? "" : "<\(stub.typeParameters.map(\.name).joined(separator: ", "))>"
        let owner = stub.outerQualifiedName ?? stub.packageName
        return owner.isEmpty ? generics : "\(generics) (\(owner))"
    }

    /// `(String s, int n)`; parameter names are left out when the class file didn't keep them.
    static func parameterList(_ method: JavaMethodStub) -> String {
        let parts = method.parameters.enumerated().map { position, parameter -> String in
            var type = display(parameter.type)
            if method.modifiers.contains(.varargs), position == method.parameters.count - 1, case .array(let element) = parameter.type {
                type = "\(display(element))..."
            }
            if let name = parameter.name { return "\(type) \(name)" }
            return type
        }
        return "(\(parts.joined(separator: ", ")))"
    }

    /// A readable type with generic arguments: `List<String>`, `Map<K, V>`, `? extends T`, `int[]`.
    static func display(_ type: JavaTypeRef) -> String {
        switch type {
        case .primitive(let p): return p.rawValue
        case .void: return "void"
        case .typeVariable(let name): return name
        case .array(let element): return "\(display(element))[]"
        case .wildcard(let bound): return display(bound)
        case .classType(let qualifiedName, let arguments, _):
            let simple = String(qualifiedName.split(separator: ".").last ?? Substring(qualifiedName))
            return arguments.isEmpty ? simple : "\(simple)<\(arguments.map(display).joined(separator: ", "))>"
        case .unresolved(let simpleName, let arguments):
            return arguments.isEmpty ? simpleName : "\(simpleName)<\(arguments.map(display).joined(separator: ", "))>"
        }
    }

    private static func display(_ argument: JavaTypeArgument) -> String {
        switch argument {
        case .type(let t): return display(t)
        case .wildcard(let bound): return display(bound)
        }
    }

    private static func display(_ bound: JavaWildcardBound?) -> String {
        switch bound {
        case nil: return "?"
        case .extends(let t)?: return "? extends \(display(t))"
        case .superBound(let t)?: return "? super \(display(t))"
        }
    }

    private static func defaultParameterName(for type: JavaTypeRef, position: Int) -> String {
        let base = display(type).prefix { $0.isLetter || $0.isNumber }
        guard let first = base.first else { return "arg\(position)" }
        let name = first.lowercased() + base.dropFirst()
        return ["int", "long", "short", "byte", "char", "float", "double", "boolean"].contains(name) ? "\(name.prefix(1))\(position)" : name
    }

    private static func defaultReturnStatement(for type: JavaTypeRef) -> String? {
        switch type {
        case .void: return nil
        case .primitive(.boolean): return "return false;"
        case .primitive: return "return 0;"
        default: return "return null;"
        }
    }

    /// ``SnippetParser`` reads `$$` as a literal `$` (Java identifiers may contain `$`).
    static func escapeSnippet(_ text: String) -> String {
        text.replacingOccurrences(of: "$", with: "$$")
    }
}
