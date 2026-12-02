import Foundation
import Observation

/// A window's dependency audit: what is running or was found, which finding is selected, and which
/// versions this window changed. Holds no workspace; `IDEWorkspace+DependencyAudit` drives it.
@MainActor
@Observable
final class IDEDependencyAuditModel {
    enum State: Equatable {
        /// Never run in this window: the Vulnerabilities tab is not offered yet.
        case idle
        case running(String)
        case finished
        case stopped
        case failed(String)
    }

    private(set) var state: State = .idle
    private(set) var report: IDEDependencyAuditReport?
    /// Where each finding's version is written, for the findings Update can change (finding id → where).
    private(set) var declarations: [String: String] = [:]
    /// Findings whose version this window changed: finding id → the version it was moved to.
    private(set) var updated: [String: String] = [:]
    var selectedFindingID: String?

    @ObservationIgnored var auditor = IDEDependencyAuditor()
    @ObservationIgnored private var task: Task<Void, Never>?
    /// Ties a result to the run that asked for it, so a run that was replaced cannot publish.
    @ObservationIgnored private var generation = 0

    var hasStarted: Bool { state != .idle }

    var isRunning: Bool {
        if case .running = state { return true }
        return false
    }

    var selectedFinding: IDEDependencyFinding? {
        guard let selectedFindingID else { return nil }
        return report?.findings.first { $0.id == selectedFindingID }
    }

    /// Looks `packages` up. `declarations` runs once the report is in and says where each finding's
    /// version is written; it reads build files, so it is the caller's to do off the main actor.
    func start(
        packages: [IDEAuditPackage],
        declarations: @escaping @MainActor (IDEDependencyAuditReport) async -> [String: String]
    ) {
        task?.cancel()
        generation += 1
        let run = generation
        report = nil
        self.declarations = [:]
        updated = [:]
        selectedFindingID = nil
        state = .running("Checking \(packages.count) libraries on osv.dev…")
        let auditor = auditor
        let progress: @Sendable (String) -> Void = { [weak self] message in
            Task { @MainActor in self?.noteProgress(message, run: run) }
        }
        task = Task { [weak self] in
            do {
                let report = try await auditor.audit(packages, progress: progress)
                let found = await declarations(report)
                self?.finish(report, declarations: found, run: run)
            } catch is CancellationError {
                // `cancel()` or a newer run decided the state.
            } catch {
                self?.fail(error.localizedDescription, run: run)
            }
        }
    }

    /// Nothing to ask osv.dev about: say why in the panel.
    func fail(_ message: String) {
        task?.cancel()
        generation += 1
        report = nil
        state = .failed(message)
    }

    func cancel() {
        task?.cancel()
        task = nil
        generation += 1
        if isRunning { state = .stopped }
    }

    func markUpdated(_ findingID: String, to version: String) {
        updated[findingID] = version
    }

    // MARK: -

    private func noteProgress(_ message: String, run: Int) {
        guard run == generation, isRunning else { return }
        state = .running(message)
    }

    private func finish(_ report: IDEDependencyAuditReport, declarations: [String: String], run: Int) {
        guard run == generation else { return }
        self.report = report
        self.declarations = declarations
        selectedFindingID = report.findings.first?.id
        state = .finished
    }

    private func fail(_ message: String, run: Int) {
        guard run == generation else { return }
        state = .failed(message)
    }
}
