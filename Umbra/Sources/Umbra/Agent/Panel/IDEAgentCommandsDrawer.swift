import AgentKit
import AppKit
import SwiftUI

/// One command a chat ran, for the commands drawer.
struct IDEAgentCommandItem: Identifiable, Equatable {
    /// The tool call's entry, or the job's id when no card shows it.
    var id: UUID
    var line: String
    var isRunning: Bool
    var isError: Bool
    /// The output as the card shows it: live while it runs, the result once it finished.
    var output: String
    var workingDirectory: String?
    var startedAt: Date?
    var finishedAt: Date?
    var isInTranscript = true
    /// The managed job behind it; nil for a command Umbra did not start.
    var jobID: UUID?
    /// Where it came from and what can be done with it.
    var note: String?
    var canStop = false
    var canRerun = false
    /// Ended by a Stop, which is neither success nor failure.
    var isStopped = false

    var duration: Duration? {
        guard let startedAt, let finishedAt else {
            return nil
        }
        return .seconds(max(0, finishedAt.timeIntervalSince(startedAt)))
    }
}

/// The commands of a chat, in the order they ran: `run_command` (including `!command`), `gradle`,
/// `run_tests` and `maven` from the transcript, joined to the jobs Umbra started, plus the jobs no card
/// shows. Pure.
enum IDEAgentCommandLog {
    static let reportedNote = "Reported by the agent. Umbra did not start it, so it can't stop or rerun it."

    /// - Parameters:
    ///   - isExternalAgent: whether the chat's agent can run commands Umbra only hears about.
    ///   - helper: the title of the helper agent behind an external session, when it is one.
    static func items(
        _ entries: [IDEAgentEntry], jobs: [IDEAgentJob] = [], isExternalAgent: Bool = false,
        helper: (String) -> String? = { _ in nil }
    ) -> [IDEAgentCommandItem] {
        var unclaimed = jobs
        var items: [IDEAgentCommandItem] = entries.compactMap { entry in
            guard case .toolCall(let name) = entry.kind, let line = commandLine(name: name, arguments: entry.text) else {
                return nil
            }
            // Like the card: the streamed output in full when there is one, else the result.
            var item = IDEAgentCommandItem(
                id: entry.id, line: line, isRunning: entry.output == nil, isError: entry.output?.isError == true,
                output: entry.displayedOutput ?? "", workingDirectory: entry.workingDirectory,
                startedAt: entry.toolStartedAt, finishedAt: entry.toolFinishedAt)
            if let index = unclaimed.firstIndex(where: { isJob($0, of: entry) }) {
                let job = unclaimed.remove(at: index)
                item.jobID = job.id
                item.note = "\(job.originText) · \(job.stateText)"
                item.canStop = job.isRunning
                item.canRerun = !job.isRunning && job.cannotRerun == nil
                // A terminal left running outlives its call, whose card says it finished.
                item.isRunning = job.isRunning
                if !job.isRunning { item.isError = job.isError }
                item.isStopped = job.ending == .stopped
                if job.isRunning || item.output.isEmpty { item.output = job.output.text }
                if job.isRunning { item.finishedAt = nil }
                if item.workingDirectory == nil { item.workingDirectory = job.directory }
            } else if isExternalAgent {
                item.note = reportedNote
            }
            return item
        }
        for job in unclaimed {
            var item = IDEAgentCommandItem(
                id: job.id, line: job.command, isRunning: job.isRunning, isError: job.isError, output: job.output.text,
                workingDirectory: job.directory, startedAt: job.startedAt, finishedAt: job.endedAt)
            item.isInTranscript = false
            item.jobID = job.id
            item.isStopped = job.ending == .stopped
            let from = job.sessionID.flatMap(helper).map { "\($0)'s terminal" } ?? job.originText
            item.note = "\(from) · \(job.stateText)"
            item.canStop = job.isRunning
            item.canRerun = !job.isRunning && job.cannotRerun == nil
            let later = items.firstIndex { ($0.startedAt ?? .distantPast) > job.startedAt }
            items.insert(item, at: later ?? items.endIndex)
        }
        return items
    }

    /// Providers reuse call ids across turns, so the times have to agree too.
    private static func isJob(_ job: IDEAgentJob, of entry: IDEAgentEntry) -> Bool {
        guard let callID = entry.callID, job.callID == callID else {
            return false
        }
        let slack: TimeInterval = 5
        if let start = entry.toolStartedAt, (job.endedAt ?? .distantFuture) < start.addingTimeInterval(-slack) {
            return false
        }
        if let end = entry.toolFinishedAt, job.startedAt > end.addingTimeInterval(slack) {
            return false
        }
        return true
    }

    static func commandLine(name: String, arguments: String) -> String? {
        if let line = IDEAgentToolSummary.commandLine(name: name, arguments: arguments) {
            return line
        }
        guard name == "maven", let object = (try? JSONValue(parsing: arguments))?.objectValue else {
            return nil
        }
        let goals = object["goals"]?.arrayValue?.compactMap(\.stringValue) ?? []
        guard !goals.isEmpty else {
            return nil
        }
        let options = object["options"]?.arrayValue?.compactMap(\.stringValue) ?? []
        return (["mvn"] + goals + options).joined(separator: " ")
    }
}

/// A drawer between the transcript and the message box: the chat's commands, and the output of the one
/// selected (the newest until another is picked), following while it runs. It is not a shell: a job can be
/// stopped or run again, nothing more.
struct IDEAgentCommandsDrawer: View {
    let items: [IDEAgentCommandItem]
    let close: () -> Void
    let showInTranscript: (UUID) -> Void
    var stop: (UUID) -> Void = { _ in }
    var rerun: (UUID) -> Void = { _ in }

    @State private var selectedID: UUID?

