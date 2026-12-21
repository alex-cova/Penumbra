import SwiftUI

/// What the Repeated Requests or Benchmark sheet is editing. The request is the one at `line`.
struct IDEHTTPLoadDraft: Identifiable, Equatable {
    enum Kind: Equatable {
        case repeated
        case benchmark
    }

    let id = UUID()
    var kind: Kind
    var line: Int
    var fileURL: URL?
}

struct IDEHTTPLoadSheet: View {
    @Environment(IDEWorkspace.self) private var workspace
    let draft: IDEHTTPLoadDraft

    @State private var count = HTTPRepeatOptions.default.count
    @State private var timeout = Int(HTTPRepeatOptions.default.timeout)
    @State private var waitMilliseconds = HTTPRepeatOptions.default.waitMilliseconds
    @State private var connections = HTTPBenchmarkOptions.default.connections
    @State private var duration = Int(HTTPBenchmarkOptions.default.duration)
    @State private var requestLimit = HTTPBenchmarkOptions.default.requestLimit
    @State private var warmupSeconds = HTTPBenchmarkOptions.default.warmupSeconds
    @State private var warmupRequests = HTTPBenchmarkOptions.default.warmupRequests
    @State private var rampSeconds = HTTPBenchmarkOptions.default.rampSeconds

    var body: some View {
        VStack(alignment: .leading, spacing: IDEAppearance.Spacing.md) {
            Text(draft.kind == .repeated ? "Repeated Requests" : "Benchmark")
                .font(IDEAppearance.Typography.sectionHeader)
            Text(draft.kind == .repeated
                 ? "Send this request several times, waiting between each one."
                 : "Send this request from several connections at once and chart the latency.")
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
                .fixedSize(horizontal: false, vertical: true)

            if draft.kind == .repeated {
                stepper("Requests", value: $count, range: HTTPLoadLimits.repeatCount)
                stepper("Timeout (seconds)", value: $timeout, range: HTTPLoadLimits.timeoutSeconds)
                stepper("Wait between requests (ms)", value: $waitMilliseconds, range: HTTPLoadLimits.waitMilliseconds)
            } else {
                stepper("Connections", value: $connections, range: HTTPLoadLimits.connections)
                stepper("Duration (seconds)", value: $duration, range: HTTPLoadLimits.durationSeconds)
                stepper("Request limit (0 = duration only)", value: $requestLimit, range: HTTPLoadLimits.requestLimit)
                stepper("Timeout (seconds)", value: $timeout, range: HTTPLoadLimits.timeoutSeconds)
                stepper("Warm-up (seconds)", value: $warmupSeconds, range: HTTPLoadLimits.warmupSeconds)
                stepper("Warm-up requests", value: $warmupRequests, range: HTTPLoadLimits.warmupRequests)
                stepper("Ramp every (seconds, 0 = off)", value: $rampSeconds, range: HTTPLoadLimits.rampSeconds)
            }

            HStack {
                Spacer()
                Button("Cancel") { workspace.httpSupport.loadDraft = nil }
                    .keyboardShortcut(.cancelAction)
                Button(draft.kind == .repeated ? "Start" : "Benchmark") {
                    start()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(IDEAppearance.Spacing.md)
        .frame(minWidth: 360)
    }

    private func stepper(_ title: String, value: Binding<Int>, range: ClosedRange<Int>) -> some View {
        Stepper(value: value, in: range) {
            HStack {
                Text(title)
                Spacer()
                Text("\(value.wrappedValue)")
                    .font(IDEAppearance.Typography.monoSmall)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                    .frame(minWidth: 48, alignment: .trailing)
            }
        }
    }

    private func start() {
        let draft = self.draft
        workspace.httpSupport.loadDraft = nil
        if draft.kind == .repeated {
            workspace.startHTTPRepeat(
                line: draft.line,
                fileURL: draft.fileURL,
                options: HTTPRepeatOptions(count: count, timeout: TimeInterval(timeout), waitMilliseconds: waitMilliseconds)
            )
        } else {
            workspace.startHTTPBenchmark(
                line: draft.line,
                fileURL: draft.fileURL,
                options: HTTPBenchmarkOptions(
                    connections: connections,
                    duration: TimeInterval(duration),
                    requestLimit: requestLimit,
                    timeout: TimeInterval(timeout),
                    warmupSeconds: warmupSeconds,
                    warmupRequests: warmupRequests,
                    rampSeconds: rampSeconds
                )
            )
        }
    }
}
