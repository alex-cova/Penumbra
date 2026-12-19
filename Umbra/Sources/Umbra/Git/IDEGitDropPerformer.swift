import AppKit

/// Turns a drop into a preview: one meaning opens its preview at once, two (merge or rebase) ask which
/// first in a small menu where the pointer is. Nothing runs from here; every choice ends in the
/// operation sheet.
@MainActor
enum IDEGitDropPerformer {
    /// Whether dropping `operand` on `target` means anything (what a drag shows as acceptable).
    static func accepts(_ operand: IDEGitOperand, onto target: IDEGitOperand) -> Bool {
        !IDEGitDropAction.actions(dragging: operand, onto: target).isEmpty
    }

    @discardableResult
    static func perform(_ operand: IDEGitOperand, onto target: IDEGitOperand, gitStatus: IDEGitStatusModel) -> Bool {
        let actions = IDEGitDropAction.actions(dragging: operand, onto: target)
        switch actions.count {
        case 0:
            return false
        case 1:
            gitStatus.begin(actions[0])
            return true
        default:
            let point = NSEvent.mouseLocation
            // The drag is still ending; a menu opened now would be dismissed with it.
            DispatchQueue.main.async { [weak gitStatus] in
                guard let gitStatus else { return }
                let menu = NSMenu()
                for action in actions {
                    menu.addItem(IDEClosureMenuItem(title: action.title) { gitStatus.begin(action) })
                }
                menu.popUp(positioning: nil, at: point, in: nil)
            }
            return true
        }
    }

    /// The text a drag of `operand` carries.
    static func provider(for operand: IDEGitOperand) -> NSItemProvider {
        NSItemProvider(object: operand.payload as NSString)
    }

    /// Reads the operand out of dropped providers, then calls `handle` on the main actor.
    static func operand(from providers: [NSItemProvider], handle: @escaping @MainActor (IDEGitOperand) -> Void) -> Bool {
        guard let provider = providers.first(where: { $0.canLoadObject(ofClass: NSString.self) }) else { return false }
        _ = provider.loadObject(ofClass: NSString.self) { object, _ in
            guard let text = object as? String, let operand = IDEGitOperand(payload: text) else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { handle(operand) } }
        }
        return true
    }
}
