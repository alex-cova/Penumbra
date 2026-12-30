import Foundation

extension JavaInspectionRunner {
    static let flowRules = Set(JavaInspectionRegistry.flowRules)

    /// Runs the data-flow rules: each method, constructor, initializer and lambda body is interpreted once.
    static func runFlow(context: JavaInspectionContext, enabled: Set<JavaInspectionRule>) -> [JavaInspection] {
        JavaDataFlowAnalyzer.run(context: context, enabled: enabled.intersection(flowRules))
    }

    /// The flow rules on a file with a syntax error: a body is interpreted on its own, so every body the error
    /// does not touch is as trustworthy as in a clean file, and a body it touches is skipped whole.
    static func runFlowSkippingBrokenBodies(context: JavaInspectionContext, enabled: Set<JavaInspectionRule>) -> [JavaInspection] {
        JavaDataFlowAnalyzer.run(context: context, enabled: enabled.intersection(flowRules), avoiding: context.errorRanges)
    }
}

/// An abstract interpreter over one method body. It follows the structured control flow of Java
/// (no jumps other than `break` / `continue` / `return` / `throw`), keeps what is known about each
/// local, and reports only what holds on every path to a statement. Anything it does not follow
/// (loops, `try`, lambdas, switch expressions) makes the affected locals unknown instead of
/// guessing, so a silent result is always an acceptable answer.
///
/// A `nil` state means the point cannot complete normally, which is also javac's reachability
/// rule; a branch that only the facts rule out (`if (x == null)` where `x` is known non-null) is
/// still run, with the other side's state and its findings muted, so that the two notions of
/// "unreachable" stay apart.
final class JavaDataFlowAnalyzer {
    private struct Condition {
        /// The state when the condition holds; nil when the facts rule that out.
        var whenTrue: JavaFlowState?
        var whenFalse: JavaFlowState?
    }

    private final class Frame {
        let label: String?
        let isLoop: Bool
        let isSwitch: Bool
        var breaks: JavaFlowState?
        var broken = false
        var continued = false

        init(label: String? = nil, isLoop: Bool = false, isSwitch: Bool = false) {
            self.label = label
            self.isLoop = isLoop
            self.isSwitch = isSwitch
        }
    }

    private let context: JavaInspectionContext
    private let table: JavaFileSymbolTable
    private let enabled: Set<JavaInspectionRule>
    private(set) var findings: [JavaInspection] = []
    private(set) var aborted = false
    private var reported = Set<String>()
    private var frames: [Frame] = []
    private var steps = 0
    private var depth = 0
    private var muted = 0
    /// Set when the body has a loop or switch whose javac completion rule this analysis does not fully model.
    private var uncertainCompletion = false
    /// Inside a `try` with `finally`: a `return` there may be followed by cleanup the analysis does not see.
    private var protectedExits = 0
    private var resourceNodes: [Int: SyntaxNode] = [:]
    private var leaksReported = Set<Int>()

    private static let maxSteps = 300_000
    private static let maxDepth = 150
    private static let closeableTypes: Set<String> = [
        "FileInputStream", "FileOutputStream", "FileReader", "FileWriter", "BufferedReader", "BufferedWriter", "BufferedInputStream",
        "BufferedOutputStream", "InputStreamReader", "OutputStreamWriter", "ObjectInputStream", "ObjectOutputStream", "DataInputStream",
        "DataOutputStream", "Scanner", "Socket", "ServerSocket", "RandomAccessFile", "ZipFile", "JarFile", "ZipInputStream",
        "ZipOutputStream", "GZIPInputStream", "GZIPOutputStream",
    ]

    private init(context: JavaInspectionContext, table: JavaFileSymbolTable, enabled: Set<JavaInspectionRule>) {
        self.context = context
        self.table = table
        self.enabled = enabled
    }

    // MARK: Entry

    static func run(context: JavaInspectionContext, enabled: Set<JavaInspectionRule>, avoiding errorRanges: [Range<Int>] = []) -> [JavaInspection] {
        guard !enabled.isEmpty else { return [] }
        let table = context.tree.declarationCache.fileSymbols(context: context)
        var results: [JavaInspection] = []
        var stack = [context.tree.rootNode]
        while let node = stack.popLast() {
            if let body = rootBody(of: node), !errorRanges.contains(where: {
                $0.overlaps(body.byteRange) || body.byteRange.contains($0.lowerBound)
            }) {
                let analyzer = JavaDataFlowAnalyzer(context: context, table: table, enabled: enabled)
                analyzer.analyze(body: body)
                if !analyzer.aborted { results.append(contentsOf: analyzer.findings) }
            }
            stack.append(contentsOf: node.namedChildren)
        }
        return results
    }

    private static func rootBody(of node: SyntaxNode) -> SyntaxNode? {
        switch node.type {
        case "method_declaration", "constructor_declaration", "compact_constructor_declaration":
            return node.child(byFieldName: "body")
        case "lambda_expression":
            guard let body = node.child(byFieldName: "body"), body.type == "block" else { return nil }
            return body
        case "static_initializer":
            return node.firstNamedChild(ofType: "block")
        case "block":
            return node.parent?.type == "class_body" ? node : nil
        default:
            return nil
        }
    }

    private func analyze(body: SyntaxNode) {
        // Parameters start unknown unless an annotation promises something (`seedAnnotated`).
        var state = JavaFlowState()
        seedAnnotated(parametersOf: body, into: &state)
        if let end = execStatements(body.namedChildren, state) {
            checkLeaks(in: end)
            recordExit(end)
            reportMissingReturn(body)
            if collectsExits, muted == 0 { exitJoin = JavaFlowState.join(exitJoin, end) }
        }
        reportDeadStores()
    }

    /// A body that can complete normally falls off its closing brace: for a method with a result type that is javac's
    /// `missing return statement`, reported where javac reports it. Silent whenever the analysis may disagree with
    /// javac about what completes (`uncertainCompletion`): a loop condition that could be a constant expression, or a
    /// pattern switch with no `default`, which javac requires to be exhaustive.
    private func reportMissingReturn(_ body: SyntaxNode) {
        guard enabled.contains(.missingReturnStatement), !uncertainCompletion, muted == 0,
              let method = body.parent, method.type == "method_declaration",
              let result = method.child(byFieldName: "type"), result.type != "void_type",
              let brace = body.children.last, brace.type == "}" else { return }
        report(.missingReturnStatement, "Missing return statement", at: brace, isFact: false)
    }

    // MARK: Reporting

    private func report(_ rule: JavaInspectionRule, _ message: String, at node: SyntaxNode, severity: JavaInspection.Severity? = nil, isFact: Bool = true) {
        guard enabled.contains(rule), !isFact || muted == 0, reported.insert("\(rule.code)@\(node.startByte)").inserted else { return }
        var inspection = JavaInspectionSupport.inspection(rule, message: message, node: node)
        if let severity { inspection = inspection.withSeverity(severity) }
        findings.append(inspection)
    }

    private func tick() {
        steps += 1
        if steps > Self.maxSteps || depth > Self.maxDepth || !JavaStackSpace.hasRoom() { aborted = true }
    }

    private func key(of identifier: SyntaxNode) -> Int? {
        table.localOfUse[identifier.byteRange]?.lowerBound
    }

    private func isLocalIdentifier(_ node: SyntaxNode) -> Int? {
        let inner = node.unparenthesized
        return inner.type == "identifier" ? key(of: inner) : nil
    }

    private var facts: JavaFlowFileFacts { context.tree.declarationCache.flowFacts }

    private lazy var fieldKeys: Set<Int> = facts.fieldKeys(root: context.tree.rootNode)

    /// The field a bare name or `this.name` stands for. Fields are tracked like locals inside one body, but only
    /// from what this body itself assigns, and every call forgets them (a call can write any field).
    private func fieldKey(of node: SyntaxNode) -> Int? {
        let inner = node.unparenthesized
        switch inner.type {
        case "identifier":
            return key(of: inner) == nil && !table.localIdentifiers.contains(inner.byteRange) ? JavaFlowFileFacts.fieldKey(of: inner) : nil
        case "field_access":
            return JavaFlowFileFacts.fieldKey(ofThisAccess: inner)
        default:
            return nil
        }
    }

    /// What annotations promise at the start of a body: a `@Nullable` parameter may be null until it is checked, a
    /// `@NonNull` one is not, and an annotated field is what its annotation says. The author wrote these, so unlike a
    /// guess they survive calls (`forgettingFields`).
    private func seedAnnotated(parametersOf body: SyntaxNode, into state: inout JavaFlowState) {
        for (key, promise) in annotatedFields {
            state.values[key] = JavaFlowValue(nullness: promise)
            if promise == .nullable { annotatedNullableKeys.insert(key) }
        }
        guard let method = body.parent, method.type == "method_declaration" || method.type == "constructor_declaration",
              let list = method.child(byFieldName: "parameters") else { return }
        for parameter in JavaSyntaxLists.parameters(list) {
            guard let promise = JavaNullAnnotations.parameterNullness(of: parameter, packageDefault: facts.packageDefault),
                  let name = parameter.child(byFieldName: "name") ?? parameter.firstNamedChild(ofType: "variable_declarator")?.child(byFieldName: "name")
            else { continue }
            state.values[name.startByte] = JavaFlowValue(nullness: promise)
            if promise == .nullable { annotatedNullableKeys.insert(name.startByte) }
            // `if (p == null)` against a `@NonNull` parameter is defensive on purpose, not a redundant check.
            if promise == .nonNull { annotatedNonNullParameters.insert(name.startByte) }
        }
    }

