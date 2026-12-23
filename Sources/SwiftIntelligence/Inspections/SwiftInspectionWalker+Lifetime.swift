import Foundation
import SwiftSyntax

// Concurrency, memory cycles and SwiftUI: code that compiles and then hangs, leaks or loses its state.
extension SwiftInspectionWalker {
    // MARK: - Concurrency

    /// A call that parks the thread, in code that must not: an `async` context shares a small pool of
    /// threads, and `DispatchQueue.main.sync` on the main actor never returns.
    func checkBlockingCall(_ node: FunctionCallExprSyntax) {
        guard isOn(.blockingCall), let callee = callee(of: node),
              ["DispatchQueue.main.sync", "Thread.sleep", "sleep", "usleep"].contains(callee) || callee.hasSuffix(".wait")
        else { return }
        let context = executionContext(of: Syntax(node))
        if callee == "DispatchQueue.main.sync" {
            guard context.isMainActor else { return }
            return report(.blockingCall, "`DispatchQueue.main.sync` on the main actor deadlocks.", at: node.calledExpression)
        }
        guard context.isAsync else { return }
        let sleeps = ["Thread.sleep", "sleep", "usleep"].contains(callee)
        let waits = callee.hasSuffix(".wait") && callee.lowercased().contains("semaphore")
        guard sleeps || waits else { return }
        report(
            .blockingCall,
            sleeps ? "`\(callee)` blocks the thread in an async context; use `try await Task.sleep`."
                : "Waiting on a semaphore in an async context can deadlock the thread pool.",
            at: node.calledExpression)
    }

    private func executionContext(of node: Syntax) -> (isAsync: Bool, isMainActor: Bool) {
        var current = node.parent
        var isAsync: Bool?
        while let found = current {
            if let closure = found.as(ClosureExprSyntax.self) {
                // Only what is written: a closure may run anywhere, so it ends the search.
                let written = closure.signature?.effectSpecifiers?.asyncSpecifier != nil || isTaskBody(closure)
                return (isAsync ?? written, false)
            }
            if let function = found.as(FunctionDeclSyntax.self) {
                isAsync = isAsync ?? (function.signature.effectSpecifiers?.asyncSpecifier != nil)
                if isMainActor(function.attributes) { return (isAsync ?? false, true) }
            }
            if let type = found.asProtocol(DeclGroupSyntax.self) {
                return (isAsync ?? false, isMainActor(type.attributes))
            }
            current = found.parent
        }
        return (isAsync ?? false, false)
    }

    private func isMainActor(_ attributes: AttributeListSyntax) -> Bool {
        attributes.contains { $0.as(AttributeSyntax.self)?.attributeName.trimmedDescription == "MainActor" }
    }

    private func isTaskBody(_ closure: ClosureExprSyntax) -> Bool {
        guard let call = closure.parent?.as(FunctionCallExprSyntax.self), call.trailingClosure?.id == closure.id,
              let name = callee(of: call) else { return false }
        return name == "Task" || name == "Task.detached"
    }

    /// The dotted name a call is written with: `a.b.c`, or nil for anything more involved.
    private func callee(of call: FunctionCallExprSyntax) -> String? {
        func name(_ expression: ExprSyntax) -> String? {
            if let reference = expression.as(DeclReferenceExprSyntax.self) { return reference.baseName.text }
            if let member = expression.as(MemberAccessExprSyntax.self), let base = member.base.flatMap(name) {
                return base + "." + member.declName.baseName.text
            }
            return nil
        }
        return name(call.calledExpression)
    }

    // MARK: - Memory cycles

    /// `self.onDone = { self.finish() }`: the object owns the closure and the closure owns the object.
    func checkStoredClosureCycle(_ node: InfixOperatorExprSyntax) {
        guard isOn(.retainCycle), node.operator.is(AssignmentExprSyntax.self),
              let closure = node.rightOperand.as(ClosureExprSyntax.self), capturesSelfStrongly(closure),
              let properties = storedProperties(around: Syntax(node)) else { return }
        let target = node.leftOperand
        let name: String
        if let member = target.as(MemberAccessExprSyntax.self), member.base?.trimmedDescription == "self" {
            name = member.declName.baseName.text
        } else if let reference = target.as(DeclReferenceExprSyntax.self) {
            name = reference.baseName.text
        } else {
            return
        }
        guard properties.contains(name) else { return }
        report(.retainCycle, "`self` owns `\(name)`, and the closure keeps `self`; capture `[weak self]`.", at: closure.leftBrace)
    }

