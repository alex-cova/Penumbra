import Foundation
import JavaIntelligence

/// One advisory that affects a dependency, with what it needs to leave its range.
struct IDEAdvisoryMatch: Identifiable, Equatable, Sendable {
    let advisory: IDEOSVAdvisory
    let fix: IDEAdvisoryFix

    var id: String { advisory.id }
    var severity: IDEVulnerabilitySeverity { advisory.rating }
}

/// A dependency version with at least one known advisory.
struct IDEDependencyFinding: Identifiable, Equatable, Sendable {
    enum Recommendation: Equatable, Sendable {
        /// The first version found with no known advisory.
        case upgrade(to: String)
        /// Every advisory has a fix, but no version past them is free of advisories.
        case noCleanVersion
        /// At least one advisory has no fixed release.
        case noFixAvailable
        /// An advisory does not say which version fixes it.
        case unknown
    }

    let package: IDEAuditPackage
    /// Worst first.
    let matches: [IDEAdvisoryMatch]
    let recommendation: Recommendation

    var id: String { "\(package.name)@\(package.version)" }
    var severity: IDEVulnerabilitySeverity { matches.map(\.severity).max() ?? .unknown }
    var highestScore: Double? { matches.compactMap(\.advisory.score).max() }
    var recommendedVersion: String? {
        if case .upgrade(let version) = recommendation { return version }
        return nil
    }
}

struct IDEDependencyAuditReport: Equatable, Sendable {
    /// Worst first.
    let findings: [IDEDependencyFinding]
    /// How many distinct library versions were looked up.
    let checkedCount: Int
    /// Advisories osv.dev listed but whose details could not be loaded.
    let missingAdvisoryIDs: [String]
    let date: Date

    var advisoryCount: Int { Set(findings.flatMap { $0.matches.map(\.id) }).count }
}

/// Looks a project's libraries up on osv.dev and works out, for each vulnerable one, the first version
/// that has no known advisory. Pure of UI: the window's model feeds it packages and shows the report.
struct IDEDependencyAuditor: Sendable {
    var client = IDEOSVClient()
    private let cache = AdvisoryCache()
    /// How many advisories are fetched at once.
    private static let fetchWidth = 8
    /// How many times a candidate version is checked again after it turns out to be affected too.
    private static let maximumRecommendationRounds = 4