    private lazy var annotatedFields: [Int: JavaNullness] = facts.annotatedFieldNullness(root: context.tree.rootNode)
    private var annotatedNonNullParameters = Set<Int>()
    /// Keys an annotation made `@Nullable` at the start of the body. Handing one to a call clears it: the callee may be the
    /// guard (`StringUtils.hasLength(text)`, `Assert.notNull(text)`), and its contract is not visible from here.
    private var annotatedNullableKeys = Set<Int>()
    /// Set on the analyzer that summarises a callee: the join of the states at every normal return.
    private var collectsExits = false
    private(set) var exitJoin: JavaFlowState?
    /// A `return` inside a `try` with `finally`: cleanup the analysis does not see runs after it.
    private(set) var exitTainted = false

    /// A call may run code that assigns any field of this object. A `@NonNull` field stays non-null, since that is the
    /// promise every assignment is held to; what a check showed about a `@Nullable` one does not outlive the call, and
    /// it goes back to unknown rather than to "may be null" (which would warn about every use after a call).
    private func forgettingFields(_ state: JavaFlowState) -> JavaFlowState {
        var copy = state
        for key in state.values.keys where fieldKeys.contains(key) {
            if annotatedFields[key] == .nonNull { copy.values[key] = JavaFlowValue(nullness: .nonNull) } else { copy.values.removeValue(forKey: key) }
        }
        return copy
    }

    // MARK: Subtree summaries

    /// The locals assigned anywhere under `node`, and every local mentioned there.
    private func summary(of node: SyntaxNode) -> (assigned: Set<Int>, used: Set<Int>) {
        var assigned = Set<Int>()
        var used = Set<Int>()
        var stack = [node]
        while let current = stack.popLast() {
            switch current.type {
            case "identifier":
                if let key = key(of: current) { used.insert(key) }
            case "assignment_expression":
                if let left = current.child(byFieldName: "left"), let key = isLocalIdentifier(left) ?? fieldKey(of: left) { assigned.insert(key) }
            case "update_expression":
                if let operand = current.namedChild(at: 0), let key = isLocalIdentifier(operand) ?? fieldKey(of: operand) { assigned.insert(key) }
            case "method_invocation", "object_creation_expression", "explicit_constructor_invocation":
                assigned.formUnion(fieldKeys)
            default:
                break
            }
            stack.append(contentsOf: current.namedChildren)
        }
        return (assigned, used)
    }

    /// Forget the assigned locals, and stop tracking resources that the subtree touches.
    private func widened(_ state: JavaFlowState, for node: SyntaxNode) -> JavaFlowState {
        let (assigned, used) = summary(of: node)
        return clearingResources(forget(state, assigned), keys: used)
    }

    private func clearingResources(_ state: JavaFlowState, keys: Set<Int>) -> JavaFlowState {
        var copy = state
        for key in keys {
            if copy.values[key]?.resource != JavaResourceState.none { copy.values[key]?.resource = JavaResourceState.none }
            // A loop, handler or closure that mentions the local may read it: its stores are no longer provably dead.
            if let stores = copy.unread.removeValue(forKey: key) { liveStores.formUnion(stores) }
        }
        return copy
    }

    private func hasLocal(_ node: SyntaxNode) -> Bool {
        var stack = [node]
        while let current = stack.popLast() {
            if current.type == "identifier", key(of: current) != nil { return true }
            stack.append(contentsOf: current.namedChildren)
        }
        return false
    }

    // MARK: Merging

    /// Joins the outcomes of alternative paths. A path the facts rule out does not contribute its
    /// state, but if it could complete, the result still can (as an unknown state).
    private func merge(_ outcomes: [(state: JavaFlowState?, feasible: Bool)]) -> JavaFlowState? {
        var joined: JavaFlowState?
        var completes = false
        for outcome in outcomes {
            guard let state = outcome.state else { continue }
            completes = true
            if outcome.feasible { joined = JavaFlowState.join(joined, state) }
        }
        if let joined { return joined }
        return completes ? JavaFlowState() : nil
    }

    private func execMuted(_ node: SyntaxNode, _ state: JavaFlowState, muted isMuted: Bool) -> JavaFlowState? {
        if isMuted { muted += 1 }
        defer { if isMuted { muted -= 1 } }
        return exec(node, state)
    }

    // MARK: Statements

    private func execStatements(_ nodes: [SyntaxNode], _ state: JavaFlowState) -> JavaFlowState? {
        var current: JavaFlowState? = state
        var flaggedUnreachable = false
        for statement in nodes where !statement.isComment {
            guard let live = current else {
                if !flaggedUnreachable {
                    flaggedUnreachable = true
                    report(.unreachableCode, "Unreachable statement", at: statement, isFact: false)
                }
                continue
            }
            current = exec(statement, live)
            if aborted { return nil }
        }
        return current
    }

    private func exec(_ node: SyntaxNode, _ state: JavaFlowState) -> JavaFlowState? {
        tick()
        guard !aborted else { return nil }
        depth += 1
        defer { depth -= 1 }
        switch node.type {
        case "block":
            return execStatements(node.namedChildren, state)
        case "expression_statement":
            var next = state
            for child in node.namedChildren { _ = eval(child, &next) }
            return next
        case "local_variable_declaration":
            var next = state
            execDeclaration(node, &next)
            return next
        case "if_statement":
            return execIf(node, state)
        case "while_statement":
            return execWhile(node, state)
        case "do_statement":
            return execDo(node, state)
        case "for_statement":
            return execFor(node, state)
        case "enhanced_for_statement":
            return execForEach(node, state)
        case "switch_expression", "switch_statement":
            return execSwitch(node, state)
        case "try_statement", "try_with_resources_statement":
            return execTry(node, state)
        case "synchronized_statement":
            var next = state
            if let lock = node.firstNamedChild(ofType: "parenthesized_expression") { receiver(lock, &next) }
            // Another thread may have run before the monitor was taken, and after it is released: what was known
            // about a field outside is not known inside (double-checked locking), nor after.
            next = forgettingFields(next)
            guard let body = node.child(byFieldName: "body") else { return next }
            return exec(body, next).map(forgettingFields)
        case "labeled_statement":
            let label = node.firstNamedChild(ofType: "identifier")?.text
            guard let inner = node.namedChildren.last(where: { $0.type != "identifier" && !$0.isComment }) else { return state }
            let frame = Frame(label: label)
            frames.append(frame)
            let out = exec(inner, state)
            frames.removeLast()
            return merge([(out, true), (frame.breaks, frame.broken)])
        case "return_statement":
            var next = state
            for child in node.namedChildren { _ = eval(child, &next) }
            if collectsExits, muted == 0 {
                if protectedExits > 0 { exitTainted = true } else { exitJoin = JavaFlowState.join(exitJoin, next) }
            }
            if protectedExits == 0 {
                checkLeaks(in: next)
                recordExit(next)
            } else {
                // A `finally` may still read it.
                var cleared = next
                cleared.unread = [:]
                recordExit(cleared)
            }
            return nil
        case "throw_statement", "yield_statement":
            var next = state
            for child in node.namedChildren { _ = eval(child, &next) }
            return nil
        case "break_statement":
            let label = node.firstNamedChild(ofType: "identifier")?.text
            let target = label != nil ? frames.last { $0.label == label } : frames.last { $0.isLoop || $0.isSwitch }
            if let target {
                target.broken = true
                target.breaks = JavaFlowState.join(target.breaks, state)
            }
            return nil
        case "continue_statement":
            let label = node.firstNamedChild(ofType: "identifier")?.text
            if label == nil {
                frames.last { $0.isLoop }?.continued = true
            } else {
                for frame in frames where frame.isLoop { frame.continued = true }
            }
            return nil
        case "assert_statement":
            var scratch = state
            for child in node.namedChildren { _ = eval(child, &scratch) }
            return state
        case "explicit_constructor_invocation":
            var next = state
            for child in node.namedChildren { _ = eval(child, &next) }
            return next
        case "class_declaration", "interface_declaration", "enum_declaration", "record_declaration":
            return state
        default:
            var next = state
            for child in node.namedChildren where !child.isComment { _ = eval(child, &next) }
            return next
        }
    }

    private func execDeclaration(_ node: SyntaxNode, _ state: inout JavaFlowState) {
        for declarator in node.namedChildren(ofType: "variable_declarator") {
            guard let name = declarator.child(byFieldName: "name") else { continue }
            let key = name.startByte
            guard let value = declarator.child(byFieldName: "value") else {
                state.values.removeValue(forKey: key)
                state.unread.removeValue(forKey: key)
                continue
            }
            var result = eval(value, &state)
            result.resource = JavaResourceState.none
            if isCloseableCreation(value) {
                result.resource = .open
                resourceNodes[key] = name
            }
            state.values[key] = result
            recordStore(key: key, name: name.text, value: value, isInitializer: true, &state)
        }
    }

