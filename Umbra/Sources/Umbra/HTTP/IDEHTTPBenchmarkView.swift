import AppKit
import Charts
import SwiftUI

/// Live latency and requests/sec while a benchmark runs, then the bombardier-style summary.
struct IDEHTTPBenchmarkView: View {
    let support: IDEHTTPSupport
    let fontName: String
    let fontSize: Double

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if support.benchmarkChart.count < 2, support.isSending {
                waiting
            } else {
                charts
            }
            if let summary = support.benchmarkSummary {
                Divider()
                summaryText(summary)
            }
        }
        .background(IDEAppearance.ColorToken.editor)
    }

    private var header: some View {
        HStack(spacing: IDEAppearance.Spacing.sm) {
            Circle()
                .fill(support.isSending ? IDEAppearance.ColorToken.success : IDEAppearance.ColorToken.muted)
                .frame(width: 8, height: 8)
            Text(support.isSending ? "Benchmarking…" : "Benchmark finished")
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
            Spacer(minLength: 0)
            Text("\(support.benchmarkCompleted) requests")
                .font(IDEAppearance.Typography.monoSmall)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
            Text(String(format: "%.1f req/s", support.benchmarkRequestsPerSecond))
                .font(IDEAppearance.Typography.monoSmall)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
            if support.benchmarkErrors > 0 {
                Text("\(support.benchmarkErrors) errors")
                    .font(IDEAppearance.Typography.monoSmall)
                    .foregroundStyle(IDEAppearance.ColorToken.error)
            }
            if let previous = support.previousBenchmarkSummary {
                Text(String(format: "prev %.1f req/s", previous.requestsPerSecond))
                    .font(IDEAppearance.Typography.monoSmall)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
            }
        }
        .padding(.horizontal, IDEAppearance.Spacing.sm)
        .padding(.vertical, IDEAppearance.Spacing.xs)
    }

    private var waiting: some View {
        VStack(spacing: IDEAppearance.Spacing.xs) {
            ProgressView().controlSize(.small)
            Text("Collecting the first samples…")
                .font(IDEAppearance.Typography.body)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private static let currentRunLabel = "This run"
    private static let previousRunLabel = "Previous run"
    private static let previousRunColor = Color.orange

    private var charts: some View {
        VStack(spacing: IDEAppearance.Spacing.sm) {
            chart(title: "Latency (ms)", value: \.latencyMs, color: .blue)
            chart(title: "Requests/sec", value: \.requestsPerSecond, color: .green)
        }
        .padding(IDEAppearance.Spacing.sm)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func chart(
        title: String,
        value: KeyPath<HTTPLoadChartPoint, Double>,
        color: Color
    ) -> some View {
        VStack(alignment: .leading, spacing: IDEAppearance.Spacing.xs) {
            Text(title)
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
            // Each run is its own series (otherwise Charts joins both into one line) and
            // gets its own hue, so a re-run is distinguishable from the one before it.
            let hasPrevious = !support.previousBenchmarkChart.isEmpty
            Chart {
                ForEach(support.previousBenchmarkChart) { point in
                    LineMark(
                        x: .value("Time", point.elapsed),
                        y: .value(title, point[keyPath: value]),
                        series: .value("Run", Self.previousRunLabel)
                    )
                    .foregroundStyle(by: .value("Run", Self.previousRunLabel))
                }
                ForEach(support.benchmarkChart) { point in
                    LineMark(
                        x: .value("Time", point.elapsed),
                        y: .value(title, point[keyPath: value]),
                        series: .value("Run", Self.currentRunLabel)
                    )
                    .foregroundStyle(by: .value("Run", Self.currentRunLabel))
                }
            }
            .chartForegroundStyleScale([
                Self.previousRunLabel: Self.previousRunColor,
                Self.currentRunLabel: color
            ])
            .chartLegend(hasPrevious ? .visible : .hidden)
            .chartXAxisLabel("Seconds")
        }
    }

    private func summaryText(_ summary: HTTPLoadSummary) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: IDEAppearance.Spacing.sm) {
                Button("Copy Markdown") { copyMarkdown() }
                    .disabled(!support.canExportBenchmark)
                Button("Save JSON") { support.saveBenchmark(extension: "json") }
                    .disabled(!support.canExportBenchmark)
                Button("Save CSV") { support.saveBenchmark(extension: "csv") }
                    .disabled(!support.canExportBenchmark)
                saveResult
                Spacer(minLength: 0)
            }
            .padding(.horizontal, IDEAppearance.Spacing.sm)
            .padding(.top, IDEAppearance.Spacing.xs)
            ScrollView {
                Text(summary.text)
                    .font(.custom(fontName, size: fontSize))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(IDEAppearance.Spacing.sm)
            }
            .frame(maxHeight: 180)
        }
    }

    @ViewBuilder private var saveResult: some View {
        switch support.benchmarkSaveResult {
        case .saved(let url):
            Text("Saved \(url.lastPathComponent)")
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(url.path)
        case .failed(let message):
            Text(message)
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.error)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(message)
        case nil:
            EmptyView()
        }
    }

    private func copyMarkdown() {
        guard let markdown = support.benchmarkMarkdown() else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(markdown, forType: .string)
    }
}
