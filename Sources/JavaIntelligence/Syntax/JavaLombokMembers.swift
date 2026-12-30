import Foundation

/// The members Lombok adds at compile time, which never appear in the source (F16): accessors from
/// `@Getter`, `@Setter`, `@Data` and `@Value`, constructors from `@NoArgsConstructor`,
/// `@AllArgsConstructor`, `@RequiredArgsConstructor`, `@Data` and `@Value`, `withX` copies from
/// `@With`, a `builder()` entry point plus a nested `*Builder` class from `@Builder` and
/// `@SuperBuilder` (including `toBuilder`, `@Singular` methods and inherited builder types),
/// log fields from `@Slf4j` and friends, `@FieldNameConstants`' nested constants class, and
/// forwarding methods for `@Delegate`. They are added to the class stub the way javac's own
/// synthesized record members are, so completion, hover and type resolution (`person.getName().length()`,
/// `Person.builder().name("x").build()`, `log.`) see them.
///
/// Only the file's own imports or explicitly `lombok.`-qualified annotations decide it is Lombok;
/// `@Accessors(fluent = true, chain = true)` is honoured. Default `builder`/`build` names unless
/// `builderMethodName`, `buildMethodName` or `builderClassName` say otherwise; no `@SneakyThrows`,
/// delombok-style `onMethod`/`onParam`, or a field named `$…`.
enum JavaLombokMembers {
    private static let classAnnotations: Set<String> = [
        "Getter", "Setter", "Data", "Value", "NoArgsConstructor", "AllArgsConstructor", "RequiredArgsConstructor", "Accessors",
        "Builder", "SuperBuilder", "With", "UtilityClass", "Delegate", "FieldNameConstants",
        "Slf4j", "Log", "Log4j", "Log4j2", "CommonsLog", "JBossLog", "Flogger", "CustomLog"
    ]

    private struct Annotation {
        let name: String
        let qualifiedName: String
        let arguments: String
        let range: Range<Int>?

        var isLombokQualified: Bool {
            qualifiedName == "lombok" || qualifiedName.hasPrefix("lombok.")
        }
    }

    private struct FieldInfo {
        let name: String
        let type: JavaTypeRef
        let modifiers: JavaModifiers
        let hasInitializer: Bool
        let annotations: [Annotation]
    }

    struct Synthesis {
        var methods: [JavaMethodStub] = []
        var nested: [JavaClassStub] = []
        var fields: [JavaFieldStub] = []
    }