    private func execIf(_ node: SyntaxNode, _ state: JavaFlowState) -> JavaFlowState? {
        guard let conditionNode = node.child(byFieldName: "condition"), let consequence = node.child(byFieldName: "consequence") else { return state }
        let c = cond(conditionNode, state)
        let thenOut = execMuted(consequence, c.whenTrue ?? c.whenFalse ?? state, muted: c.whenTrue == nil)
        let elseOut: JavaFlowState?
        if let alternative = node.child(byFieldName: "alternative") {
            elseOut = execMuted(alternative, c.whenFalse ?? c.whenTrue ?? state, muted: c.whenFalse == nil)
        } else {
            elseOut = c.whenFalse ?? JavaFlowState()
        }
        return merge([(thenOut, c.whenTrue != nil), (elseOut, c.whenFalse != nil)])
    }

    private func isInfinite(_ condition: SyntaxNode?) -> Bool {
        guard let condition else { return true }
        let inner = condition.unparenthesized
        if inner.type == "true" { return true }
        // javac ends the loop's reachability on any constant expression (JLS 15.29) that is true, not only the
        // literal. This analysis folds the literal alone, so a condition that could be constant makes
        // "can complete normally" unreliable for the method.
        if conditionMayBeConstant(inner) { uncertainCompletion = true }
        return false
    }

    /// True unless the condition certainly is not a constant expression: a call, an assignment, `new`, an array
    /// access, `this`, `instanceof` or a non-`final` local makes it one. A name that might be a constant variable
    /// (a field, a `final` local) or a literal-only expression keeps the answer open.
    private func conditionMayBeConstant(_ condition: SyntaxNode) -> Bool {
        var stack = [condition]
        while let node = stack.popLast() {
            switch node.type {
            case "method_invocation", "assignment_expression", "update_expression", "object_creation_expression",
                 "array_access", "array_creation_expression", "lambda_expression", "instanceof_expression", "switch_expression", "this":
                return false
            case "identifier":
                if key(of: node) != nil, !isFinalLocal(node) { return false }
            default:
                break
            }
            stack.append(contentsOf: node.namedChildren)
        }
        return true
    }

    private func isFinalLocal(_ use: SyntaxNode) -> Bool {
        guard let declaration = table.localOfUse[use.byteRange] else { return false }
        var node: SyntaxNode? = context.tree.node(atByteOffset: declaration.lowerBound)
        while let current = node {
            if current.type == "local_variable_declaration" || current.type == "formal_parameter" {
                return current.firstNamedChild(ofType: "modifiers")?.text.contains("final") == true
            }
            if current.type == "block" || current.type == "method_declaration" { return false }
            node = current.parent
        }
        return false
    }

    private func execWhile(_ node: SyntaxNode, _ state: JavaFlowState) -> JavaFlowState? {
        guard let conditionNode = node.child(byFieldName: "condition"), let body = node.child(byFieldName: "body") else { return state }
        let head = widened(state, for: node)
        let c = cond(conditionNode, head)
        let frame = Frame(isLoop: true)
        frames.append(frame)
        _ = execMuted(body, c.whenTrue ?? c.whenFalse ?? head, muted: c.whenTrue == nil)
        frames.removeLast()
        var outcomes: [(state: JavaFlowState?, feasible: Bool)] = []
        if !isInfinite(conditionNode) { outcomes.append((c.whenFalse ?? head, c.whenFalse != nil)) }
        outcomes.append((frame.breaks, frame.broken))
        return merge(outcomes)
    }

    private func execDo(_ node: SyntaxNode, _ state: JavaFlowState) -> JavaFlowState? {
        guard let conditionNode = node.child(byFieldName: "condition"), let body = node.child(byFieldName: "body") else { return state }
        let head = widened(state, for: node)
        let frame = Frame(isLoop: true)
        frames.append(frame)
        let bodyOut = exec(body, head)
        frames.removeLast()
        var outcomes: [(state: JavaFlowState?, feasible: Bool)] = []
        if let conditionState = bodyOut ?? (frame.continued ? head : nil) {
            let c = cond(conditionNode, conditionState)
            if !isInfinite(conditionNode) { outcomes.append((c.whenFalse ?? conditionState, c.whenFalse != nil)) }
        }
        outcomes.append((frame.breaks, frame.broken))
        return merge(outcomes)
    }

    private func execFor(_ node: SyntaxNode, _ state: JavaFlowState) -> JavaFlowState? {
        guard let body = node.child(byFieldName: "body") else { return state }
        // The header has three sections separated by `;`; `child(byFieldName:)` only returns the first node of a section.
        var sections: [[SyntaxNode]] = [[], [], []]
        var section = 0
        for child in node.children {
            if child.startByte >= body.startByte { break }
            if child.type == ";" { section = min(section + 1, 2); continue }
            guard child.isNamed, !child.isComment else { continue }
            sections[section].append(child)
            // A declaration carries its own `;`, which ends the init section.
            if section == 0, child.type == "local_variable_declaration" { section = 1 }
        }
        var entry = state
        for initializer in sections[0] {
            if initializer.type == "local_variable_declaration" { execDeclaration(initializer, &entry) } else { _ = eval(initializer, &entry) }
        }
        let head = widened(entry, for: node)
        let conditionNode = sections[1].first
        let c = conditionNode.map { cond($0, head) } ?? Condition(whenTrue: head, whenFalse: nil)
        let frame = Frame(isLoop: true)
        frames.append(frame)
        _ = execMuted(body, c.whenTrue ?? c.whenFalse ?? head, muted: c.whenTrue == nil)
        frames.removeLast()
        var outcomes: [(state: JavaFlowState?, feasible: Bool)] = []
        if !isInfinite(conditionNode) { outcomes.append((c.whenFalse ?? head, c.whenFalse != nil)) }
        outcomes.append((frame.breaks, frame.broken))
        return merge(outcomes)
    }

    private func execForEach(_ node: SyntaxNode, _ state: JavaFlowState) -> JavaFlowState? {
        guard let body = node.child(byFieldName: "body") else { return state }
        var entry = state
        if let value = node.child(byFieldName: "value") { receiver(value, &entry) }
        var head = widened(entry, for: node)
        if let name = node.child(byFieldName: "name") { head.values.removeValue(forKey: name.startByte) }
        let frame = Frame(isLoop: true)
        frames.append(frame)
        _ = exec(body, head)
        frames.removeLast()
        return merge([(head, true), (frame.breaks, frame.broken)])
    }

    private static let patternLabelTypes: Set<String> = ["pattern", "type_pattern", "record_pattern", "null_literal"]

    private static func hasPatternLabel(_ member: SyntaxNode) -> Bool {
        var stack = member.namedChildren(ofType: "switch_label")
        while let node = stack.popLast() {
            if patternLabelTypes.contains(node.type) { return true }
            stack.append(contentsOf: node.namedChildren)
        }
        return false
    }

    private func execSwitch(_ node: SyntaxNode, _ state: JavaFlowState) -> JavaFlowState? {
        var entry = state
        if let selector = node.child(byFieldName: "condition") { receiver(selector, &entry) }
        guard let block = node.child(byFieldName: "body") else { return entry }
        let frame = Frame(isSwitch: true)
        frames.append(frame)
        var hasDefault = false
        var outcomes: [(state: JavaFlowState?, feasible: Bool)] = []
        let members = block.namedChildren.filter { !$0.isComment }
        if members.contains(where: { $0.type == "switch_rule" }) {
            for rule in members where rule.type == "switch_rule" {
                if rule.firstNamedChild(ofType: "switch_label")?.children.contains(where: { $0.type == "default" }) == true { hasDefault = true }
                guard let body = rule.namedChildren.last(where: { $0.type != "switch_label" && !$0.isComment }) else {
                    outcomes.append((entry, true))
                    continue
                }
                outcomes.append((exec(body, entry), true))
            }
        } else {
            var fallThrough: JavaFlowState?
            for group in members where group.type == "switch_block_statement_group" {
                if group.namedChildren(ofType: "switch_label").contains(where: { $0.children.contains(where: { $0.type == "default" }) }) { hasDefault = true }
                let groupEntry = fallThrough.map { entry.joined(with: $0) } ?? entry
                fallThrough = execStatements(group.namedChildren.filter { $0.type != "switch_label" }, groupEntry)
            }
            outcomes.append((fallThrough, true))
        }
        frames.removeLast()
        if !hasDefault {
            outcomes.append((entry, true))
            // A switch over patterns or `case null` must be exhaustive, so with every arm leaving it cannot complete:
            // the fall-out path above is javac's only for the classic kinds of switch.
            if members.contains(where: Self.hasPatternLabel) { uncertainCompletion = true }
        }
        outcomes.append((frame.breaks, frame.broken))
        return merge(outcomes)
    }

