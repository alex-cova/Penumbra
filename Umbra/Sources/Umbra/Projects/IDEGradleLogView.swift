import AppKit
import JavaIntelligence
import SwiftUI

/// A bounded text viewport over the disk-backed byte log. The byte position stays stable while
/// new output arrives when auto-follow is paused.
struct IDEGradleLogView: View {
// swiftlint:disable:previous type_body_length
    let log: GradleSessionLog
    let notes: [String]
    let fontName: String
    let fontSize: Double
    let isVisible: Bool

    @State private var end: UInt64 = 0
    @State private var anchoredEnd: UInt64?
    @State private var start: UInt64 = 0
    @State private var follow = true
    @State private var query = ""
    @State private var match: Range<UInt64>?
    @State private var searchStatus: String?
    @State private var searchTask: Task<Void, Never>?
    @State private var loaded = IDEProjectConsoleLog()
    @State private var loadedStart: UInt64?
    @State private var openAtEnd = true
    @State private var selection: IDEGradleLogSelection?
    @State private var isSelecting = false
    @State private var loadedBytes: Range<UInt64> = 0..<0

    private static let window: UInt64 = 16 * 1_024
    /// Decoded text above this is not put on the pasteboard; Export Selection writes the bytes instead.
    nonisolated static let copyLimit = 32 * 1_024 * 1_024

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: IDEAppearance.Spacing.sm) {
                IDEIconButton(systemImage: "chevron.left", help: "Previous Log Page", action: previousPage)
                    .disabled(start == 0)
                IDEIconButton(systemImage: "chevron.right", help: "Next Log Page", action: nextPage)
                    .disabled(start + Self.window >= end)
                Toggle("Follow Tail", isOn: $follow).toggleStyle(.checkbox)
                IDESearchField(text: $query, placeholder: "Search log", font: IDEAppearance.Typography.caption, onSubmit: findNext)
                    .frame(maxWidth: 180)
                    .onChange(of: query) { _, _ in
                        match = nil
                        searchStatus = nil
                        searchTask?.cancel()
                    }
                IDEIconButton(systemImage: "magnifyingglass", help: "Find Next in Full Log", action: findNext)
                    .disabled(query.isEmpty)
                IDEIconButton(systemImage: "square.and.arrow.up", help: "Export Full Gradle Log", action: exportLog)
                Text(searchStatus ?? selectionStatus ?? "Byte \(start.formatted()) of \(end.formatted())")
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                Spacer(minLength: 0)
            }
            .font(IDEAppearance.Typography.caption)
            .ideIconButtonSize(.compact)
            .padding(.horizontal, IDEAppearance.Spacing.sm)
            Divider()
            IDEProjectConsoleView(log: loaded, fontName: fontName, fontSize: fontSize,
                                  onReadEarlierOutput: pauseFollow, onScrollPastPage: scrollPastPage,
                                  scrollToEndOnReplacement: follow || openAtEnd, byteSelection: byteSelection)
        }
        .task(id: isVisible ? ObjectIdentifier(log) : nil) {
            guard isVisible else {
                return
            }
            await followLog()
        }
        .task(id: visiblePage) {
            guard let page = visiblePage else {
                return
            }
            let old = loaded
            let lines = await Self.readPage(log, page)
            guard !Task.isCancelled else {
                return
            }
            var next = old
            next.reset()
            if page.start == 0 { next.appendNotes(page.notes.prefix(3)) }
            for line in lines { next.appendProcessLine(line) }
            if page.end == end { next.appendNotes(page.notes.dropFirst(3)) }
            loadedStart = page.start
            loadedBytes = page.start..<page.end
            loaded = next
        }
        .onChange(of: ObjectIdentifier(log)) { _, _ in
            start = 0
            end = 0
            follow = true
            anchoredEnd = nil
            loadedStart = nil
            loadedBytes = 0..<0
            selection = nil
            openAtEnd = true
            match = nil
            searchStatus = nil
            searchTask?.cancel()
            loaded.reset()
        }
        .onChange(of: follow) { _, following in anchoredEnd = following ? nil : end }
        .onDisappear { searchTask?.cancel() }
    }

    private var selectionStatus: String? {
        selection.map { "\($0.byteCount.formatted()) bytes selected" }
    }

    private var byteSelection: IDEConsoleByteSelection {
        IDEConsoleByteSelection(
            current: { selection },
            pageBytes: loadedBytes,
            canPage: { forward in forward ? pageEnd < end : start > 0 },
            onChange: { selection = $0; searchStatus = nil },
            onSelectAll: { selection = .all(of: log.snapshot.bytes); searchStatus = nil },
            onCopy: copySelection,
            onExport: exportSelection,
            onPage: { forward in if forward { nextPage() } else { previousPage() } },
            onDragging: { isSelecting = $0 }
        )
    }

    private var pageEnd: UInt64 { min(start + Self.window, max(anchoredEnd ?? end, start)) }
    private var visiblePage: Page? {
        isVisible ? Page(logID: ObjectIdentifier(log), start: start, end: pageEnd, notes: notes) : nil
    }

    private func followLog() async {
        while !Task.isCancelled {
            let bytes = log.snapshot.bytes
            if bytes != end { end = bytes }
            if follow {
                let tailStart = bytes > Self.window ? bytes - Self.window : 0
                if start != tailStart, !isSelecting { start = tailStart }
            }
            try? await Task.sleep(for: .milliseconds(60))
        }
    }

    private func previousPage() {
        guard start > 0 else {
            return
        }
        follow = false
        anchoredEnd = end
        openAtEnd = true
        start = start > Self.window ? start - Self.window : 0
    }

    private func nextPage() {
        guard pageEnd < end else {
            return
        }
        follow = false
        anchoredEnd = end
        openAtEnd = false
        start = pageEnd
    }

    private func pauseFollow() {
        guard follow else {
            return
        }
        anchoredEnd = end
        follow = false
    }

    private func scrollPastPage(earlier: Bool) {
        guard loadedStart == start else {
            return
        }
        if earlier { previousPage() } else { nextPage() }
    }

    private func findNext() {
        searchTask?.cancel()
        let request = query
        let from = match?.upperBound ?? 0
        searchStatus = "Searching…"
        searchTask = Task {
            do {
                let result = try await Self.search(log, request, from: from)
                guard !Task.isCancelled else {
                    return
                }
                match = result
                if let result {
                    follow = false
                    anchoredEnd = end
                    openAtEnd = false
                    start = result.lowerBound
                    searchStatus = "Match at byte \(result.lowerBound.formatted())"
                } else {
                    searchStatus = "No further matches"
                }
            } catch is CancellationError {
                return
            } catch {
                searchStatus = error.localizedDescription
            }
        }
    }

    private func exportLog() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "gradle.log"
        panel.begin { response in
            guard response == .OK, let url = panel.url else {
                return
            }
            Task { @MainActor in
                do {
                    try await Self.export(log, url)
                    searchStatus = "Exported \(url.lastPathComponent)"
                } catch {
                    searchStatus = error.localizedDescription
                }
            }
        }
    }

    private func copySelection() {
        guard let range = selection?.range, !range.isEmpty else {
            return
        }
        searchStatus = "Copying…"
        Task {
            do {
                let text = try await Self.decodedText(log, range)
                guard let text else {
                    searchStatus = "Selection is too large to copy. Use Export Selection… for its exact bytes."
                    return
                }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                searchStatus = "Copied \(range.count.formatted()) bytes"
            } catch {
                searchStatus = error.localizedDescription
            }
        }
    }

    private func exportSelection() {
        guard let range = selection?.range, !range.isEmpty else {
            return
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "gradle-selection.log"
        panel.begin { response in
            guard response == .OK, let url = panel.url else {
                return
            }
            Task { @MainActor in
                do {
                    try await Self.export(log, range, url)
                    searchStatus = "Exported \(range.count.formatted()) bytes to \(url.lastPathComponent)"
                } catch {
                    searchStatus = error.localizedDescription
                }
            }
        }
    }

    private struct Page: Equatable {
        let logID: ObjectIdentifier
        let start: UInt64
        let end: UInt64
        let notes: [String]
    }

    @concurrent private static func readPage(_ log: GradleSessionLog, _ page: Page) async -> [IDEProjectOutputLine] {
        do {
            return try log.displaySourceLines(in: page.start..<page.end).map { sourceLine in
                IDEProjectOutputLine(stream: sourceLine.stream == .stdout ? .stdout : .stderr, text: sourceLine.text, source: sourceLine.source)
            }
        } catch {
            return [IDEProjectOutputLine(stream: .stderr, text: "Could not read the Gradle log.")]
        }
    }

    @concurrent private static func search(_ log: GradleSessionLog, _ query: String, from: UInt64) async throws -> Range<UInt64>? {
        try log.find(query, from: from)
    }

    @concurrent private static func export(_ log: GradleSessionLog, _ url: URL) async throws {
        try log.export(to: url)
    }

    @concurrent private static func export(_ log: GradleSessionLog, _ range: Range<UInt64>, _ url: URL) async throws {
        try log.export(range: range, to: url)
    }

    /// The decoded text of a byte range, or nil when it is longer than the copy limit.
    @concurrent private static func decodedText(_ log: GradleSessionLog, _ range: Range<UInt64>) async throws -> String? {
        var text = ""
        text.reserveCapacity(Int(min(range.count, copyLimit)))
        let truncated = try log.displayText(in: range, limit: copyLimit) { text += $0 }
        return truncated ? nil : text
    }

}

private extension IDEProjectConsoleLog {
    mutating func appendNotes(_ notes: some Sequence<String>) {
        for note in notes { appendNote(note) }
    }
}