    static func synthesize(
        classNode: SyntaxNode, body: SyntaxNode?, selfType: JavaTypeRef, existing methods: [JavaMethodStub],
        packageName: String, url: URL
    ) -> Synthesis {
        let classLevel = annotations(in: classNode.namedChildren.first { $0.type == "modifiers" })
        let fields = fieldInfos(in: classNode)
        let annotationQualifies = classLevel.contains(where: \.isLombokQualified)
            || fields.contains { $0.annotations.contains(where: \.isLombokQualified) }
        guard (importsLombok(classNode) || annotationQualifies),
              classLevel.contains(where: { classAnnotations.contains($0.name) })
                || fields.contains(where: {
                    $0.annotations.contains { $0.name == "Getter" || $0.name == "Setter" || $0.name == "With" || $0.name == "Delegate" }
                })
        else { return Synthesis() }

        var synthesis = Synthesis()
        func has(_ name: String) -> Annotation? { classLevel.first { $0.name == name } }
        let data = has("Data") != nil
        let value = has("Value") != nil
        let accessors = has("Accessors")?.arguments ?? ""
        let fluent = accessors.range(of: #"fluent\s*=\s*true"#, options: .regularExpression) != nil
        let chain = fluent || accessors.range(of: #"chain\s*=\s*true"#, options: .regularExpression) != nil

        // Lombok skips a name the class already declares; its own getter and setter may share one (fluent).
        let declared = Set(methods.map(\.name))
        var result: [JavaMethodStub] = []

        // Log fields (`@Slf4j`, `@Log`, …): one static final field per annotation.
        let logFields: [(annotation: String, field: String, type: String)] = [
            ("Slf4j", "log", "org.slf4j.Logger"),
            ("Log", "log", "java.util.logging.Logger"),
            ("Log4j", "log", "org.apache.log4j.Logger"),
            ("Log4j2", "log", "org.apache.logging.log4j.Logger"),
            ("CommonsLog", "log", "org.apache.commons.logging.Log"),
            ("JBossLog", "log", "org.jboss.logging.Logger"),
            ("Flogger", "logger", "com.google.common.flogger.FluentLogger"),
        ]
        for entry in logFields where has(entry.annotation) != nil {
            if !fields.contains(where: { $0.name == entry.field }) {
                synthesis.fields.append(JavaFieldStub(
                    name: entry.field,
                    type: .classType(qualifiedName: entry.type, arguments: [], outer: nil),
                    modifiers: [.privateFlag, .staticFlag, .finalFlag]
                ))
            }
        }

        for field in fields where !field.name.hasPrefix("$") {
            let isStatic = field.modifiers.contains(.staticFlag)
            let fieldGetter = field.annotations.first { $0.name == "Getter" }
            let fieldSetter = field.annotations.first { $0.name == "Setter" }
            // A class-level annotation covers non-static fields; a static field needs its own.
            let wantsGetter = fieldGetter != nil || (!isStatic && (has("Getter") != nil || data || value))
            let wantsSetter = fieldSetter != nil || (!isStatic && (has("Setter") != nil || (data && !field.modifiers.contains(.finalFlag))))
            let isBoolean: Bool = { if case .primitive(.boolean) = field.type { return true } else { return false } }()

            if wantsGetter, let access = accessLevel(of: fieldGetter ?? has("Getter")), let flags = access {
                let name = fluent ? field.name : getterName(for: field.name, isBoolean: isBoolean)
                if !declared.contains(name) {
                    result.append(JavaMethodStub(
                        name: name, parameters: [], returnType: field.type,
                        modifiers: flags.union(isStatic ? [.staticFlag] : [])
                    ))
                }
            }
            if wantsSetter, !field.modifiers.contains(.finalFlag), let access = accessLevel(of: fieldSetter ?? has("Setter")), let flags = access {
                let name = fluent ? field.name : "set" + capitalized(setterBase(for: field.name, isBoolean: isBoolean))
                if !declared.contains(name) {
                    result.append(JavaMethodStub(
                        name: name, parameters: [JavaParameterStub(name: field.name, type: field.type)],
                        returnType: chain ? selfType : .void, modifiers: flags.union(isStatic ? [.staticFlag] : [])
                    ))
                }
            }
        }

        // `@With`: `withField(value)` returns a copy with one field changed. Final fields are
        // fine (copies don't assign); static fields are skipped like everywhere else here.
        let classWith = has("With")
        if classWith != nil || fields.contains(where: { $0.annotations.contains { $0.name == "With" } }) {
            for field in fields where !field.modifiers.contains(.staticFlag) && !field.name.hasPrefix("$") {
                let fieldWith = field.annotations.first { $0.name == "With" }
                guard fieldWith != nil || classWith != nil else { continue }
                guard let access = accessLevel(of: fieldWith ?? classWith), let flags = access else { continue }
                let name = "with" + capitalized(setterBase(for: field.name, isBoolean: isBooleanField(field.type)))
                if !declared.contains(name) {
                    result.append(JavaMethodStub(
                        name: name, parameters: [JavaParameterStub(name: field.name, type: field.type)],
                        returnType: selfType, modifiers: flags
                    ))
                }
            }
        }

        // `@Delegate`: forward the delegated interface's common methods. The class's field type
        // is read syntactically; collection/map interfaces are the common case and need no index.
        for field in fields where field.annotations.contains(where: { $0.name == "Delegate" }) {
            guard !field.modifiers.contains(.staticFlag) else { continue }
            let delegated = delegatedMethods(for: field)
            for method in delegated where !declared.contains(method.name) && !result.contains(where: { $0.name == method.name && $0.parameters.count == method.parameters.count }) {
                result.append(method)
            }
        }

        // Constructors. `@Data` and `@Value` leave an explicit constructor alone.
        let hasExplicitConstructor = methods.contains { $0.isConstructor }
        let instanceFields = fields.filter { !$0.modifiers.contains(.staticFlag) && !$0.name.hasPrefix("$") }
        let simple: String = { if case .classType(let name, _, _) = selfType { return String(name.split(separator: ".").last ?? "") } else { return "" } }()
        func constructor(_ parameters: [FieldInfo], of annotation: Annotation?) -> JavaMethodStub {
            let flags = accessLevel(of: annotation).flatMap { $0 } ?? [.publicFlag]
            return JavaMethodStub(
                name: simple, parameters: parameters.map { JavaParameterStub(name: $0.name, type: $0.type) },
                returnType: .void, modifiers: flags, isConstructor: true
            )
        }
        var constructors: [JavaMethodStub] = []
        // `@UtilityClass` seals the class behind a private constructor (the members stay as
        // written; only the instantiation entry point is synthesized).
        if has("UtilityClass") != nil, !hasExplicitConstructor {
            constructors.append(JavaMethodStub(
                name: simple, parameters: [], returnType: .void, modifiers: [.privateFlag], isConstructor: true
            ))
        }
        if let annotation = has("NoArgsConstructor") { constructors.append(constructor([], of: annotation)) }
        if let annotation = has("AllArgsConstructor") {
            constructors.append(constructor(instanceFields.filter { !($0.modifiers.contains(.finalFlag) && $0.hasInitializer) }, of: annotation))
        }
        let required = instanceFields.filter {
            ($0.modifiers.contains(.finalFlag) && !$0.hasInitializer) || $0.annotations.contains { $0.name == "NonNull" }
        }
        if let annotation = has("RequiredArgsConstructor") {
            constructors.append(constructor(required, of: annotation))
        } else if (data || value), !hasExplicitConstructor, constructors.isEmpty {
            constructors.append(constructor(value ? instanceFields.filter { !$0.hasInitializer || !$0.modifiers.contains(.finalFlag) } : required, of: nil))
        }
        for candidate in constructors where !methods.contains(where: { $0.isConstructor && $0.parameters.map(\.type) == candidate.parameters.map(\.type) })
            && !result.contains(where: { $0.isConstructor && $0.parameters.map(\.type) == candidate.parameters.map(\.type) }) {
            result.append(candidate)
        }

        // `@Builder` / `@SuperBuilder`: a static entry point on the class plus the chained
        // `*Builder` nested class from `builderParts` below; the caller appends the nested stub.
        if let builderAnnotation = has("Builder") ?? has("SuperBuilder") {
            let parts = Self.builderParts(
                classNode: classNode, body: body, fields: fields, selfType: selfType, packageName: packageName,
                url: url, annotation: builderAnnotation, superBuilder: builderAnnotation.name == "SuperBuilder"
            )
            if let entry = parts?.entryPoint, !declared.contains(entry.name) {
                result.append(entry)
            }
            if let builder = parts?.nested {
                synthesis.nested.append(builder)
            }
            if let toBuilder = parts?.toBuilder, !declared.contains(toBuilder.name) {
                result.append(toBuilder)
            }
        }

        // `@FieldNameConstants`: a nested class of `public static final String` constants.
        if let constants = has("FieldNameConstants") {
            let innerName = stringArgument("innerTypeName", in: constants.arguments) ?? "Fields"
            let prefix = stringArgument("prefix", in: constants.arguments) ?? ""
            let constantFields = fields
                .filter { !$0.modifiers.contains(.staticFlag) && !$0.name.hasPrefix("$") }
                .map { field in
                    JavaFieldStub(
                        name: prefix + field.name,
                        type: .classType(qualifiedName: "java.lang.String", arguments: [], outer: nil),
                        modifiers: [.publicFlag, .staticFlag, .finalFlag]
                    )
                }
            if case .classType(let qualifiedName, _, _) = selfType, !qualifiedName.isEmpty {
                let nestedName = qualifiedName + "." + innerName
                synthesis.nested.append(JavaClassStub(
                    binaryName: nestedName, qualifiedName: nestedName, simpleName: innerName,
                    packageName: packageName, outerQualifiedName: qualifiedName, kind: .classKind,
                    modifiers: [.publicFlag, .staticFlag], fields: constantFields,
                    origin: .source(url, nameRange: constants.range ?? classNode.byteRange)
                ))
            }
        }

        synthesis.methods = result
        return synthesis
    }

    // MARK: - Builders

    private struct BuilderParts {
        let entryPoint: JavaMethodStub
        let nested: JavaClassStub
        let toBuilder: JavaMethodStub?
    }

    private static func builderParts(
        classNode: SyntaxNode, body: SyntaxNode?, fields allFields: [FieldInfo], selfType: JavaTypeRef,
        packageName: String, url: URL, annotation: Annotation, superBuilder: Bool
    ) -> BuilderParts? {
        guard case .classType(let qualifiedName, _, _) = selfType, !qualifiedName.isEmpty else { return nil }
        let access = accessLevel(of: annotation).flatMap { $0 } ?? [.publicFlag]
        let simple = String(qualifiedName.split(separator: ".").last ?? "")
        let builderSimpleName = stringArgument("builderClassName", in: annotation.arguments) ?? (simple + "Builder")
        let builderQualifiedName = qualifiedName + "." + builderSimpleName
        let builderType = JavaTypeRef.classType(qualifiedName: builderQualifiedName, arguments: [], outer: nil)
        let entryPoint = JavaMethodStub(
            name: stringArgument("builderMethodName", in: annotation.arguments) ?? "builder",
            parameters: [], returnType: builderType, modifiers: access.union([.staticFlag])
        )
        let fields = allFields.filter { !$0.modifiers.contains(.staticFlag) && !$0.name.hasPrefix("$") }
        var builderMethods: [JavaMethodStub] = []
        for field in fields {
            if field.annotations.contains(where: { $0.name == "Singular" }) {
                let element = singularElement(of: field.type)
                let singleName = singularize(field.name)
                if !builderMethods.contains(where: { $0.name == singleName && $0.parameters.count == 1 }) {
                    builderMethods.append(JavaMethodStub(
                        name: singleName, parameters: [JavaParameterStub(name: singleName, type: element)],
                        returnType: builderType, modifiers: access
                    ))
                }
                builderMethods.append(JavaMethodStub(
                    name: field.name, parameters: [JavaParameterStub(name: field.name, type: field.type)],
                    returnType: builderType, modifiers: access
                ))
                builderMethods.append(JavaMethodStub(
                    name: "clear" + capitalized(field.name), parameters: [],
                    returnType: builderType, modifiers: access
                ))
            } else {
                builderMethods.append(JavaMethodStub(
                    name: field.name, parameters: [JavaParameterStub(name: field.name, type: field.type)],
                    returnType: builderType, modifiers: access
                ))
            }
        }
        builderMethods.append(JavaMethodStub(
            name: stringArgument("buildMethodName", in: annotation.arguments) ?? "build",
            parameters: [], returnType: selfType, modifiers: access
        ))
        // `@SuperBuilder`'s nested builder extends the superclass's builder, which supplies the
        // inherited setters; the link is resolved through the index like any other supertype.
        var builderSuperclass: JavaTypeRef?
        if superBuilder, let superNode = classNode.child(byFieldName: "superclass")?.namedChildren.first {
            let raw = superNode.text.components(separatedBy: "<").first?.trimmingCharacters(in: .whitespaces) ?? ""
            if !raw.isEmpty {
                let superQualified: String
                if raw.contains(".") {
                    superQualified = raw
                } else if packageName.isEmpty {
                    superQualified = raw
                } else {
                    superQualified = packageName + "." + raw
                }
                let superSimple = String(raw.split(separator: ".").last ?? "")
                builderSuperclass = .classType(
                    qualifiedName: superQualified + "." + superSimple + "Builder", arguments: [], outer: nil
                )
            }
        }
        let nested = JavaClassStub(
            binaryName: builderQualifiedName, qualifiedName: builderQualifiedName, simpleName: builderSimpleName,
            packageName: packageName, outerQualifiedName: qualifiedName, kind: .classKind,
            modifiers: access.union([.staticFlag]), superclass: builderSuperclass, methods: builderMethods,
            origin: .source(url, nameRange: annotation.range ?? classNode.byteRange)
        )
        let wantsToBuilder = annotation.arguments.range(of: #"toBuilder\s*=\s*true"#, options: .regularExpression) != nil
        let toBuilder = wantsToBuilder
            ? JavaMethodStub(name: "toBuilder", parameters: [], returnType: builderType, modifiers: access)
            : nil
        return BuilderParts(entryPoint: entryPoint, nested: nested, toBuilder: toBuilder)
    }

    private static func singularElement(of type: JavaTypeRef) -> JavaTypeRef {
        switch type {
        case .classType(_, let arguments, _), .unresolved(_, let arguments):
            if case .type(let element) = arguments.first { return element }
            return .unresolved(simpleName: "Object", arguments: [])
        default:
            return .unresolved(simpleName: "Object", arguments: [])
        }
    }

    static func singularize(_ name: String) -> String {
        let exceptions = [
            "children": "child", "people": "person", "men": "man", "women": "woman", "teeth": "tooth",
            "feet": "foot", "mice": "mouse", "geese": "goose", "data": "datum", "criteria": "criterion",
            "indices": "index", "vertices": "vertex", "matrices": "matrix", "statuses": "status",
        ]
        if let exception = exceptions[name.lowercased()] { return exception }
        if name.hasSuffix("ies"), name.count > 3 { return String(name.dropLast(3)) + "y" }
        if name.hasSuffix("sses") || name.hasSuffix("shes") || name.hasSuffix("ches") || name.hasSuffix("xes") || name.hasSuffix("zes") {
            return String(name.dropLast(2))
        }
        if name.hasSuffix("s"), !name.hasSuffix("ss"), name.count > 1 { return String(name.dropLast(1)) }
        return name
    }

    // MARK: - Delegation

    /// `@Delegate`: common methods of a delegated collection, list, set or map. Types are read
    /// from the field's type arguments when present (otherwise `Object`).
    private static func delegatedMethods(for field: FieldInfo) -> [JavaMethodStub] {
        let simple: String
        switch field.type {
        case .unresolved(let name, _): simple = name.split(separator: ".").last.map(String.init) ?? name
        case .classType(let name, _, _): simple = name.split(separator: ".").last.map(String.init) ?? name
        default: return []
        }
        let element = singularElement(of: field.type)
        let object = JavaTypeRef.classType(qualifiedName: "java.lang.Object", arguments: [], outer: nil)
        let intType = JavaTypeRef.primitive(.int)
        let boolType = JavaTypeRef.primitive(.boolean)
        let listType = JavaTypeRef.classType(qualifiedName: "java.util.List", arguments: [], outer: nil)
        func method(_ name: String, _ parameters: [JavaTypeRef], _ result: JavaTypeRef) -> JavaMethodStub {
            JavaMethodStub(
                name: name, parameters: parameters.enumerated().map { JavaParameterStub(name: "arg\($0.offset)", type: $0.element) },
                returnType: result, modifiers: [.publicFlag]
            )
        }
        switch simple {
        case "List", "ArrayList", "LinkedList", "CopyOnWriteArrayList":
            return [
                method("add", [element], boolType), method("add", [intType, element], .void),
                method("remove", [intType], element), method("remove", [object], boolType),
                method("get", [intType], element), method("set", [intType, element], element),
                method("size", [], intType), method("isEmpty", [], boolType), method("clear", [], .void),
                method("contains", [object], boolType), method("indexOf", [object], intType),
                method("addAll", [listType], boolType), method("containsAll", [listType], boolType),
                method("removeAll", [listType], boolType), method("retainAll", [listType], boolType),
            ]
        case "Set", "HashSet", "LinkedHashSet", "TreeSet", "SortedSet", "NavigableSet":
            return [
                method("add", [element], boolType), method("remove", [object], boolType),
                method("size", [], intType), method("isEmpty", [], boolType), method("clear", [], .void),
                method("contains", [object], boolType), method("addAll", [listType], boolType),
                method("containsAll", [listType], boolType), method("removeAll", [listType], boolType),
                method("retainAll", [listType], boolType),
            ]
        case "Collection", "Iterable", "Queue", "Deque", "ArrayDeque", "PriorityQueue":
            return [
                method("add", [element], boolType), method("remove", [object], boolType),
                method("size", [], intType), method("isEmpty", [], boolType), method("clear", [], .void),
                method("contains", [object], boolType), method("addAll", [listType], boolType),
                method("containsAll", [listType], boolType), method("removeAll", [listType], boolType),
                method("retainAll", [listType], boolType), method("offer", [element], boolType),
                method("poll", [], element), method("peek", [], element),
            ]
        case "Map", "HashMap", "LinkedHashMap", "TreeMap", "SortedMap", "NavigableMap", "ConcurrentHashMap":
            let key = element
            let value = { () -> JavaTypeRef in
                if case .classType(_, let arguments, _) = field.type, arguments.count > 1,
                   case .type(let second) = arguments[1] { return second }
                if case .unresolved(_, let arguments) = field.type, arguments.count > 1,
                   case .type(let second) = arguments[1] { return second }
                return object
            }()
            return [
                method("put", [key, value], value), method("get", [object], value),
                method("remove", [object], value), method("containsKey", [object], boolType),
                method("containsValue", [object], boolType), method("size", [], intType),
                method("isEmpty", [], boolType), method("clear", [], .void),
                method("keySet", [], .classType(qualifiedName: "java.util.Set", arguments: [], outer: nil)),
                method("values", [], .classType(qualifiedName: "java.util.Collection", arguments: [], outer: nil)),
            ]
        default:
            return []
        }
    }

    // MARK: - Names

    /// Lombok: a primitive `boolean` field `active` has `isActive()`; one already named `isActive`
    /// keeps that name (and its setter is `setActive`). Everything else is `getX`.
    static func getterName(for field: String, isBoolean: Bool) -> String {
        guard isBoolean else { return "get" + capitalized(field) }
        if hasIsPrefix(field) { return field }
        return "is" + capitalized(field)
    }

    private static func setterBase(for field: String, isBoolean: Bool) -> String {
        isBoolean && hasIsPrefix(field) ? String(field.dropFirst(2)) : field
    }

    private static func hasIsPrefix(_ field: String) -> Bool {
        field.hasPrefix("is") && field.dropFirst(2).first?.isUppercase == true
    }

    private static func capitalized(_ name: String) -> String {
        name.prefix(1).uppercased() + name.dropFirst()
    }

    // MARK: - Reading the tree

    /// Nil when the annotation is `AccessLevel.NONE` (nothing generated); otherwise its modifiers.
    /// The outer optional is "no annotation": the caller never asks in that case.
    private static func accessLevel(of annotation: Annotation?) -> JavaModifiers?? {
        guard let annotation else { return .some(.some([.publicFlag])) }
        guard let level = annotation.arguments.range(of: #"AccessLevel\.(\w+)"#, options: .regularExpression)
            .map({ String(annotation.arguments[$0]).components(separatedBy: ".").last ?? "" }) else {
            return .some(.some([.publicFlag]))
        }
        switch level {
        case "NONE": return .some(nil)
        case "PROTECTED": return .some(.some([.protectedFlag]))
        case "PRIVATE": return .some(.some([.privateFlag]))
        case "PACKAGE": return .some(.some([]))
        default: return .some(.some([.publicFlag]))
        }
    }

    private static func annotations(in modifiers: SyntaxNode?) -> [Annotation] {
        guard let modifiers else { return [] }
        return modifiers.namedChildren
            .filter { $0.type == "marker_annotation" || $0.type == "annotation" }
            .compactMap { node in
                guard let qualifiedName = node.child(byFieldName: "name")?.text else { return nil }
                return Annotation(
                    name: String(qualifiedName.split(separator: ".").last ?? ""),
                    qualifiedName: qualifiedName,
                    arguments: node.child(byFieldName: "arguments")?.text ?? "",
                    range: node.byteRange
                )
            }
    }

    private static func isBooleanField(_ type: JavaTypeRef) -> Bool {
        if case .primitive(.boolean) = type { return true } else { return false }
    }

    /// `key = "value"` inside an annotation argument list, e.g. `builderClassName`.
    private static func stringArgument(_ key: String, in arguments: String) -> String? {
        guard let range = arguments.range(of: key + #"\s*=\s*""#, options: .regularExpression) else { return nil }
        let rest = arguments[range.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return nil }
        return String(rest[..<end])
    }

    /// Fields written in a class body, the field declarations inside an enum's body, and a
    /// record's components (which are private final fields for Lombok's purposes).
    private static func fieldInfos(in typeNode: SyntaxNode) -> [FieldInfo] {
        var result: [FieldInfo] = []
        if typeNode.type == "record_declaration", let parameters = typeNode.child(byFieldName: "parameters") {
            for component in parameters.namedChildren where component.type == "formal_parameter" {
                guard let typeNode = component.child(byFieldName: "type"),
                      let name = component.child(byFieldName: "name")?.text else { continue }
                let modifierNode = component.namedChildren.first { $0.type == "modifiers" }
                result.append(FieldInfo(
                    name: name, type: JavaTypeNodeConverter.convert(typeNode),
                    modifiers: [.finalFlag], hasInitializer: false,
                    annotations: annotations(in: modifierNode)
                ))
            }
        }
        if let body = typeNode.child(byFieldName: "body") {
            result.append(contentsOf: fieldInfos(inMembers: body.namedChildren))
            if typeNode.type == "enum_declaration",
               let declarations = body.firstNamedChild(ofType: "enum_body_declarations") {
                result.append(contentsOf: fieldInfos(inMembers: declarations.namedChildren))
            }
        }
        return result
    }

    private static func fieldInfos(inMembers members: [SyntaxNode]) -> [FieldInfo] {
        var result: [FieldInfo] = []
        for member in members where member.type == "field_declaration" {
            guard let typeNode = member.child(byFieldName: "type") else { continue }
            let type = JavaTypeNodeConverter.convert(typeNode)
            let modifierNode = member.namedChildren.first { $0.type == "modifiers" }
            var modifiers: JavaModifiers = []
            for child in modifierNode?.children ?? [] {
                switch child.type {
                case "static": modifiers.insert(.staticFlag)
                case "final": modifiers.insert(.finalFlag)
                default: break
                }
            }
            let notes = annotations(in: modifierNode)
            for declarator in member.namedChildren(ofType: "variable_declarator") {
                guard let name = declarator.child(byFieldName: "name")?.text else { continue }
                result.append(FieldInfo(
                    name: name, type: type, modifiers: modifiers,
                    hasInitializer: declarator.child(byFieldName: "value") != nil, annotations: notes
                ))
            }
        }
        return result
    }

    /// Whether the file containing `node` imports from Lombok: the gate for every `val`
    /// inference, since a class named `val` is legal plain Java.
    static func importsLombok(_ node: SyntaxNode) -> Bool {
        var root = node
        while let parent = root.parent { root = parent }
        return root.namedChildren.contains {
            $0.type == "import_declaration" && $0.text.contains("lombok")
        }
    }
}
