import AppKit
import JavaIntelligence
import SwiftUI

/// The report toolbar: event/thread pickers, view mode, search, transform chips,
/// compare/presentation/export menus, and the status line.
struct IDEProfilerHeader: View {
    @Bindable var session: IDEProfilerSession

    var body: some View {
        VStack(spacing: IDEAppearance.Spacing.xs) {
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
                compareMenu
                presentationMenu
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
                    .frame(width: 400)
                    IDESearchField(text: $session.searchText, placeholder: "Find method", font: IDEAppearance.Typography.caption) {
                        session.nextMatch()
                    }
                    .frame(maxWidth: 220)
                    searchStepper
                }
                if !session.zoomStack.isEmpty, session.mode == .flame, session.kind != .gc {
                    Button { session.zoomOut() } label: { Label("Zoom Out", systemImage: "minus.magnifyingglass") }
                        .controlSize(.small)
                        .keyboardShortcut(.escape, modifiers: [])
                    Button("Fit") { session.resetZoom() }
                        .controlSize(.small)
                        .help("Show the whole graph again")
                }
                Spacer(minLength: 0)
                Text(statusLine)
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                    .lineLimit(1)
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
            HStack(spacing: 2) {
                IDEIconButton(systemImage: "chevron.up", help: "Previous occurrence", isDisabled: matches.isEmpty) {
                    session.previousMatch()
                }
                IDEIconButton(systemImage: "chevron.down", help: "Next occurrence", isDisabled: matches.isEmpty) {
                    session.nextMatch()
                }
                Text(matches.isEmpty ? "no match" : "\((session.searchCursor % max(matches.count, 1)) + 1) of \(matches.count.formatted())")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                    .frame(minWidth: 52, alignment: .leading)
            }
            .ideIconButtonSize(.compact)
        }
    }

    /// Each "what if" as a removable chip, in the order applied.
    private var transformChips: some View {
        HStack(spacing: IDEAppearance.Spacing.xs) {
            if let title = session.baselineTitle {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.left.arrow.right")
                    switch session.baselineState {
                    case .loading:
                        Text("Reading baseline \(title)…").font(IDEAppearance.Typography.caption)
                    case .failed(let message):
                        Text("Baseline: \(message)").font(IDEAppearance.Typography.caption).foregroundStyle(IDEAppearance.ColorToken.error)
                    default:
                        Text("vs. \(title)").font(IDEAppearance.Typography.caption)
                        if let notice = session.comparisonCompatibility?.message {
                            let blocking = session.comparisonCompatibility?.isIncompatible ?? false
                            Image(systemName: blocking ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(blocking ? IDEAppearance.ColorToken.error : Color.yellow)
                                .help(notice)
                            Text(notice)
                                .font(IDEAppearance.Typography.caption)
                                .foregroundStyle(blocking ? IDEAppearance.ColorToken.error : IDEAppearance.ColorToken.muted)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                    Button { session.clearBaseline() } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain)
                        .help("Stop comparing")
                }
                .padding(.horizontal, IDEAppearance.Spacing.sm)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.orange.opacity(0.2)))
            }
            if let range = session.timeRange {
                HStack(spacing: 4) {
                    Image(systemName: "clock")
                    Text("\(session.formattedOffset(range.lowerBound)) – \(session.formattedOffset(range.upperBound))")
                        .font(IDEAppearance.Typography.caption)
                    Button { session.timeRange = nil } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain)
                        .help("Show the whole recording")
                }
                .padding(.horizontal, IDEAppearance.Spacing.sm)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.accentColor.opacity(IDEAppearance.Opacity.tintWash)))
            }
            ForEach(session.transforms) { transform in
                HStack(spacing: 4) {
                    Text(transform.title)
                        .font(IDEAppearance.Typography.caption)
                        .lineLimit(1)
                    Button { session.removeTransform(transform) } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain)
                        .help("Remove this filter")
                }
                .padding(.horizontal, IDEAppearance.Spacing.sm)
                .padding(.vertical, 3)
                .background(Capsule().fill(IDEAppearance.ColorToken.muted.opacity(IDEAppearance.Opacity.tintWash)))
            }
            ForEach(session.classFilters) { filter in
                HStack(spacing: 4) {
                    Image(systemName: "eye.slash")
                    Text(filter.title)
                        .font(IDEAppearance.Typography.caption)
                        .lineLimit(1)
                    Button { session.removeClassFilter(filter) } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain)
                        .help("Show these classes again")
                }
                .padding(.horizontal, IDEAppearance.Spacing.sm)
                .padding(.vertical, 3)
                .background(Capsule().fill(IDEAppearance.ColorToken.muted.opacity(IDEAppearance.Opacity.tintWash)))
            }
            if !session.transforms.isEmpty || !session.classFilters.isEmpty {
                Button("Clear Filters") {
                    session.transforms = []
                    session.classFilters = []
                }
                    .buttonStyle(.link)
                    .controlSize(.small)
            }
            Spacer(minLength: 0)
        }
    }

    /// Compare With Baseline: another open recording, a recent profiled run, or a file.
    private var compareMenu: some View {
        IDEProfilerCompareMenu(session: session)
    }

    private var presentationMenu: some View {
        IDEProfilerPresentationMenu(session: session)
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
        if profile.truncatedSamples > 0 { parts.append("\(profile.truncatedSamples.formatted()) samples truncated") }
        if profile.threadsOverLimit > 0 { parts.append("thread filter covers the first \(JavaProfile.maximumThreads.formatted()) threads") }
        let dropped = [profile.cpuSamplesTable, profile.allocationSamplesTable, profile.contentionSamplesTable].reduce(0) { $0 + $1.dropped }
        if dropped > 0 { parts.append("thread filter covers the first \(JavaSampleTable.capacity.formatted()) samples") }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }
    // MARK: - Export

    private func copyFolded() {
        guard let text = session.foldedStacks() else {
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func saveFolded() {
        guard let text = session.foldedStacks() else {
            return
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = (session.primaryRecording?.deletingPathExtension().lastPathComponent ?? "profile") + ".folded"
        guard panel.runModal() == .OK, let url = panel.url else {
            return
        }
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }

    private func copyImage() {
        guard let data = session.flameGraphView?.pngData(), let image = NSImage(data: data) else {
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([image])
    }

    private func saveImage() {
        guard let data = session.flameGraphView?.pngData() else {
            return
        }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = (session.primaryRecording?.deletingPathExtension().lastPathComponent ?? "profile") + ".png"
        guard panel.runModal() == .OK, let url = panel.url else {
            return
        }
        try? data.write(to: url)
    }

    private func saveRecording() {
        guard let source = session.primaryRecording else {
            return
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = source.lastPathComponent
        guard panel.runModal() == .OK, let url = panel.url else {
            return
        }
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.copyItem(at: source, to: url)
    }
}
