import EditorIntelligence
import Foundation

/// The checks that keep a member rename from changing what the program does.
extension JavaRenameProvider {
    /// Why calling `members` `newName` would change which method a call runs, or nil.
    func methodConflict(
        _ members: [JavaMethodFamilyMember], oldName: String, newName: String, usages: [JavaUsage],
        environment: JavaReferenceEnvironment
    ) async -> String? {
        var signatures: [JavaOverloadClash.Signature] = []
        for member in members {
            guard let stub = await index.classStub(qualifiedName: member.declaringClass) else {
                return "\(member.declaringClass) could not be found in the project index."
            }
            signatures.append(await JavaOverloadClash.signature(of: member.method, declaredOn: stub, environment: environment))
        }
        let conflicts = JavaMethodNameConflicts(environment: environment, candidates: candidates, roots: roots)
        return await conflicts.problem(JavaMethodNameConflicts.Change(
            members: members, signatures: signatures, oldName: oldName, newName: newName, usages: usages
        ))
    }

    /// Refuses a field rename that would take over another meaning of the new name, and qualifies the uses the
    /// new name alone would no longer reach.
    func guardFieldMeaning(
        _ plan: inout RenamePlan, field: JavaFieldRenameCapture.Field, newName: String, environment: JavaReferenceEnvironment
    ) async {
        // A second field of the same name doesn't compile; the plan already warns.
        guard !field.owner.fields.contains(where: { $0.name == newName }) else {
            return
        }
        let capture = JavaFieldRenameCapture(environment: environment, candidates: candidates, roots: roots, newName: newName)
        if let problem = await capture.takeoverProblem(of: field) {
            plan.blockingError = problem
            return
        }
        let outcome = await capture.qualifying(plan.entries, field: field)
        if let problem = outcome.problem {
            plan.blockingError = problem
            return
        }
        plan.entries = outcome.entries
        if outcome.qualified > 0 {
            let uses = outcome.qualified == 1 ? "use is" : "uses are"
            plan.warnings.append(
                "\(outcome.qualified) \(uses) qualified, because something else named \(newName) would shadow the field there."
            )
        }
    }
}

extension WorkspaceEditPlanEntry {
    func replacing(newText: String) -> WorkspaceEditPlanEntry {
        WorkspaceEditPlanEntry(
            id: id, url: url, range: range, oldText: oldText, newText: newText, lineText: lineText,
            description: description, isAmbiguous: isAmbiguous, isReadOnly: isReadOnly, isTextOccurrence: isTextOccurrence
        )
    }
}