    private func execTry(_ node: SyntaxNode, _ state: JavaFlowState) -> JavaFlowState? {
        var entry = state
        if let resources = node.child(byFieldName: "resources") {
            for resource in resources.namedChildren(ofType: "resource") {
                if let value = resource.child(byFieldName: "value") { _ = eval(value, &entry) }
            }
        }
        let finallyBlock = node.firstNamedChild(ofType: "finally_clause")?.firstNamedChild(ofType: "block")
        let isProtected = finallyBlock != nil || node.type == "try_with_resources_statement"
        guard let body = node.child(byFieldName: "body") else { return entry }
        let tryEffects = summary(of: body)
        let catches = node.namedChildren(ofType: "catch_clause")
        var exceptional = Set<Int>()
        exceptional.formUnion(tryEffects.assigned)
        var catchEffectsAssigned = Set<Int>()
        for clause in catches { catchEffectsAssigned.formUnion(summary(of: clause).assigned) }
        if isProtected { protectedExits += 1 }
        var outcomes: [(state: JavaFlowState?, feasible: Bool)] = [(exec(body, entry), true)]
        // An exception can leave the body after any statement, so what the body assigns or closes is unknown in a handler.
        let handlerEntry = clearingResources(forget(entry, exceptional), keys: tryEffects.used)
        for clause in catches {
            var catchEntry = handlerEntry
            if let parameter = clause.firstNamedChild(ofType: "catch_formal_parameter")?.child(byFieldName: "name") {
                catchEntry.values[parameter.startByte] = JavaFlowValue(nullness: .nonNull)
            }
            if let catchBody = clause.child(byFieldName: "body") { outcomes.append((exec(catchBody, catchEntry), true)) }
        }
        if isProtected { protectedExits -= 1 }
        let merged = merge(outcomes)
        guard let finallyBlock else { return merged }
        // Findings come from a run on the cautious entry state; the state after the statement from a run on the merged one.
        let finallyEntry = clearingResources(forget(entry, exceptional.union(catchEffectsAssigned)), keys: tryEffects.used)
        guard exec(finallyBlock, finallyEntry) != nil else { return nil }
        guard let merged else { return nil }
        muted += 1
        defer { muted -= 1 }
        return exec(finallyBlock, merged)
    }

    // MARK: Resources

    private func isCloseableCreation(_ node: SyntaxNode) -> Bool {
        let inner = node.unparenthesized
        guard inner.type == "object_creation_expression", inner.firstNamedChild(ofType: "class_body") == nil,
              let type = inner.child(byFieldName: "type") else { return false }
        let name = JavaDeclaredTypes.simpleName(of: type)
        guard Self.closeableTypes.contains(name) else { return false }
        // `new Scanner(System.in)` must not be closed.
        if name == "Scanner", inner.child(byFieldName: "arguments")?.text.contains("System.in") == true { return false }
        return true
    }

    /// A store is dead when some path overwrites it or leaves the method without reading it and
    /// no path reads it. Reads and anything the analysis stops following make a store live.
    private var liveStores = Set<JavaPendingStore>()
    private var overwrittenStores = Set<JavaPendingStore>()
    private var unreadAtExit = Set<JavaPendingStore>()

    private func recordExit(_ state: JavaFlowState) {
        guard muted == 0 else { return }
        for stores in state.unread.values { unreadAtExit.formUnion(stores) }
    }

    private func reportDeadStores() {
        guard enabled.contains(.unusedAssignment) else { return }
        let candidates = overwrittenStores.union(unreadAtExit.filter { !$0.isInitializer }).subtracting(liveStores)
        for store in candidates.sorted(by: { $0.range.lowerBound < $1.range.lowerBound }) {
            let message = overwrittenStores.contains(store)
                ? "The value assigned to '\(store.name)' is overwritten before it is used"
                : "The value assigned to '\(store.name)' is never used"
            guard reported.insert("\(JavaInspectionRule.unusedAssignment.code)@\(store.range.lowerBound)").inserted else { continue }
            findings.append(JavaInspectionSupport.inspection(
                .unusedAssignment, message: message, startByte: store.range.lowerBound, endByte: store.range.upperBound, tree: context.tree
            ))
        }
    }

    private func markRead(_ key: Int, _ state: inout JavaFlowState) {
        if let stores = state.unread.removeValue(forKey: key) { liveStores.formUnion(stores) }
    }

    private func recordStore(key: Int, name: String, value: SyntaxNode, isInitializer: Bool, _ state: inout JavaFlowState) {
        if muted == 0, let previous = state.unread[key] { overwrittenStores.formUnion(previous) }
        state.unread[key] = [JavaPendingStore(range: value.byteRange, name: name, isInitializer: isInitializer)]
    }

    /// Forgets the locals' values and pending stores; the stores count as live since nobody follows them.
    private func forget(_ state: JavaFlowState, _ keys: Set<Int>) -> JavaFlowState {
        for key in keys { if let stores = state.unread[key] { liveStores.formUnion(stores) } }
        return state.havoc(keys)
    }

    private func checkLeaks(in state: JavaFlowState) {
        guard enabled.contains(.resourceNotClosed), muted == 0 else { return }
        for (key, value) in state.values where value.resource == .open || value.resource == .mixed {
            guard let node = resourceNodes[key], leaksReported.insert(key).inserted else { continue }
            let message = value.resource == .open
                ? "Resource '\(node.text)' is not closed"
                : "Resource '\(node.text)' is not closed on every path"
            report(.resourceNotClosed, message, at: node)
        }
    }

    // MARK: Conditions

    private func describe(_ node: SyntaxNode) -> String {
        let text = node.text.split(whereSeparator: { $0.isNewline }).joined(separator: " ")
        return text.count > 60 ? String(text.prefix(57)) + "..." : text
    }

    private func reportConstant(_ node: SyntaxNode, _ value: Bool, isNullCheck: Bool) {
        if isNullCheck, node.namedChildren.contains(where: { child in isLocalIdentifier(child).map(annotatedNonNullParameters.contains) ?? false }) {
            return
        }
        let rule: JavaInspectionRule = isNullCheck ? .redundantNullCheck : .constantConditionFlow
        report(rule, "Condition '\(describe(node))' is always \(value)", at: node)
    }

    private func cond(_ raw: SyntaxNode, _ state: JavaFlowState) -> Condition {
        tick()
        guard !aborted else { return Condition(whenTrue: state, whenFalse: state) }
        depth += 1
        defer { depth -= 1 }
        let node = raw.unparenthesized
        switch node.type {
        case "true":
            return Condition(whenTrue: state, whenFalse: nil)
        case "false":
            return Condition(whenTrue: nil, whenFalse: state)
        case "unary_expression":
            if node.text.hasPrefix("!"), let operand = node.namedChild(at: 0) {
                let inner = cond(operand, state)
                return Condition(whenTrue: inner.whenFalse, whenFalse: inner.whenTrue)
            }
        case "binary_expression":
            if let result = binaryCondition(node, state) { return result }
        case "instanceof_expression":
            var scratch = state
            guard let left = node.child(byFieldName: "left") else { break }
            if let key = isLocalIdentifier(left) ?? fieldKey(of: left) {
                markRead(key, &scratch)
                var narrowed = scratch
                narrowed.values[key, default: JavaFlowValue()].nullness = .nonNull
                return Condition(whenTrue: narrowed, whenFalse: scratch)
            }
            _ = eval(left, &scratch)
            return Condition(whenTrue: scratch, whenFalse: scratch)
        default:
            break
        }
        var scratch = state
        let value = eval(node, &scratch)
        if case .bool(let result)? = value.constant {
            if hasLocal(node) { reportConstant(node, result, isNullCheck: false) }
            return result ? Condition(whenTrue: scratch, whenFalse: nil) : Condition(whenTrue: nil, whenFalse: scratch)
        }
        if let narrowed = contractCondition(node, after: scratch) { return narrowed }
        return Condition(whenTrue: scratch, whenFalse: scratch)
    }

    private func binaryCondition(_ node: SyntaxNode, _ state: JavaFlowState) -> Condition? {
        guard let op = node.operatorText, let left = node.child(byFieldName: "left"), let right = node.child(byFieldName: "right") else { return nil }
        switch op {
        case "&&":
            let a = cond(left, state)
            guard let afterLeft = a.whenTrue else { return Condition(whenTrue: nil, whenFalse: a.whenFalse) }
            let b = cond(right, afterLeft)
            return Condition(whenTrue: b.whenTrue, whenFalse: JavaFlowState.join(a.whenFalse, b.whenFalse))
        case "||":
            let a = cond(left, state)
            guard let afterLeft = a.whenFalse else { return Condition(whenTrue: a.whenTrue, whenFalse: nil) }
            let b = cond(right, afterLeft)
            return Condition(whenTrue: JavaFlowState.join(a.whenTrue, b.whenTrue), whenFalse: b.whenFalse)
        case "==", "!=":
            let isEquality = op == "=="
            let leftIsNull = left.unparenthesized.type == "null_literal"
            let rightIsNull = right.unparenthesized.type == "null_literal"
            guard leftIsNull != rightIsNull else { return comparison(node, op: op, left: left, right: right, state) }
            return nullCheck(node, subject: leftIsNull ? right : left, isEquality: isEquality, state)
        case "<", ">", "<=", ">=":
            return comparison(node, op: op, left: left, right: right, state)
        default:
            return nil
        }
    }

