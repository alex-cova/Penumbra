import GitIntelligence
import SwiftUI

struct IDEAgentWorkerReviewSheet: View {
    let agent: IDEAgentController
    let chat: IDEAgentConversation
    let review: IDEAgentWorkerReview
    @Environment(\.dismiss) private var dismiss
    @State private var scope = IDEAgentWorkerReview.Scope.combined
    @State private var snapshot: IDEAgentWorkerReview.Snapshot?
    @State private var selection: String?
    @State private var preview: IDEAgentWorkerReview.Preview?
    @State private var message: String?
    @State private var busy = false
    @State private var confirmDiscard = false
    @State private var confirmCleanup = false
    @State private var refresh = UUID()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(chat.title).font(.title2.bold()).lineLimit(1)
            Text("\(review.branch) · \(review.base.prefix(12)) → \(snapshot?.head.prefix(12) ?? "…")")
                .font(.system(.callout, design: .monospaced)).textSelection(.enabled)
            HStack {
                Picker("Compare", selection: $scope) {
                    ForEach(IDEAgentWorkerReview.Scope.allCases, id: \.self) { Text($0.rawValue) }
                }
                .pickerStyle(.segmented).labelsHidden()
                Button("Refresh", systemImage: "arrow.clockwise") { refresh = UUID() }
            }
            if scope == .combined {
                Text("Applies the selected file to the project without staging it. Worker files stay in place.")
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
            }
            if let message { Text(message).textSelection(.enabled).foregroundStyle(IDEAppearance.ColorToken.muted) }
            HStack(spacing: 10) {
                List(snapshot?.files ?? [], selection: $selection) { file in
                    VStack(alignment: .leading) {
                        Text(verbatim: "\(file.status)  \(file.path)").lineLimit(2).truncationMode(.middle)
                        if let old = file.oldPath { Text("From " + old).font(IDEAppearance.Typography.caption) }
                    }
                    .tag(file.path)
                }
                .frame(width: 225)
                if let preview, preview.file.path == selection, preview.snapshot.scope == scope {
                    VStack(alignment: .leading) {
                        GeometryReader { pane in
                            IDEAgentDiffView(diff: preview.displayDiff, maxHeight: nil,
                                             viewportWidth: max(0, pane.size.width - 2 * IDEAppearance.Spacing.xs))
                        }
                        if let warning = scope == .combined ? preview.conflict : preview.discardBlock {
                            Label(warning, systemImage: "exclamationmark.triangle").foregroundStyle(IDEAppearance.ColorToken.warning)
                        }
                    }
                } else if snapshot?.files.isEmpty == true {
                    ContentUnavailableView("No changes in this comparison", systemImage: "checkmark.circle")
                } else {
                    Spacer()
                    if busy { ProgressView() } else { Text("Select a file to review.") }
                    Spacer()
                }
            }
            HStack {
                Button("Remove Clean Worktree…", role: .destructive) { confirmCleanup = true }
                    .confirmationDialog("Remove the worker checkout and merged branch?", isPresented: $confirmCleanup,
                                        titleVisibility: .visible) {
                        Button("Remove Worktree", role: .destructive) { perform(cleanup: true) }
                    } message: { Text("The transcript stays available. Unmerged commits or local files block removal.") }
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                if scope == .combined {
                    Button("Apply File to Project") { perform() }
                        .buttonStyle(.borderedProminent).disabled(!canAct || preview?.conflict != nil)
                } else if scope == .pending {
                    Button("Discard Worker Edit…", role: .destructive) { confirmDiscard = true }
                        .disabled(!canAct || preview?.discardBlock != nil)
                        .confirmationDialog("Discard changes to \(selection ?? "") in the worker?",
                                            isPresented: $confirmDiscard, titleVisibility: .visible) {
                            Button("Discard Edit", role: .destructive) { perform() }
                        } message: { Text("This reverses the displayed change, including deleting any newly added file.") }
                }
            }
        }
        .padding(20).frame(width: 810, height: 540)
        .disabled(busy).interactiveDismissDisabled(busy)
        .task(id: refresh) { await reload() }
        .onChange(of: scope) { refresh = UUID() }
        .onChange(of: selection) { _, path in
            guard !busy, let path, preview?.file.path != path else {
                return
            }
            Task { await show(path) }
        }
    }

    private var canAct: Bool {
        preview != nil && preview?.file.path == selection && preview?.snapshot.scope == scope
    }

    private func buffers() throws -> Set<String> {
        guard agent.projectRoot == review.project, let host = agent.host, !chat.isRunning,
              !chat.jobs.hasRunning, chat.rootOverride == review.checkout else {
            throw GitError.invalidRequest("Stop the worker and its jobs before reviewing.")
        }
        return Set(host.agentUnsavedBuffers().keys.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path })
    }

    private func reload() async {
        busy = true
        defer { busy = false }
        preview = nil
        snapshot = nil
        selection = nil
        message = nil
        do {
            let result = try await review.load(scope)
            snapshot = result
            if let first = result.files.first {
                selection = first.path
                await show(first.path)
            }
        } catch { message = error.localizedDescription }
    }

    private func show(_ path: String) async {
        guard let snapshot, let file = snapshot.files.first(where: { $0.path == path }) else {
            return
        }
        busy = true
        defer { busy = false }
        preview = nil
        message = nil
        do { preview = try await review.preview(file, in: snapshot, unsaved: buffers()) } catch { message = error.localizedDescription }
    }

    private func perform(cleanup: Bool = false) {
        busy = true
        Task {
            defer { busy = false }
            do {
                guard let repo = await GitRepository.discover(from: review.project, runner: review.runner),
                      let host = agent.host, await host.agentConfirmGitTrust(repo) else { return }
                if cleanup {
                    let report = try await review.cleanup(buffers: buffers)
                    chat.archiveWorker(report)
                    dismiss()
                } else if let preview, canAct {
                    try await review.perform(preview, buffers: buffers)
                    if scope == .combined {
                        host.agentIntegratedFiles(Set([preview.file.oldPath, preview.file.path].compactMap { $0 }))
                    }
                    let receipt = scope == .combined ? "Applied to project" : "Discarded in worker"
                    await reload()
                    message = ([receipt + " · " + preview.file.path] + [message].compactMap { $0 }).joined(separator: "\n")
                }
            } catch { message = error.localizedDescription }
        }
    }
}