    static let height: CGFloat = 260
    private static let rowHeight: CGFloat = 22
    private static let listHeight: CGFloat = 88

    private var selected: IDEAgentCommandItem? {
        items.first { $0.id == selectedID } ?? items.last
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: IDEAppearance.Spacing.xs) {
                Text("Commands")
                    .font(IDEAppearance.Typography.sectionHeader)
                    .foregroundStyle(IDEAppearance.ColorToken.foreground)
                Text("\(items.count)")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                Spacer(minLength: 0)
                if let selected {
                    if let job = selected.jobID, selected.canStop {
                        IDEIconButton(systemImage: "stop.circle", help: "Stop This Command") { stop(job) }
                    }
                    if let job = selected.jobID, selected.canRerun {
                        IDEIconButton(systemImage: "arrow.clockwise", help: "Run Again: \(selected.line)") {
                            selectedID = nil
                            rerun(job)
                        }
                    }
                    IDEIconButton(systemImage: "doc.on.doc", help: "Copy Output") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(selected.output, forType: .string)
                    }
                    if selected.isInTranscript {
                        IDEIconButton(systemImage: "text.line.first.and.arrowtriangle.forward", help: "Show in Transcript") {
                            showInTranscript(selected.id)
                        }
                    }
                }
                IDEIconButton(systemImage: "xmark", help: "Close Commands", action: close)
            }
            .padding(.horizontal, IDEAppearance.Spacing.sm)
            .padding(.vertical, IDEAppearance.Spacing.xs)

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(items) { item in
                            row(item).id(item.id)
                        }
                    }
                }
                // As tall as its rows, up to about four; the output gets the rest.
                .frame(height: min(Self.listHeight, CGFloat(items.count) * Self.rowHeight))
                .onAppear { if let last = items.last { proxy.scrollTo(last.id, anchor: .bottom) } }
                .onChange(of: items.count) { if selectedID == nil, let last = items.last { proxy.scrollTo(last.id, anchor: .bottom) } }
            }
            Divider().overlay(IDEAppearance.ColorToken.border)
            if let selected {
                HStack(spacing: IDEAppearance.Spacing.sm) {
                    if let directory = selected.workingDirectory {
                        Text(directory).lineLimit(1).truncationMode(.middle).help(directory)
                    }
                    Spacer(minLength: 0)
                    if let duration = selected.duration {
                        Text(duration.formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated)))
                    } else if let start = selected.startedAt {
                        Text(start, style: .timer)
                    }
                }
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
                .padding(.horizontal, IDEAppearance.Spacing.sm)
                if let note = selected.note {
                    Text(note)
                        .font(IDEAppearance.Typography.caption)
                        .foregroundStyle(IDEAppearance.ColorToken.muted)
                        .lineLimit(2)
                        .padding(.horizontal, IDEAppearance.Spacing.sm)
                }
            }
            IDEAgentOutputTextView(text: selected?.output ?? "", isError: selected?.isError == true)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(height: Self.height)
        .background(IDEAppearance.ColorToken.card)
        .clipShape(RoundedRectangle(cornerRadius: IDEAppearance.Radius.card, style: .continuous))
        .padding(.horizontal, IDEAppearance.Spacing.sm)
        .padding(.bottom, IDEAppearance.Spacing.xs)
    }

    private func row(_ item: IDEAgentCommandItem) -> some View {
        Button { selectedID = item.id } label: {
            HStack(spacing: IDEAppearance.Spacing.xs) {
                Group {
                    if item.isRunning {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: item.isStopped ? "stop.circle" : item.isError ? "xmark.circle.fill" : "checkmark.circle")
                            .foregroundStyle(item.isError ? IDEAppearance.ColorToken.error : IDEAppearance.ColorToken.muted)
                    }
                }
                .frame(width: 14)
                Text(item.line)
                    .font(IDEAppearance.Typography.monoSmall)
                    .foregroundStyle(IDEAppearance.ColorToken.foreground)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, IDEAppearance.Spacing.sm)
            .frame(height: Self.rowHeight)
            .background(item.id == selected?.id ? IDEAppearance.ColorToken.selection : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(item.line)
        .accessibilityLabel(
            "\(item.line), \(item.isRunning ? "running" : item.isStopped ? "stopped" : item.isError ? "failed" : "finished")")
    }
}

/// Read-only monospaced output in an `NSTextView`: outputs reach 200 KB (`IDEAgentLiveOutput.limit`), which a
/// SwiftUI `Text` lays out slowly. Follows the end while the user has not scrolled up.
struct IDEAgentOutputTextView: NSViewRepresentable {
    let text: String
    let isError: Bool

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = false
        if let textView = scroll.documentView as? NSTextView {
            textView.isEditable = false
            textView.isSelectable = true
            textView.drawsBackground = false
            textView.textContainerInset = NSSize(width: 6, height: 6)
            textView.isAutomaticLinkDetectionEnabled = false
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let textView = scroll.documentView as? NSTextView else {
            return
        }
        let color = isError ? NSColor(IDEAppearance.ColorToken.error) : NSColor(IDEAppearance.ColorToken.foreground)
        let shown = text.isEmpty ? "No output yet." : text
        guard textView.string != shown || context.coordinator.isError != isError else {
            return
        }
        context.coordinator.isError = isError
        let clip = scroll.contentView
        let wasAtEnd = clip.bounds.maxY >= (textView.frame.height - 24)
        textView.textStorage?.setAttributedString(NSAttributedString(string: shown, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular),
            .foregroundColor: text.isEmpty ? NSColor(IDEAppearance.ColorToken.muted) : color
        ]))
        if wasAtEnd { textView.scrollToEndOfDocument(nil) }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        var isError: Bool?
    }
}