    private func nullCheck(_ node: SyntaxNode, subject: SyntaxNode, isEquality: Bool, _ state: JavaFlowState) -> Condition {
        var scratch = state
        var target = subject.unparenthesized
        // `(line = reader.readLine()) != null`: run the assignment, then judge the variable.
        if target.type == "assignment_expression", target.operatorText == "=", let left = target.child(byFieldName: "left"),
           left.type == "identifier" || left.type == "field_access" {
            _ = eval(target, &scratch)
            target = left
        }
        guard target.type == "identifier" || target.type == "field_access", let key = isLocalIdentifier(target) ?? fieldKey(of: target) else {
            _ = eval(target, &scratch)
            return Condition(whenTrue: scratch, whenFalse: scratch)
        }
        markRead(key, &scratch)
        let known = scratch.values[key]?.nullness ?? .unknown
        var nullState = scratch
        nullState.values[key, default: JavaFlowValue()].nullness = .null
        nullState.values[key]?.constant = nil
        var nonNullState = scratch
        nonNullState.values[key, default: JavaFlowValue()].nullness = .nonNull
        switch known {
        case .null:
            reportConstant(node, isEquality, isNullCheck: true)
            return isEquality ? Condition(whenTrue: nullState, whenFalse: nil) : Condition(whenTrue: nil, whenFalse: nullState)
        case .nonNull:
            reportConstant(node, !isEquality, isNullCheck: true)
            return isEquality ? Condition(whenTrue: nil, whenFalse: nonNullState) : Condition(whenTrue: nonNullState, whenFalse: nil)
        default:
            return isEquality ? Condition(whenTrue: nullState, whenFalse: nonNullState) : Condition(whenTrue: nonNullState, whenFalse: nullState)
        }
    }

    private func comparison(_ node: SyntaxNode, op: String, left: SyntaxNode, right: SyntaxNode, _ state: JavaFlowState) -> Condition {
        var scratch = state
        let a = eval(left, &scratch)
        let b = eval(right, &scratch)
        if let result = Self.fold(op, a.constant, b.constant) {
            if hasLocal(node) { reportConstant(node, result, isNullCheck: false) }
            return result ? Condition(whenTrue: scratch, whenFalse: nil) : Condition(whenTrue: nil, whenFalse: scratch)
        }
        return Condition(whenTrue: scratch, whenFalse: scratch)
    }

    private static func fold(_ op: String, _ a: JavaFlowConstant?, _ b: JavaFlowConstant?) -> Bool? {
        switch (a, b) {
        case (.int(let x)?, .int(let y)?):
            switch op {
            case "==": return x == y
            case "!=": return x != y
            case "<": return x < y
            case ">": return x > y
            case "<=": return x <= y
            case ">=": return x >= y
            default: return nil
            }
        case (.bool(let x)?, .bool(let y)?):
            switch op {
            case "==": return x == y
            case "!=": return x != y
            default: return nil
            }
        default:
            return nil
        }
    }

    // MARK: Expressions

    /// Evaluates a receiver (`x.f`, `x.m()`, `x[i]`, a `for` source): a null local there is a bug.
    private func receiver(_ raw: SyntaxNode, _ state: inout JavaFlowState) {
        let node = raw.unparenthesized
        if node.type == "method_invocation" {
            checkReceiver(call: node, value: eval(node, &state))
            return
        }
        if let field = fieldKey(of: node), key(of: node) == nil {
            let known = state.values[field]?.nullness ?? .unknown
            let label = node.type == "identifier" ? node.text : "this.\(node.child(byFieldName: "field")?.text ?? "")"
            switch known {
            case .null: report(.nullDereference, "Field '\(label)' is always null here: this throws a NullPointerException", at: node)
            case .nullable: report(.nullableDereference, "Field '\(label)' may be null here", at: node)
            default: break
            }
            if known != .unknown { state.values[field]?.nullness = .nonNull }
            return
        }
        guard node.type == "identifier", let key = key(of: node) else {
            let value = eval(node, &state)
            // A field another class declares `@Nullable` (a verdict the prepass read from its stub).
            if value.fromCall, value.nullness == .nullable, node.type == "field_access" || node.type == "identifier" {
                report(.nullableDereference, "Field '\(node.text)' may be null here", at: node)
            }
            return
        }
        markRead(key, &state)
        guard let value = state.values[key] else { return }
        switch value.nullness {
        case .null:
            report(.nullDereference, "Variable '\(node.text)' is always null here: this throws a NullPointerException", at: node)
        case .nullable:
            report(.nullableDereference, "Variable '\(node.text)' may be null here", at: node)
        default:
            break
        }
        state.values[key]?.nullness = .nonNull
    }

    /// A call used as a receiver: what it returns is dereferenced.
    private func checkReceiver(call node: SyntaxNode, value: JavaFlowValue) {
        let name = node.child(byFieldName: "name")?.text ?? "method"
        switch value.nullness {
        case .null: report(.nullDereference, "Method '\(name)' always returns null here: this throws a NullPointerException", at: node)
        case .nullable:
            // `if (getX() != null) { getX().use(); }`: the same call, checked earlier in this body.
            if !checkedCallTexts.contains(Self.normalized(node.text)) {
                report(.nullableDereference, "Method '\(name)' may return null here", at: node)
            }
        default: break
        }
    }

    /// A chain (`a.b().c().d()`) is evaluated link by link from its innermost call, not by recursing into each
    /// receiver, so a long chain can't overflow the stack.
    private func evalChain(_ node: SyntaxNode, _ state: inout JavaFlowState) -> JavaFlowValue {
        var links = [node]
        while let object = links.last?.child(byFieldName: "object")?.unparenthesized, object.type == "method_invocation" {
            links.append(object)
        }
        var value: JavaFlowValue?
        for link in links.reversed() {
            tick()
            guard !aborted else {
                return JavaFlowValue()
            }
            value = evalInvocation(link, &state, chained: value)
        }
        return value ?? JavaFlowValue()
    }

    private func intLiteral(_ text: String) -> Int? {
        let digits = text.replacingOccurrences(of: "_", with: "")
        guard let value = Int(digits), value <= Int(Int32.max) else { return nil }
        return value
    }

