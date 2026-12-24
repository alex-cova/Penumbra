import AppKit
import JavaIntelligence
import SwiftUI
import UniformTypeIdentifiers

/// The report toolbar: event/thread pickers, view mode, search, transform chips,
/// compare/presentation/export menus, and the status line.
struct IDEProfilerHeader: View {
    @Bindable var session: IDEProfilerSession

    var body: some View {
        let status = statusLine
        return VStack(spacing: IDEAppearance.Spacing.xs) {
            HStack(spacing: IDEAppearance.Spacing.sm) {
                Picker("Event", selection: $session.kind) {
                    ForEach(IDEProfilerSession.Kind.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 320)
                .disabled(session.profile == nil)

                if session.kind != .gc, !session.threadNames.isEmpty {
                    Picker("Thread", selection: $session.thread) {
                        Text("All Threads").tag(String?.none)
                        ForEach(session.threadNames, id: \.self) { Text($0).tag(String?.some($0)) }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 180)
                }
                Spacer(minLength: 0)
                IDEProfilerCompareMenu(session: session)
                IDEProfilerPresentationMenu(session: session)
                exportMenu
            }
            .ideIconButtonSize(.compact)
            HStack(spacing: IDEAppearance.Spacing.sm) {
                if session.kind != .gc {
                    Picker("View", selection: $session.mode) {
                        ForEach(IDEProfilerSession.Mode.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(minWidth: 280, maxWidth: 400)
                    IDESearchField(text: $session.searchText, placeholder: "Find method", font: IDEAppearance.Typography.caption) {
                        session.nextMatch()
                    }
                    .frame(maxWidth: 220)
                    searchStepper
                }
                if !session.zoomStack.isEmpty, session.mode == .flame, session.kind != .gc {
                    Button { session.zoomOut() } label: { Label("Zoom Out", systemImage: "minus.magnifyingglass") }
                        .controlSize(.small)
                        // Escape zooms out from the graph itself (`IDEFlameGraphNSView.keyDown`). As a
                        // window shortcut it took the key from the completion popup and the find bar.
                    Button("Fit") { session.resetZoom() }
                        .controlSize(.small)
                        .help("Show the whole graph again")
                }
                Spacer(minLength: 0)
                Text(status)
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                    .lineLimit(1)
                    .help(status)
            }
            if !session.transforms.isEmpty || !session.classFilters.isEmpty || session.timeRange != nil
                || session.baselineTitle != nil {
                transformChips
            }
        }
        .padding(.horizontal, IDEAppearance.Spacing.sm)
        .padding(.vertical, IDEAppearance.Spacing.xs)
    }

    /// Previous / next match and "3 of 12", shown while there is a search.
    @ViewBuilder
    private var searchStepper: some View {
        let matches = session.searchMatches
        if !session.searchText.trimmingCharacters(in: .whitespaces).isEmpty {
            HStack(spacing: IDEAppearance.Spacing.xxs) {
                IDEIconButton(systemImage: "chevron.up", help: "Previous occurrence", isDisabled: matches.isEmpty) {
                    session.previousMatch()
                }
                IDEIconButton(systemImage: "chevron.down", help: "Next occurrence", isDisabled: matches.isEmpty) {
                    session.nextMatch()
                }
                Text(matches.isEmpty ? "No matches" : "\((session.searchCursor % max(matches.count, 1)) + 1) of \(matches.count.formatted())")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                    .frame(minWidth: 64, alignment: .leading)
            }
            .ideIconButtonSize(.compact)
        }
    }

    /// Each "what if" as a removable chip, in the order applied.
    private var transformChips: some View {
        let muted = IDEAppearance.ColorToken.muted.opacity(IDEAppearance.Opacity.tintWash)
        return HStack(spacing: IDEAppearance.Spacing.xs) {
            if let title = session.baselineTitle {
                IDEProfilerChip(
                    systemImage: "arrow.left.arrow.right",
                    fill: IDEAppearance.ColorToken.gitModified.opacity(IDEAppearance.Opacity.tintWash),
                    removeLabel: "Stop comparing", onRemove: session.clearBaseline
                ) {
                    baselineContent(title: title)
                }
            }
            if let range = session.timeRange {
                IDEProfilerChip(
                    systemImage: "clock",
                    fill: IDEAppearance.ColorToken.accent.opacity(IDEAppearance.Opacity.tintWash),
                    removeLabel: "Show the whole recording",
                    onRemove: { session.timeRange = nil },
                    content: {
                        Text("\(session.formattedOffset(range.lowerBound)) - \(session.formattedOffset(range.upperBound))")
                            .font(IDEAppearance.Typography.caption)
                    })
            }
            ForEach(session.transforms) { transform in
                IDEProfilerChip(
                    fill: muted,
                    removeLabel: "Remove this filter",
                    onRemove: { session.removeTransform(transform) },
                    content: {
                        Text(transform.title).font(IDEAppearance.Typography.caption).lineLimit(1)
                    })
            }
            ForEach(session.classFilters) { filter in
                IDEProfilerChip(
                    systemImage: "eye.slash", fill: muted,
                    removeLabel: "Show these classes again",
                    onRemove: { session.removeClassFilter(filter) },
                    content: {
                        Text(filter.title).font(IDEAppearance.Typography.caption).lineLimit(1)
                    })
            }
            if !session.transforms.isEmpty || !session.classFilters.isEmpty {
                Button("Clear Filters", action: clearFilters)
                    .buttonStyle(.link)
                    .controlSize(.small)
            }
            Spacer(minLength: 0)
        }
    }

    /// What the baseline chip says: that it is being read, why it failed, or what it is compared with.
    @ViewBuilder
    private func baselineContent(title: String) -> some View {
        switch session.baselineState {
        case .loading:
            Text("Reading baseline \(title)…").font(IDEAppearance.Typography.caption)
        case .failed(let message):
            Text("Baseline: \(message)")
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.error)
        default:
            Text("vs. \(title)").font(IDEAppearance.Typography.caption)
            if let notice = session.comparisonCompatibility?.message {
                let blocking = session.comparisonCompatibility?.isIncompatible ?? false
                let tone = blocking ? IDEAppearance.ColorToken.error : IDEAppearance.ColorToken.gitModified
                Image(systemName: blocking ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(tone)
                    .accessibilityLabel(blocking ? "Cannot compare" : "Comparison warning")
                    .help(notice)
                Text(notice)
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(blocking ? IDEAppearance.ColorToken.error : IDEAppearance.ColorToken.muted)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
    }

    private func clearFilters() {
        session.transforms = []
        session.classFilters = []
    }

    private var exportMenu: some View {
        IDEIconMenu(systemImage: "square.and.arrow.up", help: "Export", isDisabled: session.profile == nil) {
            Button("Copy Flame Graph Image") { copyImage() }
                .disabled(session.mode != .flame || session.kind == .gc)
            Button("Save Flame Graph Image…") { saveImage() }
                .disabled(session.mode != .flame || session.kind == .gc)
            Divider()
            Button("Copy Folded Stacks") { copyFolded() }
            Button("Save Folded Stacks…") { saveFolded() }
            Divider()
            Button("Save a Copy of the Recording…") { saveRecording() }
            Button("Reveal in Finder") {
                if let url = session.primaryRecording { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }
            Button("Open as Hex") { session.openAsHex?() }
        }
    }

    private var statusLine: String {
        guard let profile = session.profile else {
            return session.summaryLine
        }
        var parts = [session.totalDescription]
        if profile.cpu.isTruncated || profile.allocation.isTruncated || profile.contention.isTruncated {
            parts.append("some stacks folded into (other)")
        }
        if profile.samplesWithoutJavaStack > 0 {
            parts.append("\(profile.samplesWithoutJavaStack.formatted()) native samples without a Java stack left out")
        }
        if profile.truncatedSamples > 0 { parts.append("\(profile.truncatedSamples.formatted()) samples truncated") }
        if profile.threadsOverLimit > 0 { parts.append("thread filter covers the first \(JavaProfile.maximumThreads.formatted()) threads") }
        let dropped = [profile.cpuSamplesTable, profile.allocationSamplesTable, profile.contentionSamplesTable].reduce(0) { $0 + $1.dropped }
        if dropped > 0 { parts.append("thread filter covers the first \(JavaSampleTable.capacity.formatted()) samples") }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

extension IDEProfilerHeader {
    // MARK: - Export

    private func copyFolded() {
        guard let text = session.foldedStacks() else {
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func saveFolded() {
        guard let text = session.foldedStacks(), let url = chooseDestination(extension: "folded") else {
            return
        }
        write { try text.write(to: url, atomically: true, encoding: .utf8) }
    }

    private func copyImage() {
        guard let data = session.flameGraphView?.pngData(), let image = NSImage(data: data) else {
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([image])
    }

    private func saveImage() {
        guard let data = session.flameGraphView?.pngData(), let url = chooseDestination(extension: "png", type: .png) else {
            return
        }
        write { try data.write(to: url, options: .atomic) }
    }

    /// Copies the recording next to where it is going and swaps it in, so a failed copy leaves an
    /// existing file alone and saving onto the recording itself cannot delete it.
    private func saveRecording() {
        guard let source = session.primaryRecording else {
            return
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = source.lastPathComponent
        guard panel.runModal() == .OK, let url = panel.url else {
            return
        }
        write {
            let manager = FileManager.default
            let staged = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).partial")
            try manager.copyItem(at: source, to: staged)
            if manager.fileExists(atPath: url.path) {
                _ = try manager.replaceItemAt(url, withItemAt: staged)
            } else {
                try manager.moveItem(at: staged, to: url)
            }
        }
    }

    /// A save panel named after the recording, or nil when it was cancelled.
    private func chooseDestination(extension pathExtension: String, type: UTType? = nil) -> URL? {
        let panel = NSSavePanel()
        if let type { panel.allowedContentTypes = [type] }
        let name = session.primaryRecording?.deletingPathExtension().lastPathComponent ?? "profile"
        panel.nameFieldStringValue = name + "." + pathExtension
        return panel.runModal() == .OK ? panel.url : nil
    }

    /// Runs a write and tells the user when it failed, instead of dropping the error.
    private func write(_ operation: () throws -> Void) {
        do {
            try operation()
        } catch {
            var alert = IDEAlert.notice(
                "The Recording Could Not Be Saved", detail: error.localizedDescription, style: .warning)
            alert.runModal()
        }
    }
}
