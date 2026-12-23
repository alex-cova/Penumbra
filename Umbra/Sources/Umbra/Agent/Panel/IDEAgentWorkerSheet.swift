import SwiftUI

struct IDEAgentWorkerSheet: View {
    let agent: IDEAgentController
    let manage: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.pinnedConversation) private var pinned
    @State private var tasks: [IDEAgentWorkers.Assignment] = []
    @State private var limit = 2

    private var workers: IDEAgentWorkers { agent.workers }

    private var ready: Bool {
        agent.projectRoot != nil && !tasks.isEmpty && tasks.allSatisfy { task in
            !task.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !task.choice.model.isEmpty
                && agent.settings.hasAcceptedDisclosure(for: task.choice.provider)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Delegate Tasks").font(.title2.bold())
            Text(agent.projectRoot?.path ?? "Open a project folder first.")
                .foregroundStyle(IDEAppearance.ColorToken.muted).lineLimit(1).truncationMode(.middle)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(workers.failures.indices, id: \.self) { index in
                        Label(workers.failures[index], systemImage: "exclamationmark.triangle")
                            .foregroundStyle(IDEAppearance.ColorToken.warning).textSelection(.enabled)
                    }
                    ForEach(agent.conversations.filter { chat in
                        chat.delegation?.batchID == workers.batchID
                            || (chat.id == agent.selectedID && chat.delegation?.branch != nil)
                    }) { chat in
                        HStack {
                            Button(chat.title) {
                                agent.select(chat.id)
                                dismiss()
                            }
                            .lineLimit(1)
                            Spacer()
                            Text(chat.isRunning ? chat.status ?? "Running" : chat.activityOutcome)
                            IDEAgentWorkerReviewButton(agent: agent, chat: chat)
                            if chat.isRunning { Button("Stop") { chat.stop() } }
                        }
                        Divider()
                    }
                    if workers.busy {
                        HStack {
                            Text("\(workers.running) running · \(workers.pending.count) waiting")
                            Spacer()
                            Button("Cancel Waiting") { workers.cancelPending() }
                                .disabled(workers.pending.isEmpty)
                        }
                        ForEach(workers.pending) { task in
                            Text(task.prompt).lineLimit(2).foregroundStyle(IDEAppearance.ColorToken.muted)
                        }
                    } else {
                        ForEach($tasks) { $task in
                            TextField("Describe the task", text: $task.prompt, axis: .vertical)
                                .lineLimit(2...6).textFieldStyle(.roundedBorder)
                            HStack {
                                IDEAIModelPicker(
                                    settings: agent.settings,
                                    choice: task.choice,
                                    mode: .worker,
                                    onSelect: { task.choice = $0 },
                                    onManage: {
                                        dismiss()
                                        manage()
                                    })
                                Spacer()
                                Picker("Access", selection: $task.writes) {
                                    Text("Read only").tag(false)
                                    Text("Edit in worktree").tag(true)
                                }
                                .labelsHidden().fixedSize()
                                Button("Remove Task", systemImage: "minus.circle") {
                                    tasks.removeAll { $0.id == task.id }
                                }
                                .labelStyle(.iconOnly).disabled(tasks.count == 1)
                            }
                            if !agent.settings.hasAcceptedDisclosure(for: task.choice.provider) {
                                Text("Allow sending to \(task.choice.provider.title) in Agent settings first.")
                                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                            }
                            Divider()
                        }
                        Button("Add Task", systemImage: "plus", action: addTask)
                    }
                }
                .padding(4)
            }
            Text("Each task opens its own native chat with file tools only. "
                + "Writers edit a separate branch from the project’s committed HEAD. "
                + "Uncommitted changes stay in the original checkout.")
                .font(IDEAppearance.Typography.caption).foregroundStyle(IDEAppearance.ColorToken.muted).fixedSize(horizontal: false, vertical: true)
            HStack {
                if !workers.busy {
                    Stepper("Run up to \(limit) at once", value: $limit, in: 1...4).fixedSize()
                }
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                if !workers.busy {
                    Button("Delegate") {
                        workers.start(tasks, limit: limit, agent: agent, parent: pinned)
                        tasks.removeAll()
                        addTask()
                    }
                    .disabled(!ready).buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(20)
        .frame(width: 560, height: 460)
        .onAppear { if tasks.isEmpty { addTask() } }
    }

    private func addTask() {
        var choice = tasks.last?.choice ?? agent.shown(pinned).effectiveChoice
        choice.acpAgentID = nil
        tasks.append(.init(choice: choice))
    }
}
