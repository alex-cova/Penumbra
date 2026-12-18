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
                .fill(support.isSending ? Color.green : Color.gray)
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
                    .foregroundStyle(.red)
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
            Chart(support.benchmarkChart) { point in
                LineMark(
                    x: .value("Time", point.elapsed),
                    y: .value(title, point[keyPath: value])
                )
                .foregroundStyle(color)
            }
            .chartXAxisLabel("Seconds")
        }
    }

    private func summaryText(_ summary: HTTPLoadSummary) -> some View {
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