    private func eval(_ node: SyntaxNode, _ state: inout JavaFlowState) -> JavaFlowValue {
        tick()
        guard !aborted else { return JavaFlowValue() }
        depth += 1
        defer { depth -= 1 }
        switch node.type {
        case "null_literal":
            return JavaFlowValue(nullness: .null)
        case "string_literal", "character_literal", "text_block", "floating_point_literal", "decimal_floating_point_literal":
            return JavaFlowValue(nullness: .nonNull)
        case "true":
            return JavaFlowValue(nullness: .nonNull, constant: .bool(true))
        case "false":
            return JavaFlowValue(nullness: .nonNull, constant: .bool(false))
        case "decimal_integer_literal":
            return JavaFlowValue(nullness: .nonNull, constant: intLiteral(node.text).map { .int($0) })
        case "parenthesized_expression":
            guard let inner = node.namedChild(at: 0) else { return JavaFlowValue() }
            return eval(inner, &state)
        case "identifier":
            if key(of: node) == nil, let field = fieldKey(of: node) {
                return state.values[field].map { JavaFlowValue(nullness: $0.nullness, constant: $0.constant) } ?? JavaFlowValue()
            }
            if key(of: node) == nil, let promised = promisedFieldValue(node, nameNode: node) { return promised }
            if let key = key(of: node) { markRead(key, &state) }
            guard let key = key(of: node), var value = state.values[key] else { return JavaFlowValue() }
            // Used as a value: it may be stored or passed on, so nobody can say it is still ours to close.
            state.values[key]?.resource = JavaResourceState.none
            value.resource = JavaResourceState.none
            return value
        case "assignment_expression":
            return evalAssignment(node, &state)
        case "update_expression":
            if let operand = node.namedChild(at: 0), let key = isLocalIdentifier(operand) {
                markRead(key, &state)
                state.values.removeValue(forKey: key)
            } else if let operand = node.namedChild(at: 0) {
                if let field = fieldKey(of: operand) { state.values.removeValue(forKey: field) }
                _ = eval(operand, &state)
            }
            return JavaFlowValue()
        case "method_invocation":
            return evalChain(node, &state)
        case "field_access":
            if let field = fieldKey(of: node) {
                return state.values[field].map { JavaFlowValue(nullness: $0.nullness, constant: $0.constant) } ?? JavaFlowValue()
            }
            if let object = node.child(byFieldName: "object") { receiver(object, &state) }
            if let promised = promisedFieldValue(node, nameNode: node.child(byFieldName: "field")) { return promised }
            return JavaFlowValue()
        case "array_access":
            if let array = node.child(byFieldName: "array") { receiver(array, &state) }
            if let index = node.child(byFieldName: "index") { _ = eval(index, &state) }
            return JavaFlowValue()
        case "object_creation_expression":
            for child in node.namedChildren {
                if child.type == "class_body" {
                    state = clearingResources(state, keys: summary(of: child).used)
                } else if child.type == "argument_list" {
                    let nonNull = nonNullParameters(ofCreation: node)
                    var position = 0
                    for argument in child.namedChildren {
                        let passed = eval(argument, &state)
                        if !argument.isComment {
                            if let parameter = nonNull?[position] { checkNonNullArgument(argument, value: passed, parameter: parameter) }
                            position += 1
                        }
                    }
                } else if child.type != "type_identifier", child.type != "generic_type", child.type != "scoped_type_identifier" {
                    _ = eval(child, &state)
                }
            }
            state = forgettingFields(state)
            return JavaFlowValue(nullness: .nonNull)
        case "argument_list", "array_initializer", "dimensions_expr", "array_creation_expression", "element_value_array_initializer":
            for child in node.namedChildren { _ = eval(child, &state) }
            return node.type == "array_creation_expression" ? JavaFlowValue(nullness: .nonNull) : JavaFlowValue()
        case "binary_expression":
            return evalBinary(node, &state)
        case "unary_expression":
            guard let operand = node.namedChild(at: 0) else { return JavaFlowValue() }
            let value = eval(operand, &state)
            if node.text.hasPrefix("!"), case .bool(let b)? = value.constant { return JavaFlowValue(nullness: .nonNull, constant: .bool(!b)) }
            if node.text.hasPrefix("-"), case .int(let n)? = value.constant { return JavaFlowValue(nullness: .nonNull, constant: .int(-n)) }
            return JavaFlowValue()
        case "ternary_expression":
            guard let condition = node.child(byFieldName: "condition"), let yes = node.child(byFieldName: "consequence"),
                  let no = node.child(byFieldName: "alternative") else { return JavaFlowValue() }
            let c = cond(condition, state)
            var yesState = c.whenTrue ?? c.whenFalse ?? state
            var noState = c.whenFalse ?? c.whenTrue ?? state
            if c.whenTrue == nil { muted += 1 }
            let yesValue = eval(yes, &yesState)
            if c.whenTrue == nil { muted -= 1 }
            if c.whenFalse == nil { muted += 1 }
            let noValue = eval(no, &noState)
            if c.whenFalse == nil { muted -= 1 }
            state = clearingResources(forget(state, summary(of: node).assigned), keys: summary(of: node).used)
            // An arm the condition rules out is never taken: `true ? "a" : null` is `"a"`.
            if c.whenTrue == nil, c.whenFalse != nil { return noValue }
            if c.whenFalse == nil, c.whenTrue != nil { return yesValue }
            return Self.conditionalValue(yesValue, noValue)
        case "cast_expression":
            guard let value = node.child(byFieldName: "value") else { return JavaFlowValue() }
            var result = eval(value, &state)
            result.constant = nil
            return result
        case "instanceof_expression":
            _ = cond(node, state)
            return JavaFlowValue(nullness: .nonNull)
        case "lambda_expression", "method_reference", "switch_expression":
            let effects = summary(of: node)
            state = clearingResources(forget(state, effects.assigned), keys: effects.used)
            return node.type == "switch_expression" ? JavaFlowValue() : JavaFlowValue(nullness: .nonNull)
        case "class_body":
            state = clearingResources(state, keys: summary(of: node).used)
            return JavaFlowValue()
        default:
            for child in node.namedChildren where !child.isComment { _ = eval(child, &state) }
            return JavaFlowValue()
        }
    }

    /// What `c ? a : b` is when both arms can run. A plain join says "unknown" for a null arm next to an unknown one, which is
    /// right for a variable assigned on two paths that later conditions may correlate with, but an arm that is *certainly*
    /// null (`null`, or a local known to be) is taken exactly when the condition holds, so the result may be null whatever
    /// the other arm is. An arm that is only *maybe* null stays a plain join: it is a method's inferred summary or a branch
    /// result, and the condition often rules the null out (`isArray() ? elementType() : this`, where `elementType()` returns
    /// null only for a non-array: the sweep of `java.base` found three such false positives).
    private static func conditionalValue(_ yes: JavaFlowValue, _ no: JavaFlowValue) -> JavaFlowValue {
        var joined = yes.joined(with: no)
        if joined.nullness == .unknown, yes.nullness == .null || no.nullness == .null {
            joined.nullness = .nullable
            joined.fromCall = false
        }
        return joined
    }

    private func evalAssignment(_ node: SyntaxNode, _ state: inout JavaFlowState) -> JavaFlowValue {
        guard let left = node.child(byFieldName: "left"), let right = node.child(byFieldName: "right") else { return JavaFlowValue() }
        let op = node.operatorText ?? "="
        let target = left.unparenthesized
        if target.type == "identifier", let key = key(of: target) {
            var value = eval(right, &state)
            if op != "=" {
                markRead(key, &state)
                state.values.removeValue(forKey: key)
                return JavaFlowValue()
            }
            recordStore(key: key, name: target.text, value: right, isInitializer: false, &state)
            value.resource = JavaResourceState.none
            if isCloseableCreation(right) {
                value.resource = .open
                resourceNodes[key] = resourceNodes[key] ?? target
            }
            state.values[key] = value
            value.resource = JavaResourceState.none
            return value
        }
        if let field = fieldKey(of: target) {
            let value = eval(right, &state)
            if op == "=" {
                state.values[field] = JavaFlowValue(nullness: value.nullness, constant: value.constant)
                // Evaluating the right side may have called out; the store itself is the last word.
            } else {
                state.values.removeValue(forKey: field)
            }
            return JavaFlowValue()
        }
        switch target.type {
        case "field_access":
            if let object = target.child(byFieldName: "object") { receiver(object, &state) }
        case "array_access":
            if let array = target.child(byFieldName: "array") { receiver(array, &state) }
            if let index = target.child(byFieldName: "index") { _ = eval(index, &state) }
        default:
            break
        }
        _ = eval(right, &state)
        return JavaFlowValue()
    }

    /// - Parameter chained: the value of the receiver, when it is a call that was already evaluated.
    private func evalInvocation(_ node: SyntaxNode, _ state: inout JavaFlowState, chained: JavaFlowValue?) -> JavaFlowValue {
        if let object = node.child(byFieldName: "object"), let chained, object.unparenthesized.type == "method_invocation" {
            checkReceiver(call: object.unparenthesized, value: chained)
        } else if let object = node.child(byFieldName: "object") {
            let target = object.unparenthesized
            let arguments = node.child(byFieldName: "arguments")
            if target.type == "identifier", let key = key(of: target) {
                receiver(target, &state)
                if node.child(byFieldName: "name")?.text == "close", JavaSyntaxLists.count(arguments) == 0,
                   let resource = state.values[key]?.resource, resource == .open || resource == .mixed {
                    state.values[key]?.resource = .closed
                }
            } else {
                receiver(target, &state)
            }
        }
        var passedValues: [JavaFlowValue] = []
        if let arguments = node.child(byFieldName: "arguments") {
            let nonNull = nonNullParameters(ofCall: node)
            var position = 0
            for argument in arguments.namedChildren {
                let passed = eval(argument, &state)
                if !argument.isComment {
                    passedValues.append(passed)
                    if let parameter = nonNull?[position] { checkNonNullArgument(argument, value: passed, parameter: parameter) }
                    position += 1
                }
                if !annotatedNullableKeys.isEmpty {
                    let passed = argument.unparenthesized
                    if let key = isLocalIdentifier(passed) ?? fieldKey(of: passed), annotatedNullableKeys.contains(key) {
                        state.values.removeValue(forKey: key)
                    }
                }
                // A local that holds a method's maybe-null answer, handed to a call: the callee may be the guard.
                if let local = isLocalIdentifier(argument.unparenthesized), let held = state.values[local],
                   held.fromCall, held.nullness == .nullable {
                    state.values.removeValue(forKey: local)
                }
            }
        }
        if let assertion = assertedCondition(of: node) {
            // `Assert.state(x != null, …)` throws when its condition is false, so afterwards the condition holds.
            if let narrowed = cond(assertion, state).whenTrue { state = narrowed }
            return JavaFlowValue()
        }
        if let contract = nullCheckContract(of: node) {
            // The call throws unless its argument is non-null, so afterwards it is.
            if let argument = node.child(byFieldName: "arguments")?.namedChildren.first(where: { !$0.isComment }),
               let key = isLocalIdentifier(argument) {
                state.values[key]?.nullness = .nonNull
            }
            state = forgettingFields(state)
            return JavaFlowValue(nullness: contract == .returnsArgument ? .nonNull : .unknown)
        }
        let contractResult = contract(ofCall: node).flatMap { applyContract($0, call: node, values: passedValues, &state) }
        let returned = facts.nullness(ofCall: node) ?? node.child(byFieldName: "name").flatMap { context.tree.declarationCache.calleeNullness(forCallAt: $0.startByte) }
        if let effect = effect(ofCall: node) {
            // A closed method of this file: it assigned exactly these fields, and what it left in them is known; every
            // other field is what it was.
            for key in effect.writes {
                if let after = effect.exit[key] {
                    state.values[key] = after
                } else if annotatedFields[key] == .nonNull {
                    state.values[key] = JavaFlowValue(nullness: .nonNull)
                } else {
                    state.values.removeValue(forKey: key)
                }
            }
        } else {
            state = forgettingFields(state)
        }
        if let contractResult { return contractResult }
        return returned.map { JavaFlowValue(nullness: $0, fromCall: $0 == .nullable) } ?? JavaFlowValue()
    }

