import SwiftUI

/// One strip above a Java editor when `javac` cannot check the project yet because its
/// dependencies are unresolved or generated code has not been built. The Problems panel's
/// resolution note covers missing-class checks; this is the editor-side equivalent for the
/// compiler and appears once per pane, never as one row per failed symbol.
struct IDEJavaCompilerBanner: View {
    @Environment(IDEWorkspace.self) private var workspace
    let paneID: UUID

    var body: some View {
        if let document = workspace.workbench.layout.findPane(id: paneID)?.selectedDocument,
           document.languageIdentifier == "java",
           let notice = workspace.javaSupport.compilerNotice {
            HStack(spacing: IDEAppearance.Spacing.sm) {
                Image(systemName: "exclamationmark.triangle")
                Text(notice.message)
                    .lineLimit(2)
                Spacer()
                Button(notice.actionTitle) {
                    switch notice.kind {
                    case .unresolvedDependencies:
                        workspace.javaSupport.buildSystem?.reload()
                    case .unbuiltGeneratedCode:
                        workspace.buildGradleProject()
                    }
                }
                .buttonStyle(.link)
            }
            .font(IDEAppearance.Typography.caption)
            .padding(IDEAppearance.Spacing.snug)
            .background(IDEAppearance.ColorToken.warning.opacity(0.25))
            .accessibilityElement(children: .combine)
            .accessibilityLabel(notice.message)
        }
    }
}
