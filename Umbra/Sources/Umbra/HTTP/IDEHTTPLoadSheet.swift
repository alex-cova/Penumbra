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
    @State private var form = IDEHTTPBenchmarkForm()
    @State private var selectedPreset: String?
    @State private var presetName = ""
    @State private var saving = false
    @State private var deleting: String?
    @State private var expanded = false
    @AppStorage("http.benchmark.presets.v1") private var data = Data()

    private var presets: [String: IDEHTTPBenchmarkForm] {
        (try? JSONDecoder().decode([String: IDEHTTPBenchmarkForm].self, from: data)) ?? [:]
    }

    private var name: String { presetName.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func store(_ form: IDEHTTPBenchmarkForm?, as name: String) {
        var updated = presets
        updated[name] = form
        if let encoded = try? JSONEncoder().encode(updated) {
            data = encoded
            if form != nil { selectedPreset = name }
            else if selectedPreset == name { selectedPreset = nil }
        }
    }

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
                benchmark
                Divider()
            }

            HStack {
                Spacer()
                Button("Cancel") { workspace.httpSupport.loadDraft = nil }
                    .keyboardShortcut(.cancelAction)
                Button(draft.kind == .repeated ? "Start" : "Benchmark") {
                    start()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(draft.kind == .benchmark && form.options == nil)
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
        if draft.kind == .repeated {
            workspace.httpSupport.loadDraft = nil
            workspace.startHTTPRepeat(
                line: draft.line,
                fileURL: draft.fileURL,
                options: HTTPRepeatOptions(count: count, timeout: TimeInterval(timeout), waitMilliseconds: waitMilliseconds)
            )
        } else if let options = form.options {
            workspace.httpSupport.loadDraft = nil
            workspace.startHTTPBenchmark(
                line: draft.line,
                fileURL: draft.fileURL,
                options: options
            )
        }
    }
}

private extension IDEHTTPLoadSheet {
    @ViewBuilder var benchmark: some View {
        presetBar
        Divider()
        field("Connections", $form.connections, HTTPLoadLimits.connections)
        HStack {
            Text("Duration")
            Spacer()
            input("Duration", $form.duration, form.seconds != nil)
            Picker("Unit", selection: Binding(get: { form.minutes }, set: { form.useMinutes($0) })) {
                Text("sec").tag(false)
                Text("min").tag(true)
            }
            .labelsHidden()
            .frame(width: 72)
            .help("Runs use whole seconds. Minutes are rounded to the nearest second.")
            Stepper("Duration in seconds", value: Binding(
                get: { form.seconds ?? 1 }, set: { form.setSeconds($0) }
            ), in: HTTPLoadLimits.durationSeconds)
            .labelsHidden()
        }
        field("Request limit", $form.limit, HTTPLoadLimits.requestLimit, hint: "0 for no limit")
        field("Timeout", $form.timeout, HTTPLoadLimits.timeoutSeconds, hint: "sec")
        Divider()
        DisclosureGroup("Warm-up and ramp-up", isExpanded: $expanded) {
            VStack(spacing: IDEAppearance.Spacing.cozy) {
                field("Warm-up time", $form.warmup, 0...max(0, (form.seconds ?? 60) - 1), hint: "sec")
                field("Warm-up requests", $form.requests, 0...maximumWarmup)
                field("Add a connection every", $form.ramp, HTTPLoadLimits.rampSeconds, hint: "sec · 0 off")
                Text("Warm-up samples are excluded from results. Ramping starts with one connection.")
                    .fixedSize(horizontal: false, vertical: true)
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
            }
            .padding(.top, IDEAppearance.Spacing.sm)
        }
        if let options = form.options {
            Text(options.requestLimit == 0
                 ? "Run for \(Int(options.duration)) seconds."
                 : "Stop after \(Int(options.duration)) seconds or \(options.requestLimit) requests, whichever comes first.")
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
        } else {
            Text(form.seconds == nil ? "Enter a duration from 1 to 60 seconds (up to 1 minute)."
                 : "Check the highlighted values, including warm-up and ramp-up.")
                .foregroundStyle(IDEAppearance.ColorToken.error)
                .font(IDEAppearance.Typography.caption)
        }
    }

    var maximumWarmup: Int {
        guard let limit = Int(form.limit), limit > 0 else { return HTTPLoadLimits.warmupRequests.upperBound }
        return min(limit - 1, HTTPLoadLimits.warmupRequests.upperBound)
    }

    func input(_ title: String, _ text: Binding<String>, _ valid: Bool) -> some View {
        TextField(title, text: text)
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .monospacedDigit()
            .multilineTextAlignment(.trailing)
            .frame(width: 86)
            .overlay {
                if !valid { RoundedRectangle(cornerRadius: 5).stroke(IDEAppearance.ColorToken.error).allowsHitTesting(false) }
            }
    }

    func field(_ title: String, _ text: Binding<String>, _ range: ClosedRange<Int>, hint: String = "") -> some View {
        let valid = Int(text.wrappedValue).map(range.contains) ?? false
        return HStack {
            Text(title)
            Spacer()
            input(title, text, valid)
            Text(valid ? hint : "\(range.lowerBound)–\(range.upperBound)")
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(valid ? IDEAppearance.ColorToken.muted : IDEAppearance.ColorToken.error)
                .frame(width: 72, alignment: .leading)
            Stepper(title, value: Binding(
                get: { HTTPLoadLimits.clamp(Int(text.wrappedValue) ?? range.lowerBound, to: range) },
                set: { text.wrappedValue = String($0) }
            ), in: range)
            .labelsHidden()
        }
    }

    func presetTitle(_ saved: [String: IDEHTTPBenchmarkForm]) -> String {
        if let selectedPreset, let original = saved[selectedPreset] {
            return original == form ? selectedPreset : "\(selectedPreset) (edited)"
        }
        return form == IDEHTTPBenchmarkForm() ? "Defaults" : "Custom"
    }

    var presetBar: some View {
        let saved = presets
        let names = saved.keys.sorted()
        return HStack {
            Text("Preset")
            Spacer()
            Menu {
                Button("Defaults") {
                    selectedPreset = nil
                    form = IDEHTTPBenchmarkForm()
                }
                ForEach(names, id: \.self) { key in
                    Button(key) {
                        if let value = saved[key] {
                            selectedPreset = key
                            form = value
                            expanded = value.warmup != "0" || value.requests != "0" || value.ramp != "0"
                        }
                    }
                }
                if !names.isEmpty {
                    Divider()
                    Menu("Delete Preset") {
                        ForEach(names, id: \.self) { key in
                            Button(key) { deleting = key }
                        }
                    }
                }
            } label: {
                Text(presetTitle(saved))
                    .lineLimit(1)
            }
            .frame(width: 180)
            Button("Save As…") {
                presetName = ""
                saving = true
            }
            .disabled(form.options == nil)
            .alert("Save Benchmark Preset", isPresented: $saving) {
                TextField("Preset name", text: $presetName)
                Button("Cancel", role: .cancel) {}
                Button(saved[name] == nil ? "Save" : "Replace") { store(form, as: name) }
                    .disabled(name.isEmpty)
            }
        }
        .alert("Delete “\(deleting ?? "")”?", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }
        ), presenting: deleting) { key in
            Button("Delete", role: .destructive) { store(nil, as: key) }
            Button("Cancel", role: .cancel) {}
        }
    }
}