    /// Callbacks that outlive the call: a subscription kept in a property, a repeating timer and a block observer.
    func checkRetainingCall(_ node: FunctionCallExprSyntax) {
        // The name first: finding the class's properties walks all its members.
        guard isOn(.retainCycle), let member = node.calledExpression.as(MemberAccessExprSyntax.self),
              ["store", "scheduledTimer", "addObserver"].contains(member.declName.baseName.text),
              let properties = storedProperties(around: Syntax(node)) else { return }
        let method = member.declName.baseName.text
        switch method {
        case "store":
            guard let argument = node.arguments.first, argument.label?.text == "in",
                  let inout_ = argument.expression.as(InOutExprSyntax.self),
                  properties.contains(inout_.expression.trimmedDescription.replacingOccurrences(of: "self.", with: ""))
            else { return }
            var link = member.base
            while let call = link?.as(FunctionCallExprSyntax.self),
                  let step = call.calledExpression.as(MemberAccessExprSyntax.self) {
                if step.declName.baseName.text == "sink" {
                    let closures = [call.trailingClosure].compactMap { $0 }
                        + call.additionalTrailingClosures.map(\.closure)
                        + call.arguments.compactMap { $0.expression.as(ClosureExprSyntax.self) }
                    for closure in closures where capturesSelfStrongly(closure) {
                        report(.retainCycle, "The subscription is kept by `self` and keeps `self`; capture `[weak self]`.", at: closure.leftBrace)
                    }
                }
                if step.declName.baseName.text == "assign",
                   call.arguments.contains(where: { $0.label?.text == "on" && $0.expression.trimmedDescription == "self" }) {
                    report(.retainCycle, "`assign(to:on: self)` keeps `self` for as long as `self` keeps the subscription.", at: step.declName)
                }
                link = step.base
            }
        case "scheduledTimer", "addObserver":
            let repeats = node.arguments.contains { $0.label?.text == "repeats" && $0.expression.trimmedDescription == "true" }
            let observes = method == "addObserver" && node.arguments.contains { $0.label?.text == "forName" }
            guard method == "scheduledTimer" ? repeats : observes else { return }
            let closure = node.trailingClosure ?? node.arguments.last?.expression.as(ClosureExprSyntax.self)
            guard let closure, capturesSelfStrongly(closure) else { return }
            report(
                .retainCycle,
                method == "addObserver"
                    ? "The observer's block keeps `self` until it is removed; capture `[weak self]`."
                    : "A repeating timer keeps `self` until it is invalidated; capture `[weak self]`.",
                at: closure.leftBrace)
        default:
            break
        }
    }

    /// The stored properties of the class or actor whose method holds `node`; nil anywhere else.
    private func storedProperties(around node: Syntax) -> Set<String>? {
        var current: Syntax? = node
        while let found = current {
            if found.is(StructDeclSyntax.self) || found.is(EnumDeclSyntax.self) || found.is(ExtensionDeclSyntax.self) { return nil }
            let members = found.as(ClassDeclSyntax.self)?.memberBlock ?? found.as(ActorDeclSyntax.self)?.memberBlock
            if let members {
                var names = Set<String>()
                for member in members.members {
                    guard let variable = member.decl.as(VariableDeclSyntax.self),
                          !variable.modifiers.contains(where: { ["weak", "unowned", "static"].contains($0.name.text) })
                    else { continue }
                    for binding in variable.bindings {
                        if let pattern = binding.pattern.as(IdentifierPatternSyntax.self) { names.insert(pattern.identifier.text) }
                    }
                }
                return names
            }
            current = found.parent
        }
        return nil
    }

    private func capturesSelfStrongly(_ closure: ClosureExprSyntax) -> Bool {
        // Any capture list entry for `self` was written on purpose; only `[self]` keeps it strongly, and
        // that says so.
        if closure.signature?.capture?.items.contains(where: { $0.trimmedDescription.contains("self") }) == true { return false }
        return closure.statements.tokens(viewMode: .sourceAccurate).contains { $0.tokenKind == .keyword(.self) }
    }

    // MARK: - SwiftUI

    func checkSwiftUIState(_ node: VariableDeclSyntax) {
        let wrappers = node.attributes.compactMap { $0.as(AttributeSyntax.self)?.attributeName.trimmedDescription }
        if isOn(.observedObjectOwnsValue), wrappers.contains("ObservedObject") {
            for binding in node.bindings {
                guard let call = binding.initializer?.value.as(FunctionCallExprSyntax.self),
                      call.calledExpression.trimmedDescription.first?.isUppercase == true else { continue }
                report(.observedObjectOwnsValue, "The object is made again every time the view is; own it with `@StateObject`.", at: call)
            }
        }
        if isOn(.nonPrivateState), wrappers.contains("State") || wrappers.contains("StateObject"),
           !node.modifiers.contains(where: { ["private", "fileprivate"].contains($0.name.text) && $0.detail == nil }),
           node.bindings.first?.initializer != nil, isMemberOfView(node), !isInPreview(node), let name = node.bindings.first?.pattern {
            report(.nonPrivateState, "A view's own state should be `private`: a value passed in is ignored after the first render.", at: name)
        }
    }

    private func isInPreview(_ node: VariableDeclSyntax) -> Bool {
        var current = node.parent
        while let found = current {
            if found.is(MacroExpansionExprSyntax.self) || found.is(MacroExpansionDeclSyntax.self) { return true }
            current = found.parent
        }
        return false
    }

    private func isMemberOfView(_ node: VariableDeclSyntax) -> Bool {
        guard let type = node.parent?.as(MemberBlockItemSyntax.self)?.parent?.parent?.parent?.as(StructDeclSyntax.self) else { return false }
        return type.inheritanceClause?.inheritedTypes.contains { $0.type.trimmedDescription == "View" } == true
    }

    /// `var id: UUID { UUID() }` and `.id(UUID())`: an identity that changes each time it is asked for.
    func checkUnstableIdentity(_ node: VariableDeclSyntax) {
        guard isOn(.unstableIdentity), let binding = node.bindings.first,
              binding.pattern.trimmedDescription == "id", let block = binding.accessorBlock,
              case .getter(let body) = block.accessors, body.count == 1,
              body.first?.item.trimmedDescription.replacingOccurrences(of: "return ", with: "") == "UUID()" else { return }
        report(.unstableIdentity, "This `id` is new on every read, so nothing can be told apart by it; store it in a `let`.", at: binding.pattern)
    }

    func checkUnstableIdentity(_ node: FunctionCallExprSyntax) {
        guard isOn(.unstableIdentity),
              node.calledExpression.as(MemberAccessExprSyntax.self)?.declName.baseName.text == "id",
              node.arguments.count == 1, node.arguments.first?.expression.trimmedDescription == "UUID()" else { return }
        report(.unstableIdentity, "A new identity on every render throws the view and its state away.", at: node.arguments)
    }
}