    // MARK: @Contract

    /// This file's own declaration first, then what the prepass read from another file's or a library's stub.
    private func contract(ofCall call: SyntaxNode) -> JavaContract? {
        if let own = facts.contract(ofCall: call) { return own }
        guard JavaFlowContracts.enabled, let name = call.child(byFieldName: "name") else { return nil }
        return context.tree.declarationCache.callContract(forCallAt: name.startByte)
    }

    private func contractKey(of argument: SyntaxNode) -> Int? {
        let inner = argument.unparenthesized
        return isLocalIdentifier(inner) ?? fieldKey(of: inner)
    }

    /// What a `@Contract` of a method of this file says about one call: a clause `null -> fail` (or `false -> fail`, an
    /// assertion) holds on every path that returns, so the narrowing it implies applies afterwards; a clause that needs no
    /// argument (`-> new`, `_ -> !null`, `_ -> this`, `-> null`) or `!null -> !null` with a known non-null argument decides
    /// the result. Only what a clause states is used.
    private func applyContract(_ contract: JavaContract, call: SyntaxNode, values: [JavaFlowValue], _ state: inout JavaFlowState) -> JavaFlowValue? {
        let arguments = call.callArguments
        for clause in contract.clauses where clause.effect == .fail {
            guard let constraint = clause.onlyConstraint, constraint.index < arguments.count else { continue }
            switch constraint.argument {
            case .null:
                if let key = contractKey(of: arguments[constraint.index]) { state.values[key, default: JavaFlowValue()].nullness = .nonNull }
            case .false:
                if let narrowed = cond(arguments[constraint.index], state).whenTrue { state = narrowed }
            case .true:
                if let narrowed = cond(arguments[constraint.index], state).whenFalse { state = narrowed }
            case .any, .notNull:
                break
            }
        }
        for clause in contract.clauses {
            switch clause.effect {
            case .notNull, .new, .this:
                if clause.constrainsNothing { return JavaFlowValue(nullness: .nonNull) }
                if clause.effect == .notNull, let constraint = clause.onlyConstraint, constraint.argument == .notNull,
                   constraint.index < values.count, values[constraint.index].nullness == .nonNull {
                    return JavaFlowValue(nullness: .nonNull)
                }
            case .null:
                if clause.constrainsNothing { return JavaFlowValue(nullness: .null) }
            case .parameter(let number):
                if clause.constrainsNothing, number <= values.count { return values[number - 1] }
            default:
                break
            }
        }
        return nil
    }

    /// A call to a method of this file whose `@Contract` relates a null argument to a boolean result narrows the argument on
    /// the branch the result decides: `null -> true` (an `isEmpty`) means a `false` result implies a non-null argument,
    /// `null -> false` (a `nonEmpty`) that a `true` one does, and `!null -> false` that a `true` result implies null.
    private func contractCondition(_ call: SyntaxNode, after state: JavaFlowState) -> Condition? {
        guard call.type == "method_invocation", let contract = contract(ofCall: call) else { return nil }
        let arguments = call.callArguments
        var whenTrue = state
        var whenFalse = state
        var changed = false
        for clause in contract.clauses {
            guard clause.effect == .true || clause.effect == .false, let constraint = clause.onlyConstraint,
                  constraint.argument == .null || constraint.argument == .notNull, constraint.index < arguments.count,
                  let key = contractKey(of: arguments[constraint.index]) else { continue }
            // The result the clause names is the one the *other* branch of the argument's nullness can rule out.
            let resultIsTrue = clause.effect == .true
            let nullness: JavaNullness = constraint.argument == .null ? .nonNull : .null
            if resultIsTrue {
                whenFalse.values[key, default: JavaFlowValue()].nullness = nullness
            } else {
                whenTrue.values[key, default: JavaFlowValue()].nullness = nullness
            }
            changed = true
        }
        return changed ? Condition(whenTrue: whenTrue, whenFalse: whenFalse) : nil
    }

    // MARK: Arguments for @NonNull parameters

    /// The parameters of the method or constructor a call reaches that are promised `@NonNull`, by argument index: this
    /// file's own declaration first, then what the prepass read from another file's or a library's stub.
    private func nonNullParameters(ofCall call: SyntaxNode) -> [Int: String]? {
        guard enabled.contains(.nullArgument) || enabled.contains(.nullableArgument) else { return nil }
        if let own = facts.nonNullParameters(ofCall: call) { return own }
        guard let key = JavaParameterNullness.keyNode(of: call) else { return nil }
        return context.tree.declarationCache.nonNullParameters(forCallAt: key.startByte)
    }

    private func nonNullParameters(ofCreation creation: SyntaxNode) -> [Int: String]? {
        guard enabled.contains(.nullArgument) || enabled.contains(.nullableArgument) else { return nil }
        if let own = facts.nonNullParameters(ofCreation: creation) { return own }
        guard let key = JavaParameterNullness.keyNode(of: creation) else { return nil }
        return context.tree.declarationCache.nonNullParameters(forCallAt: key.startByte)
    }

    private func checkNonNullArgument(_ argument: SyntaxNode, value: JavaFlowValue, parameter: String) {
        guard value.nullness == .null || value.nullness == .nullable, !passesNullOnPurpose(argument) else { return }
        let inner = argument.unparenthesized
        let shown = inner.type == "null_literal" ? "null" : inner.text
        if value.nullness == .null {
            let message = inner.type == "null_literal"
                ? "Passing 'null' to parameter '\(parameter)', which is annotated @NonNull"
                : "'\(shown)' is always null here, but parameter '\(parameter)' is annotated @NonNull"
            report(.nullArgument, message, at: argument)
        } else {
            // A maybe-null answer of a call, compared with `null` somewhere in the body (`if (getX() != null) use(getX())`).
            if inner.type == "method_invocation", checkedCallTexts.contains(Self.normalized(inner.text)) { return }
            report(.nullableArgument, "'\(shown)' may be null here, but parameter '\(parameter)' is annotated @NonNull", at: argument)
        }
    }

    /// A test that passes `null` to see the exception (`assertThrows(NPE.class, () -> save(null))`, or a `try` whose `catch`
    /// takes the `NullPointerException` or `IllegalArgumentException` a `@NonNull` parameter throws) is not a bug.
    private func passesNullOnPurpose(_ node: SyntaxNode) -> Bool {
        var sawLambda = false
        var child = node
        while let parent = child.parent {
            switch parent.type {
            case "lambda_expression":
                sawLambda = true
            case "method_invocation":
                if sawLambda, let name = parent.child(byFieldName: "name")?.text,
                   name.hasPrefix("assert") || name.hasPrefix("expect") || name.hasPrefix("shouldThrow") || name == "catchThrowable" {
                    return true
                }
            case "try_statement", "try_with_resources_statement":
                if child.type == "block", child.parent?.child(byFieldName: "body")?.byteRange == child.byteRange,
                   parent.namedChildren(ofType: "catch_clause").contains(where: { clause in
                       let text = clause.firstNamedChild(ofType: "catch_formal_parameter")?.text ?? ""
                       return text.contains("NullPointerException") || text.contains("IllegalArgumentException")
                   }) {
                    return true
                }
            default:
                break
            }
            child = parent
        }
        return false
    }

    // MARK: Method effects

    private func effect(ofCall call: SyntaxNode) -> JavaMethodEffect? {
        guard JavaFlowContracts.enabled, let method = facts.calleeDeclaration(of: call) else { return nil }
        return facts.effect(ofMethod: method) { computeEffect(of: method) }
    }

    /// What calling `method` does to this object's fields, or nil when that cannot be said: it calls anything the
    /// file does not define, creates objects, synchronizes, uses a lambda, or assigns through anything that could
    /// alias the object (`other.x = …`, an array element, a name that may come from a supertype). The method is then
    /// run through this same interpreter, so what is known when it returns is exactly as reliable as the analysis.
    private func computeEffect(of method: SyntaxNode) -> JavaMethodEffect? {
        guard let body = method.child(byFieldName: "body") else { return nil }
        var writes = Set<Int>()
        var stack = [body]
        while let node = stack.popLast() {
            switch node.type {
            case "object_creation_expression", "explicit_constructor_invocation", "synchronized_statement", "lambda_expression",
                 "method_reference", "class_body", "try_with_resources_statement", "switch_expression":
                return nil
            case "method_invocation":
                guard let nested = effect(ofCall: node) else { return nil }
                writes.formUnion(nested.writes)
            case "assignment_expression":
                guard let left = node.child(byFieldName: "left") else { return nil }
                let target = left.unparenthesized
                if isLocalIdentifier(target) == nil {
                    guard let field = fieldKey(of: target) else { return nil }
                    writes.insert(field)
                }
            case "update_expression":
                if let operand = node.namedChild(at: 0)?.unparenthesized, isLocalIdentifier(operand) == nil {
                    guard let field = fieldKey(of: operand) else { return nil }
                    writes.insert(field)
                }
            default:
                break
            }
            stack.append(contentsOf: node.namedChildren)
        }
        let sub = JavaDataFlowAnalyzer(context: context, table: table, enabled: [])
        sub.collectsExits = true
        sub.analyze(body: body)
        guard !sub.aborted, !sub.exitTainted else { return nil }
        var exit: [Int: JavaFlowValue] = [:]
        if let joined = sub.exitJoin {
            for key in writes {
                if let value = joined.values[key] { exit[key] = JavaFlowValue(nullness: value.nullness, constant: value.constant) }
            }
        }
        return JavaMethodEffect(writes: writes, exit: exit)
    }

