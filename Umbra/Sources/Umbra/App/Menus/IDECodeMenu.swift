import AppKit
import Penumbra
import SwiftUI

/// The Code menu: completion and templates, inspections, formatting, folding, commenting and moving code.
/// Java adds Generate and Optimize Imports (`IDEMenuBarMenu.code`).
///
/// The editor actions here (`performEditorAction`) have **no** `keyboardShortcut` on purpose: a menu key
/// equivalent is handled before the editor sees the key, so it would shadow the preset's `Keymap` binding.
struct IDECodeMenu: View {
    let ref: IDEWorkspaceRef

    /// Resolved when read, never stored: menu actions run long after this view was built, and a
    /// stored workspace would stay alive with them after its window closed.
    private var workspace: IDEWorkspace? { ref.workspace }

    private var preset: KeymapPreset { IDEPreferences.shared.keymapPreset }

    /// Inspect Code is one item that targets the language of the file in front: Swift for a Swift file,
    /// else Java while Java applies (a Java file or a Gradle project). Nil when neither does.
    private var inspectionLanguage: IDEInspectionLanguage? {
        if workspace?.statusLanguage == "swift" { return .swift }
        return workspace?.showsJDKPicker == true ? .java : nil
    }

    var body: some View {
        Button("Show Context Actions", action: { workspace?.showContextActions() })
            .menuShortcut(.showContextActions, in: preset)
        Button("Code Completion") { workspace?.performEditorAction(.triggerCompletion) }
        Button("Insert Live Template…") { workspace?.performEditorAction(.insertLiveTemplate) }
        Button("Surround With…") { workspace?.performEditorAction(.surroundWith) }
        Divider()
        Button("Inspect Code…") {
            if let language = inspectionLanguage { workspace?.presentInspectCode(language: language) }
        }
        .menuShortcut(.inspectCode, in: preset)
        .disabled(inspectionLanguage == nil)
        Button("Run Inspection by Name…") {
            if let language = inspectionLanguage { workspace?.presentRunInspectionByName(language: language) }
        }
        .menuShortcut(.runInspectionByName, in: preset)
        .disabled(inspectionLanguage == nil)
        Divider()
        Button("Reformat Code", action: { workspace?.reformatCode() })
            .disabled(workspace == nil)
        Button("Indent Lines") { workspace?.performEditorAction(.indentLines) }
        Button("Unindent Lines") { workspace?.performEditorAction(.outdentLines) }
        // Java's Generate… and Optimize Imports.
        IDEMenuContributions(menu: .code, ref: ref)
        Divider()
        Menu("Folding") {
            Button("Expand") { workspace?.performEditorAction(.expandRegion) }
            Button("Collapse") { workspace?.performEditorAction(.collapseRegion) }
            Button("Expand Recursively") { workspace?.performEditorAction(.expandRegionRecursively) }
            Button("Collapse Recursively") { workspace?.performEditorAction(.collapseRegionRecursively) }
            Divider()
            Button("Expand All") { workspace?.performEditorAction(.expandAllRegions) }
            Button("Collapse All") { workspace?.performEditorAction(.collapseAllRegions) }
        }
        Divider()
        Button("Comment with Line Comment") { workspace?.performEditorAction(.toggleComment) }
        Button("Comment with Block Comment") { workspace?.performEditorAction(.toggleBlockComment) }
        Divider()
        Button("Move Statement Up") { workspace?.performEditorAction(.moveStatementUp) }
        Button("Move Statement Down") { workspace?.performEditorAction(.moveStatementDown) }
        Button("Move Line Up") { workspace?.performEditorAction(.moveLineUp) }
        Button("Move Line Down") { workspace?.performEditorAction(.moveLineDown) }
        Button("Complete Current Statement") { workspace?.performEditorAction(.completeStatement) }
    }
}
