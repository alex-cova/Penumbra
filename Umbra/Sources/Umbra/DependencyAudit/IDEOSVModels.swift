import Foundation
import JavaIntelligence

/// One library version to look up on osv.dev. Only these three values ever leave the machine.
struct IDEAuditPackage: Hashable, Sendable {
    /// `group:artifact` for Maven.
    let name: String
    let version: String
    let ecosystem: String

    static func maven(group: String, artifact: String, version: String) -> IDEAuditPackage {
        IDEAuditPackage(name: "\(group):\(artifact)", version: version, ecosystem: "Maven")
    }
}

enum IDEVulnerabilitySeverity: Int, Comparable, CaseIterable, Sendable {
    case unknown, low, moderate, high, critical

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    var title: String {
        switch self {
        case .unknown: "Unknown"
        case .low: "Low"
        case .moderate: "Moderate"
        case .high: "High"
        case .critical: "Critical"
        }
    }

    /// From the advisory database's own label (`LOW`, `MODERATE`, `MEDIUM`, `HIGH`, `CRITICAL`).
    init(label: String?) {
        switch label?.uppercased() {
        case "LOW": self = .low
        case "MODERATE", "MEDIUM": self = .moderate
        case "HIGH": self = .high
        case "CRITICAL": self = .critical
        default: self = .unknown
        }
    }

    /// From a CVSS base score, on the specification's scale.
    init(score: Double) {
        switch score {
        case 9.0...: self = .critical
        case 7.0..<9.0: self = .high
        case 4.0..<7.0: self = .moderate
        case 0.1..<4.0: self = .low
        default: self = .unknown
        }
    }
}

/// What an advisory says about getting a package version out of its range.
enum IDEAdvisoryFix: Equatable, Sendable {
    /// The first version after the affected range.
    case fixed(String)
    /// The range has no end: no release is known to fix it.
    case none
    /// The advisory does not describe the version with ranges (a list of versions, a commit range).
    case unknown
}

/// An advisory as `GET /v1/vulns/{id}` returns it, reduced to what the panel shows. Decoding is
/// lenient about everything except the id: the databases behind osv.dev put different things in
/// their own fields, and one odd advisory must not fail an audit.
struct IDEOSVAdvisory: Decodable, Sendable, Equatable {
    struct Severity: Decodable, Sendable, Equatable {
        let type: String
        let score: String
    }

    struct Event: Decodable, Sendable, Equatable {
        let introduced: String?
        let fixed: String?
        let lastAffected: String?

        enum CodingKeys: String, CodingKey {
            case introduced, fixed
            case lastAffected = "last_affected"
        }
    }

    struct Range: Decodable, Sendable, Equatable {
        let type: String
        let events: [Event]
    }

    struct Affected: Decodable, Sendable, Equatable {
        struct Package: Decodable, Sendable, Equatable {
            let name: String
            let ecosystem: String
        }

        let package: Package?
        let ranges: [Range]

        enum CodingKeys: String, CodingKey { case package, ranges }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            package = try? container.decodeIfPresent(Package.self, forKey: .package)
            ranges = (try? container.decodeIfPresent([Range].self, forKey: .ranges)) ?? []
        }

        init(package: Package?, ranges: [Range]) {
            self.package = package
            self.ranges = ranges
        }
    }

    let id: String
    let summary: String?
    let details: String?
    let aliases: [String]
    let severity: [Severity]
    let affected: [Affected]
    /// The database's own label (`database_specific.severity`, GitHub advisories: LOW to CRITICAL).
    let severityLabel: String?
    let published: String?

    enum CodingKeys: String, CodingKey {
        case id, summary, details, aliases, severity, affected, published
        case databaseSpecific = "database_specific"
    }

    private struct DatabaseSpecific: Decodable {
        let severity: String?

        enum CodingKeys: String, CodingKey { case severity }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            severity = try? container.decodeIfPresent(String.self, forKey: .severity)
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        summary = try? container.decodeIfPresent(String.self, forKey: .summary)
        details = try? container.decodeIfPresent(String.self, forKey: .details)
        aliases = (try? container.decodeIfPresent([String].self, forKey: .aliases)) ?? []
        severity = (try? container.decodeIfPresent([Severity].self, forKey: .severity)) ?? []
        affected = (try? container.decodeIfPresent([Affected].self, forKey: .affected)) ?? []
        severityLabel = (try? container.decodeIfPresent(DatabaseSpecific.self, forKey: .databaseSpecific))?.severity
        published = try? container.decodeIfPresent(String.self, forKey: .published)
    }

    init(
        id: String, summary: String? = nil, details: String? = nil, aliases: [String] = [],
        severity: [Severity] = [], affected: [Affected] = [], severityLabel: String? = nil, published: String? = nil
    ) {
        self.id = id
        self.summary = summary
        self.details = details
        self.aliases = aliases
        self.severity = severity
        self.affected = affected
        self.severityLabel = severityLabel
        self.published = published
    }

    var cves: [String] { aliases.filter { $0.hasPrefix("CVE-") } }

    /// The name people know it by: its CVE, else the advisory id.
    var displayID: String { cves.first ?? id }

    var url: URL { URL(string: "https://osv.dev/vulnerability/\(id)") ?? URL(string: "https://osv.dev")! }

    /// The CVSS v3 base score from the advisory's vector, nil for another version or no vector.
    var score: Double? {
        severity.lazy.filter { $0.type == "CVSS_V3" }.compactMap { IDECVSS.baseScore(vector: $0.score) }.first
    }

    var rating: IDEVulnerabilitySeverity {
        if let score { return IDEVulnerabilitySeverity(score: score) }
        return IDEVulnerabilitySeverity(label: severityLabel)
    }

    /// How to leave the affected range of `name` at `version`: the version after it.
    func fix(forName name: String, ecosystem: String, version: String) -> IDEAdvisoryFix {
        var fixes: [String] = []
        var endless = false
        for entry in affected where entry.package?.name == name && entry.package?.ecosystem == ecosystem {
            for range in entry.ranges where range.type == "ECOSYSTEM" {
                var start: String?
                for event in Self.ordered(range.events) {
                    if let introduced = event.introduced {
                        start = introduced
                    } else if let fixed = event.fixed, let from = start {
                        if Self.compare(from, version) != .orderedDescending, Self.compare(version, fixed) == .orderedAscending {
                            fixes.append(fixed)
                        }
                        start = nil
                    } else if let last = event.lastAffected, let from = start {
                        if Self.compare(from, version) != .orderedDescending, Self.compare(version, last) != .orderedDescending {
                            endless = true
                        }
                        start = nil
                    }
                }
                if let from = start, Self.compare(from, version) != .orderedDescending { endless = true }
            }
        }
        if endless { return IDEAdvisoryFix.none }
        if let fixed = fixes.max(by: { Self.compare($0, $1) == .orderedAscending }) { return .fixed(fixed) }
        return .unknown
    }

    private static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult {
        JavaMavenVersionOrder.compare(lhs, rhs)
    }

    /// Events by version, `0` first, the order they came in when two share a version.
    private static func ordered(_ events: [Event]) -> [Event] {
        func version(_ event: Event) -> String { event.introduced ?? event.fixed ?? event.lastAffected ?? "0" }
        return events.enumerated().sorted { lhs, rhs in
            let order = compare(version(lhs.element), version(rhs.element))
            return order == .orderedSame ? lhs.offset < rhs.offset : order == .orderedAscending
        }.map(\.element)
    }
}