    /// The text of every call this body compares with `null` (`getX() != null`). A later call of the same text is the same
    /// question asked again, which the analysis does not track as a value.
    private lazy var checkedCallTexts: Set<String> = {
        var texts = Set<String>()
        var stack = [context.tree.rootNode]
        while let node = stack.popLast() {
            if node.type == "binary_expression", let op = node.operatorText, op == "==" || op == "!=",
               let left = node.child(byFieldName: "left"), let right = node.child(byFieldName: "right") {
                for (call, other) in [(left, right), (right, left)] where other.type == "null_literal" {
                    let inner = call.unparenthesized
                    if inner.type == "method_invocation" { texts.insert(Self.normalized(inner.text)) }
                }
            }
            stack.append(contentsOf: node.namedChildren)
        }
        return texts
    }()

    private static func normalized(_ text: String) -> String { text.filter { !$0.isWhitespace } }

    /// What the annotation on a field of another class promises, from the verdict the prepass stored for this access's
    /// name. Nil when there is none, or when the body does anything with the same text that this analysis does not
    /// follow (`guardedAccessTexts`): the access is then left unknown, never reported.
    private func promisedFieldValue(_ access: SyntaxNode, nameNode: SyntaxNode?) -> JavaFlowValue? {
        guard JavaFlowContracts.enabled, let nameNode,
              context.tree.declarationCache.calleeNullness(forCallAt: nameNode.startByte) == .nullable,
              !isGuarded(access) else { return nil }
        return JavaFlowValue(nullness: .nullable, fromCall: true)
    }

    /// Whether something in the body may have checked this read of another class's field, which is not tracked as a value:
    /// the same text compared with `null`, tested with `instanceof` or assigned anywhere in the body, or handed to a call
    /// *earlier* (`Assert.notNull(other.name)`; an occurrence that is itself an argument is not its own guard).
    private func isGuarded(_ access: SyntaxNode) -> Bool {
        let text = Self.normalized(access.text)
        if guardedAccessTexts.always.contains(text) { return true }
        return guardedAccessTexts.firstPassed[text].map { $0 < access.startByte } ?? false
    }

    private lazy var guardedAccessTexts: (always: Set<String>, firstPassed: [String: Int]) = {
        var texts = Set<String>()
        var passed: [String: Int] = [:]
        func add(_ node: SyntaxNode) {
            let inner = node.unparenthesized
            if inner.type == "field_access" || inner.type == "identifier" { texts.insert(Self.normalized(inner.text)) }
        }
        var stack = [context.tree.rootNode]
        while let node = stack.popLast() {
            switch node.type {
            case "binary_expression":
                if let op = node.operatorText, op == "==" || op == "!=",
                   let left = node.child(byFieldName: "left"), let right = node.child(byFieldName: "right") {
                    if right.type == "null_literal" { add(left) }
                    if left.type == "null_literal" { add(right) }
                }
            case "instanceof_expression":
                if let left = node.namedChild(at: 0) { add(left) }
            case "assignment_expression":
                if let left = node.child(byFieldName: "left") { add(left) }
            case "argument_list":
                for argument in node.namedChildren {
                    let inner = argument.unparenthesized
                    if inner.type == "field_access" || inner.type == "identifier" {
                        let text = Self.normalized(inner.text)
                        passed[text] = min(passed[text] ?? Int.max, inner.startByte)
                    }
                }
            default:
                break
            }
            stack.append(contentsOf: node.namedChildren)
        }
        return (texts, passed)
    }()

    /// The condition an assertion helper enforces: `Assert.state(cond, …)` / `Assert.isTrue(cond, …)` (Spring),
    /// `Preconditions.checkArgument` / `checkState` (Guava), `Validate.isTrue` (Commons). Recognised the same way as
    /// the null checks: by an import that makes the receiver the well-known class.
    private func assertedCondition(of call: SyntaxNode) -> SyntaxNode? {
        guard JavaFlowContracts.enabled, let name = call.child(byFieldName: "name")?.text, let receiver = call.child(byFieldName: "object"),
              receiver.type == "identifier",
              let first = call.child(byFieldName: "arguments")?.namedChildren.first(where: { !$0.isComment }) else { return nil }
        let known: Bool
        switch (receiver.text, name) {
        case ("Assert", "state"), ("Assert", "isTrue"): known = isImported("org.springframework.util.Assert")
        case ("Preconditions", "checkArgument"), ("Preconditions", "checkState"): known = isImported("com.google.common.base.Preconditions")
        case ("Validate", "isTrue"), ("Validate", "validState"): known = isImported("org.apache.commons.lang3.Validate")
        default: known = false
        }
        return known ? first : nil
    }

    /// Whether the simple name of `qualified` means that class here: it is imported, or the file is in the class's own
    /// package and declares no type of that name.
    private func isImported(_ qualified: String) -> Bool {
        if let dot = qualified.lastIndex(of: "."), String(qualified[..<dot]) == context.file.packageName,
           !context.file.classes.contains(where: { $0.simpleName == String(qualified[qualified.index(after: dot)...]) }) {
            return true
        }
        return context.file.imports.contains { ($0.qualifiedName == qualified && !$0.isStatic) || ($0.isOnDemand && !$0.isStatic && qualified.hasPrefix($0.qualifiedName + ".") && !qualified.dropFirst($0.qualifiedName.count + 1).contains(".")) }
    }

    private enum NullCheckContract { case returnsArgument, checksOnly }

    /// `Objects.requireNonNull(x)` and the same check from Guava, Commons and Spring: it throws for null and gives back
    /// its argument. Recognised by the receiver's simple name and an import that makes it the well-known class, so a
    /// class of the file's own with the same name does not count.
    private func nullCheckContract(of call: SyntaxNode) -> NullCheckContract? {
        guard JavaFlowContracts.enabled, let name = call.child(byFieldName: "name")?.text, let receiver = call.child(byFieldName: "object"),
              receiver.type == "identifier" else { return nil }
        func imported(_ qualified: String) -> Bool { isImported(qualified) }
        switch (receiver.text, name) {
        case ("Objects", "requireNonNull"), ("Objects", "requireNonNullElse"), ("Objects", "requireNonNullElseGet"):
            return imported("java.util.Objects") ? .returnsArgument : nil
        case ("Preconditions", "checkNotNull"):
            return imported("com.google.common.base.Preconditions") ? .returnsArgument : nil
        case ("Assert", "notNull"):
            return imported("org.springframework.util.Assert") ? .checksOnly : nil
        case ("Validate", "notNull"):
            return imported("org.apache.commons.lang3.Validate") ? .returnsArgument : nil
        default:
            return nil
        }
    }

    private func evalBinary(_ node: SyntaxNode, _ state: inout JavaFlowState) -> JavaFlowValue {
        guard let op = node.operatorText, let left = node.child(byFieldName: "left"), let right = node.child(byFieldName: "right") else { return JavaFlowValue() }
        if op == "&&" || op == "||" || op == "==" || op == "!=" || op == "<" || op == ">" || op == "<=" || op == ">=" {
            // As a value, the test narrows nothing afterwards; only assignments inside it matter.
            let c = cond(node, state)
            state = forget(state, summary(of: node).assigned)
            if c.whenFalse == nil, c.whenTrue != nil { return JavaFlowValue(nullness: .nonNull, constant: .bool(true)) }
            if c.whenTrue == nil, c.whenFalse != nil { return JavaFlowValue(nullness: .nonNull, constant: .bool(false)) }
            return JavaFlowValue(nullness: .nonNull)
        }
        let a = eval(left, &state)
        let b = eval(right, &state)
        guard case .int(let x)? = a.constant, case .int(let y)? = b.constant else {
            return JavaFlowValue(nullness: op == "+" ? .unknown : .nonNull)
        }
        let result: Int?
        switch op {
        case "+": result = x + y
        case "-": result = x - y
        case "*": result = x.multipliedReportingOverflow(by: y).overflow ? nil : x * y
        default: result = nil
        }
        guard let result, abs(result) <= Int(Int32.max) else { return JavaFlowValue(nullness: .nonNull) }
        return JavaFlowValue(nullness: .nonNull, constant: .int(result))
    }
}
