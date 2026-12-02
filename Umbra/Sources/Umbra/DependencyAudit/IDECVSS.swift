import Foundation

/// The CVSS v3.0 and v3.1 base score, computed from a vector such as
/// `CVSS:3.1/AV:N/AC:L/PR:N/UI:N/S:C/C:H/I:H/A:H` (the specification's equations, section 7).
/// Other versions return nil: the panel then falls back to the advisory database's own label.
enum IDECVSS {
    static func baseScore(vector: String) -> Double? {
        let parts = vector.split(separator: "/").map(String.init)
        guard let head = parts.first, head == "CVSS:3.0" || head == "CVSS:3.1" else { return nil }
        var metrics: [String: String] = [:]
        for part in parts.dropFirst() {
            let pair = part.split(separator: ":", maxSplits: 1).map(String.init)
            guard pair.count == 2 else { return nil }
            metrics[pair[0]] = pair[1]
        }
        guard let scope = metrics["S"], scope == "U" || scope == "C",
              let attackVector = metrics["AV"].flatMap({ ["N": 0.85, "A": 0.62, "L": 0.55, "P": 0.2][$0] }),
              let complexity = metrics["AC"].flatMap({ ["L": 0.77, "H": 0.44][$0] }),
              let privileges = metrics["PR"].flatMap({ privileges(for: $0, changed: scope == "C") }),
              let interaction = metrics["UI"].flatMap({ ["N": 0.85, "R": 0.62][$0] }),
              let confidentiality = metrics["C"].flatMap({ impact(for: $0) }),
              let integrity = metrics["I"].flatMap({ impact(for: $0) }),
              let availability = metrics["A"].flatMap({ impact(for: $0) })
        else { return nil }

        let changed = scope == "C"
        let iss = 1 - (1 - confidentiality) * (1 - integrity) * (1 - availability)
        let impact = changed ? 7.52 * (iss - 0.029) - 3.25 * pow(iss - 0.02, 15) : 6.42 * iss
        let exploitability = 8.22 * attackVector * complexity * privileges * interaction
        guard impact > 0 else { return 0 }
        return roundUp(min(changed ? 1.08 * (impact + exploitability) : impact + exploitability, 10))
    }

    private static func privileges(for value: String, changed: Bool) -> Double? {
        switch value {
        case "N": 0.85
        case "L": changed ? 0.68 : 0.62
        case "H": changed ? 0.5 : 0.27
        default: nil
        }
    }

    private static func impact(for value: String) -> Double? {
        ["H": 0.56, "L": 0.22, "N": 0][value]
    }

    /// The smallest number with one decimal that is not below `value` (CVSS 3.1, appendix A: done on
    /// integers so 4.0000000001 does not become 4.1).
    private static func roundUp(_ value: Double) -> Double {
        let integer = Int((value * 100_000).rounded())
        if integer % 10_000 == 0 { return Double(integer) / 100_000 }
        return (Double(integer / 10_000) + 1) / 10
    }
}
