import SwiftUI
import UniformTypeIdentifiers

struct IDEAgentRepositoryPicker: View {
    let conversation: IDEAgentConversation
    @State private var showing = false
    @State private var importing = false
    @State private var failure: String?

    private var folders: [IDEAgentRepository] { conversation.repositoryScope?.active ?? [] }

    var body: some View {
        if conversation.repositoryScope != nil || (!conversation.isACPConversation && conversation.delegation == nil) {
            Button {
                showing.toggle()
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "folder.badge.plus")
                    if !folders.isEmpty { Text(folders.count, format: .number) }
                }
            }
            .buttonStyle(.plain)
            .help("Manage folders for this thread")
            .accessibilityLabel("Thread folders")
            .popover(isPresented: $showing) { panel }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.folder]) { result in
                update { try conversation.addRepository(result.get()) }
                showing = true
            }
        }
    }

    private func update(_ operation: () throws -> Void) {
        do {
            try operation()
            failure = nil
        } catch { failure = error.localizedDescription }
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Thread folders").font(.headline)
            Text(conversation.effectiveRoot?.path ?? "Choose a project first")
                .font(IDEAppearance.Typography.caption).foregroundStyle(IDEAppearance.ColorToken.muted).textSelection(.enabled)
            if !folders.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(folders) { folder in
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(folder.prefix).font(.system(.body, design: .monospaced))
                                    Text(folder.path).font(IDEAppearance.Typography.caption).foregroundStyle(IDEAppearance.ColorToken.muted).textSelection(.enabled)
                                    if (try? folder.validate()) == nil {
                                        Text("Unavailable. Remove and add again.").foregroundStyle(IDEAppearance.ColorToken.warning)
                                    }
                                }
                                Spacer()
                                Toggle("Allow edits", isOn: Binding(
                                    get: { folder.access == .edit },
                                    set: { enabled in
                                        update { try conversation.setRepositoryAccess(enabled ? .edit : .read, id: folder.id) }
                                    }))
                                Button("Remove", systemImage: "minus.circle", role: .destructive) {
                                    update { try conversation.setRepositoryAccess(.revoked, id: folder.id) }
                                }.labelStyle(.iconOnly).buttonStyle(.plain)
                            }
                        }
                    }
                }
                .frame(height: min(240, CGFloat(folders.count) * 65))
                .disabled(!conversation.mayChangeRepositories)
            }
            Divider()
            Text("Adding a folder limits this thread to native file tools, even after removal. Removing access keeps prior messages and disables undo for that folder.")
                .font(IDEAppearance.Typography.caption).foregroundStyle(IDEAppearance.ColorToken.muted).fixedSize(horizontal: false, vertical: true)
            if let failure { Text(failure).foregroundStyle(IDEAppearance.ColorToken.error) }
            Button("Add Read-Only Folder…") {
                showing = false
                importing = true
            }
            .disabled(!conversation.mayChangeRepositories || conversation.effectiveRoot == nil || conversation.isACPConversation)
        }
        .padding()
        .frame(width: 420)
    }
}