    func audit(
        _ packages: [IDEAuditPackage],
        progress: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> IDEDependencyAuditReport {
        let unique = Array(Set(packages)).sorted { ($0.name, $0.version) < ($1.name, $1.version) }
        guard !unique.isEmpty else {
            return IDEDependencyAuditReport(findings: [], checkedCount: 0, missingAdvisoryIDs: [], date: Date())
        }

        progress("Checking \(unique.count) libraries on osv.dev…")
        let ids = try await client.advisoryIDs(for: unique)
        let vulnerable = unique.filter { !(ids[$0] ?? []).isEmpty }
        var details: [String: IDEOSVAdvisory] = [:]
        var missing = Set<String>()
        try await load(Array(Set(vulnerable.flatMap { ids[$0] ?? [] })), into: &details, missing: &missing, progress: progress)

        progress("Looking for versions without known vulnerabilities…")
        var findings: [IDEDependencyFinding] = []
        for package in vulnerable {
            try Task.checkCancellation()
            let matches = (ids[package] ?? []).compactMap { details[$0] }.map {
                IDEAdvisoryMatch(advisory: $0, fix: $0.fix(forName: package.name, ecosystem: package.ecosystem, version: package.version))
            }
            guard !matches.isEmpty else { continue }
            findings.append(IDEDependencyFinding(
                package: package,
                matches: matches.sorted(by: Self.worstFirst),
                recommendation: try await recommendation(for: package, matches: matches, details: &details, missing: &missing)
            ))
        }
        findings.sort {
            if $0.severity != $1.severity { return $0.severity > $1.severity }
            if ($0.highestScore ?? 0) != ($1.highestScore ?? 0) { return ($0.highestScore ?? 0) > ($1.highestScore ?? 0) }
            return $0.package.name < $1.package.name
        }
        return IDEDependencyAuditReport(findings: findings, checkedCount: unique.count, missingAdvisoryIDs: missing.sorted(), date: Date())
    }

    private static func worstFirst(_ lhs: IDEAdvisoryMatch, _ rhs: IDEAdvisoryMatch) -> Bool {
        if lhs.severity != rhs.severity { return lhs.severity > rhs.severity }
        if (lhs.advisory.score ?? 0) != (rhs.advisory.score ?? 0) { return (lhs.advisory.score ?? 0) > (rhs.advisory.score ?? 0) }
        return lhs.advisory.id < rhs.advisory.id
    }

    // MARK: - The version to move to

    /// The highest version the advisories name as a fix, then checked on osv.dev: a fix for one advisory
    /// can sit inside the range of another, so the candidate is looked up too and moved past what it hits.
    private func recommendation(
        for package: IDEAuditPackage,
        matches: [IDEAdvisoryMatch],
        details: inout [String: IDEOSVAdvisory],
        missing: inout Set<String>
    ) async throws -> IDEDependencyFinding.Recommendation {
        var candidate: String
        switch Self.candidate(from: matches.map(\.fix), above: nil) {
        case .version(let version): candidate = version
        case .stop(let reason): return reason
        }
        for _ in 0..<Self.maximumRecommendationRounds {
            let version = candidate
            let probe = IDEAuditPackage(name: package.name, version: version, ecosystem: package.ecosystem)
            let hits = try await client.advisoryIDs(for: [probe])[probe] ?? []
            if hits.isEmpty { return .upgrade(to: version) }
            try await load(hits, into: &details, missing: &missing, progress: { _ in })
            let fixes = hits.compactMap { details[$0] }.map {
                $0.fix(forName: probe.name, ecosystem: probe.ecosystem, version: version)
            }
            // Advisories that could not be loaded say nothing: do not call the version clean.
            if fixes.count < hits.count { return .unknown }
            switch Self.candidate(from: fixes, above: version) {
            case .version(let next): candidate = next
            case .stop(let reason): return reason == .noFixAvailable ? .noCleanVersion : reason
            }
        }
        return .noCleanVersion
    }

    private enum Candidate {
        case version(String)
        case stop(IDEDependencyFinding.Recommendation)
    }

    /// The highest of the fixed versions, or why there is none.
    private static func candidate(from fixes: [IDEAdvisoryFix], above floor: String?) -> Candidate {
        if fixes.contains(.none) { return .stop(.noFixAvailable) }
        let versions = fixes.compactMap { fix -> String? in
            if case .fixed(let version) = fix { return version }
            return nil
        }
        if versions.count < fixes.count { return .stop(.unknown) }
        guard let highest = versions.max(by: { JavaMavenVersionOrder.compare($0, $1) == .orderedAscending }) else {
            return .stop(.unknown)
        }
        if let floor, JavaMavenVersionOrder.compare(highest, floor) != .orderedDescending { return .stop(.noCleanVersion) }
        return .version(highest)
    }

    // MARK: - Advisory details

    private func load(
        _ ids: [String],
        into details: inout [String: IDEOSVAdvisory],
        missing: inout Set<String>,
        progress: @escaping @Sendable (String) -> Void
    ) async throws {
        var wanted: [String] = []
        for id in Set(ids).sorted() where details[id] == nil && !missing.contains(id) {
            if let known = await cache.advisory(id) { details[id] = known } else { wanted.append(id) }
        }
        var done = 0
        for start in stride(from: 0, to: wanted.count, by: Self.fetchWidth) {
            try Task.checkCancellation()
            let chunk = Array(wanted[start..<min(start + Self.fetchWidth, wanted.count)])
            let client = client
            let fetched = try await withThrowingTaskGroup(of: (String, IDEOSVAdvisory?).self) { group in
                for id in chunk {
                    group.addTask {
                        // One retry: a dropped connection should not hide an advisory.
                        for attempt in 0..<2 {
                            do { return (id, try await client.advisory(id: id)) } catch is CancellationError { throw CancellationError() } catch {
                                if attempt == 1 { return (id, nil) }
                            }
                        }
                        return (id, nil)
                    }
                }
                var results: [(String, IDEOSVAdvisory?)] = []
                for try await result in group { results.append(result) }
                return results
            }
            for (id, advisory) in fetched {
                if let advisory {
                    details[id] = advisory
                    await cache.store(advisory)
                } else {
                    missing.insert(id)
                }
            }
            done += chunk.count
            progress("Loading advisory details (\(done) of \(wanted.count))…")
        }
    }

    /// Advisories already read, kept for the next audit of the same window.
    private actor AdvisoryCache {
        private var store: [String: IDEOSVAdvisory] = [:]
        func advisory(_ id: String) -> IDEOSVAdvisory? { store[id] }
        func store(_ advisory: IDEOSVAdvisory) { store[advisory.id] = advisory }
    }
}
