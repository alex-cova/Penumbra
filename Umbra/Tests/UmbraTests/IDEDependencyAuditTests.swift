import AppKit
import EditorIntelligence
import JavaIntelligence
import SwiftUI
import XCTest
@testable import Umbra

/// The dependency audit's parts that need no window: the CVSS score, what an advisory says about a
/// version, the osv.dev client and the search for a clean version (against a fake osv.dev), and the
/// edits that change a version in a build file.
final class IDEDependencyAuditTests: XCTestCase {
    // MARK: CVSS

    func testCVSSBaseScoresMatchTheSpecification() {
        XCTAssertEqual(IDECVSS.baseScore(vector: "CVSS:3.1/AV:N/AC:L/PR:N/UI:N/S:C/C:H/I:H/A:H"), 10.0, "Log4Shell")
        XCTAssertEqual(IDECVSS.baseScore(vector: "CVSS:3.1/AV:N/AC:L/PR:N/UI:N/S:U/C:H/I:H/A:H"), 9.8)
        XCTAssertEqual(IDECVSS.baseScore(vector: "CVSS:3.0/AV:N/AC:L/PR:L/UI:N/S:U/C:H/I:N/A:N"), 6.5)
        XCTAssertEqual(IDECVSS.baseScore(vector: "CVSS:3.1/AV:L/AC:H/PR:H/UI:R/S:U/C:L/I:N/A:N"), 1.8)
        XCTAssertEqual(IDECVSS.baseScore(vector: "CVSS:3.1/AV:N/AC:L/PR:N/UI:N/S:U/C:N/I:N/A:N"), 0)
    }

    func testCVSSIgnoresOtherVersionsAndBrokenVectors() {
        XCTAssertNil(IDECVSS.baseScore(vector: "CVSS:4.0/AV:N/AC:L/AT:N/PR:N/UI:N/VC:H/VI:H/VA:H/SC:N/SI:N/SA:N"))
        XCTAssertNil(IDECVSS.baseScore(vector: "AV:N/AC:L/Au:N/C:P/I:P/A:P"))
        XCTAssertNil(IDECVSS.baseScore(vector: "CVSS:3.1/AV:N/AC:L"))
        XCTAssertNil(IDECVSS.baseScore(vector: "CVSS:3.1/AV:X/AC:L/PR:N/UI:N/S:U/C:H/I:H/A:H"))
    }

    func testSeverityFromAScoreAndFromALabel() {
        XCTAssertEqual(IDEVulnerabilitySeverity(score: 10), .critical)
        XCTAssertEqual(IDEVulnerabilitySeverity(score: 7.0), .high)
        XCTAssertEqual(IDEVulnerabilitySeverity(score: 6.9), .moderate)
        XCTAssertEqual(IDEVulnerabilitySeverity(score: 0.1), .low)
        XCTAssertEqual(IDEVulnerabilitySeverity(score: 0), .unknown)
        XCTAssertEqual(IDEVulnerabilitySeverity(label: "MODERATE"), .moderate)
        XCTAssertEqual(IDEVulnerabilitySeverity(label: "medium"), .moderate)
        XCTAssertEqual(IDEVulnerabilitySeverity(label: nil), .unknown)
    }

    // MARK: Advisories

    /// Trimmed from osv.dev's GHSA-jfh8-c2jp-5v3q (Log4Shell).
    private let log4shell = """
    {"id":"GHSA-jfh8-c2jp-5v3q","summary":"Remote code injection in Log4j","aliases":["CVE-2021-44228"],
     "severity":[{"type":"CVSS_V3","score":"CVSS:3.1/AV:N/AC:L/PR:N/UI:N/S:C/C:H/I:H/A:H/E:H"}],
     "database_specific":{"severity":"CRITICAL","cwe_ids":["CWE-20"]},
     "affected":[
       {"package":{"name":"org.apache.logging.log4j:log4j-core","ecosystem":"Maven"},
        "ranges":[{"type":"ECOSYSTEM","events":[{"introduced":"2.13.0"},{"fixed":"2.15.0"}]}]},
       {"package":{"name":"org.apache.logging.log4j:log4j-core","ecosystem":"Maven"},
        "ranges":[{"type":"ECOSYSTEM","events":[{"introduced":"2.0-beta9"},{"fixed":"2.3.1"}]}]}]}
    """

    private func decode(_ json: String) throws -> IDEOSVAdvisory {
        try JSONDecoder().decode(IDEOSVAdvisory.self, from: Data(json.utf8))
    }

    func testAnAdvisoryIsReadFromOSVsJSON() throws {
        let advisory = try decode(log4shell)
        XCTAssertEqual(advisory.id, "GHSA-jfh8-c2jp-5v3q")
        XCTAssertEqual(advisory.displayID, "CVE-2021-44228")
        XCTAssertEqual(advisory.score, 10.0)
        XCTAssertEqual(advisory.rating, .critical)
        XCTAssertEqual(advisory.url.absoluteString, "https://osv.dev/vulnerability/GHSA-jfh8-c2jp-5v3q")
    }

    func testAnOddAdvisoryStillDecodes() throws {
        // Other databases put other things in these fields; the id is all that must be there.
        let advisory = try decode(#"{"id":"X-1","aliases":"nope","severity":[{"type":"CVSS_V3"}],"database_specific":{"severity":7},"affected":[{"package":3}]}"#)
        XCTAssertEqual(advisory.id, "X-1")
        XCTAssertEqual(advisory.aliases, [])
        XCTAssertEqual(advisory.rating, .unknown)
        XCTAssertThrowsError(try decode(#"{"summary":"no id"}"#))
    }

    func testTheFixIsTheEndOfTheRangeTheVersionIsIn() throws {
        let advisory = try decode(log4shell)
        let name = "org.apache.logging.log4j:log4j-core"
        XCTAssertEqual(advisory.fix(forName: name, ecosystem: "Maven", version: "2.14.1"), .fixed("2.15.0"))
        XCTAssertEqual(advisory.fix(forName: name, ecosystem: "Maven", version: "2.13.0"), .fixed("2.15.0"))
        XCTAssertEqual(advisory.fix(forName: name, ecosystem: "Maven", version: "2.2"), .fixed("2.3.1"))
        // Outside both ranges, or another package: the advisory does not say.
        XCTAssertEqual(advisory.fix(forName: name, ecosystem: "Maven", version: "2.15.0"), .unknown)
        XCTAssertEqual(advisory.fix(forName: name, ecosystem: "Maven", version: "2.5"), .unknown)
        XCTAssertEqual(advisory.fix(forName: "other:lib", ecosystem: "Maven", version: "2.14.1"), .unknown)
    }

    func testARangeWithNoEndHasNoFix() throws {
        let open = try decode("""
        {"id":"A","affected":[{"package":{"name":"g:a","ecosystem":"Maven"},
         "ranges":[{"type":"ECOSYSTEM","events":[{"introduced":"0"}]}]}]}
        """)
        XCTAssertEqual(open.fix(forName: "g:a", ecosystem: "Maven", version: "5.1"), IDEAdvisoryFix.none)
        let lastAffected = try decode("""
        {"id":"B","affected":[{"package":{"name":"g:a","ecosystem":"Maven"},
         "ranges":[{"type":"ECOSYSTEM","events":[{"introduced":"1.0"},{"last_affected":"1.9"}]}]}]}
        """)
        XCTAssertEqual(lastAffected.fix(forName: "g:a", ecosystem: "Maven", version: "1.5"), IDEAdvisoryFix.none)
        XCTAssertEqual(lastAffected.fix(forName: "g:a", ecosystem: "Maven", version: "2.0"), .unknown)
    }

    func testGitRangesAreIgnoredAndEventsMayComeOutOfOrder() throws {
        let advisory = try decode("""
        {"id":"C","affected":[{"package":{"name":"g:a","ecosystem":"Maven"},
         "ranges":[{"type":"GIT","events":[{"introduced":"0"}]},
                   {"type":"ECOSYSTEM","events":[{"fixed":"3.0"},{"introduced":"0"},{"fixed":"1.0"},{"introduced":"2.0"}]}]}]}
        """)
        // [0, 1.0) and [2.0, 3.0)
        XCTAssertEqual(advisory.fix(forName: "g:a", ecosystem: "Maven", version: "0.5"), .fixed("1.0"))
        XCTAssertEqual(advisory.fix(forName: "g:a", ecosystem: "Maven", version: "2.5"), .fixed("3.0"))
        XCTAssertEqual(advisory.fix(forName: "g:a", ecosystem: "Maven", version: "1.5"), .unknown)
    }

    // MARK: Client and auditor against a fake osv.dev

    /// Answers `querybatch` from `affected` (`name@version` → advisory ids) and `/v1/vulns/{id}` from `advisories`.
    private final class FakeOSV: IDEOSVTransport, @unchecked Sendable {
        var affected: [String: [String]] = [:]
        var advisories: [String: String] = [:]
        /// Package keys whose first page is cut off after the first id, with the token to continue.
        var paged: Set<String> = []
        var failingAdvisories: Set<String> = []
        private let lock = NSLock()
        private(set) var batches: [[String]] = []
        private(set) var bodies: [String] = []

        func send(_ request: URLRequest) async throws -> (data: Data, status: Int) {
            let path = request.url?.path ?? ""
            if path == "/v1/querybatch" {
                let body = try XCTUnwrap(request.httpBody)
                let queries = try XCTUnwrap((try JSONSerialization.jsonObject(with: body) as? [String: Any])?["queries"] as? [[String: Any]])
                var keys: [String] = []
                var results: [[String: Any]] = []
                for query in queries {
                    let package = query["package"] as? [String: String] ?? [:]
                    let key = "\(package["name"] ?? "")@\(query["version"] as? String ?? "")"
                    keys.append(key)
                    let ids = affected[key] ?? []
                    if paged.contains(key), ids.count > 1 {
                        if query["page_token"] == nil {
                            results.append(["vulns": [["id": ids[0]]], "next_page_token": "page2"])
                        } else {
                            results.append(["vulns": ids.dropFirst().map { ["id": $0] }])
                        }
                    } else {
                        results.append(ids.isEmpty ? [:] : ["vulns": ids.map { ["id": $0] }])
                    }
                }
                lock.withLock {
                    batches.append(keys)
                    bodies.append(String(decoding: body, as: UTF8.self))
                }
                return (try JSONSerialization.data(withJSONObject: ["results": results]), 200)
            }
            let id = String(path.dropFirst("/v1/vulns/".count))
            if failingAdvisories.contains(id) { return (Data(), 500) }
            guard let json = advisories[id] else { return (Data(), 404) }
            return (Data(json.utf8), 200)
        }
    }

    private func advisoryJSON(_ id: String, name: String, introduced: String, fixed: String?, vector: String? = nil, label: String? = nil) -> String {
        var events = #"{"introduced":"\#(introduced)"}"#
        if let fixed { events += #",{"fixed":"\#(fixed)"}"# }
        let severity = vector.map { #","severity":[{"type":"CVSS_V3","score":"\#($0)"}]"# } ?? ""
        let database = label.map { #","database_specific":{"severity":"\#($0)"}"# } ?? ""
        return #"{"id":"\#(id)","summary":"Summary of \#(id)","aliases":["CVE-\#(id)"]\#(severity)\#(database),"affected":[{"package":{"name":"\#(name)","ecosystem":"Maven"},"ranges":[{"type":"ECOSYSTEM","events":[\#(events)]}]}]}"#
    }

    func testTheClientSendsOnlyTheNameTheEcosystemAndTheVersion() async throws {
        let fake = FakeOSV()
        let client = IDEOSVClient(transport: fake)
        _ = try await client.advisoryIDs(for: [.maven(group: "g", artifact: "a", version: "1.0")])
        let body = try XCTUnwrap(fake.bodies.first)
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["queries"])
        let query = try XCTUnwrap((object["queries"] as? [[String: Any]])?.first)
        XCTAssertEqual(Set(query.keys), ["package", "version"])
        XCTAssertEqual(query["package"] as? [String: String], ["name": "g:a", "ecosystem": "Maven"])
    }

    func testTheClientFollowsPageTokensAndKeepsEveryId() async throws {
        let fake = FakeOSV()
        fake.affected["g:a@1.0"] = ["V1", "V2", "V3"]
        fake.paged = ["g:a@1.0"]
        let package = IDEAuditPackage.maven(group: "g", artifact: "a", version: "1.0")
        let ids = try await IDEOSVClient(transport: fake).advisoryIDs(for: [package, .maven(group: "g", artifact: "b", version: "2.0")])
        XCTAssertEqual(ids[package], ["V1", "V2", "V3"])
        XCTAssertEqual(ids[.maven(group: "g", artifact: "b", version: "2.0")], [])
        XCTAssertEqual(fake.batches.count, 2, "one batch, then one for the package that was cut off")
    }

    func testAServerErrorIsReportedAndAnUnreachableOneToo() async {
        struct Down: IDEOSVTransport {
            func send(_ request: URLRequest) async throws -> (data: Data, status: Int) { throw URLError(.notConnectedToInternet) }
        }
        struct Broken: IDEOSVTransport {
            func send(_ request: URLRequest) async throws -> (data: Data, status: Int) { (Data(), 503) }
        }
        let package = IDEAuditPackage.maven(group: "g", artifact: "a", version: "1")
        do {
            _ = try await IDEOSVClient(transport: Broken()).advisoryIDs(for: [package])
            XCTFail("expected an error")
        } catch { XCTAssertEqual(error as? IDEOSVError, .http(503)) }
        do {
            _ = try await IDEOSVClient(transport: Down()).advisoryIDs(for: [package])
            XCTFail("expected an error")
        } catch {
            guard case .unreachable? = error as? IDEOSVError else { return XCTFail("\(error)") }
        }
    }

    func testTheAuditFindsTheVersionPastEveryAdvisoryNotJustTheFirstFix() async throws {
        let fake = FakeOSV()
        // 1.0 is hit by X (fixed in 1.1); 1.1 is hit by Y (introduced 1.1, fixed 1.2); 1.2 is clean.
        fake.affected = ["g:a@1.0": ["X"], "g:a@1.1": ["Y"]]
        fake.advisories["X"] = advisoryJSON("X", name: "g:a", introduced: "0", fixed: "1.1", vector: "CVSS:3.1/AV:N/AC:L/PR:N/UI:N/S:U/C:H/I:H/A:H")
        fake.advisories["Y"] = advisoryJSON("Y", name: "g:a", introduced: "1.1", fixed: "1.2", label: "HIGH")
        let report = try await IDEDependencyAuditor(client: IDEOSVClient(transport: fake)).audit([
            .maven(group: "g", artifact: "a", version: "1.0"), .maven(group: "g", artifact: "clean", version: "9")
        ])
        XCTAssertEqual(report.checkedCount, 2)
        XCTAssertEqual(report.findings.count, 1)
        let finding = try XCTUnwrap(report.findings.first)
        XCTAssertEqual(finding.package.name, "g:a")
        XCTAssertEqual(finding.recommendation, .upgrade(to: "1.2"))
        XCTAssertEqual(finding.recommendedVersion, "1.2")
        XCTAssertEqual(finding.severity, .critical)
        XCTAssertEqual(finding.matches.map(\.id), ["X"])
        XCTAssertEqual(finding.matches.first?.fix, .fixed("1.1"))
    }

    func testTheAuditSaysSoWhenNothingFixesAnAdvisory() async throws {
        let fake = FakeOSV()
        fake.affected = ["g:a@1.0": ["X"]]
        fake.advisories["X"] = advisoryJSON("X", name: "g:a", introduced: "0", fixed: nil, label: "LOW")
        let report = try await IDEDependencyAuditor(client: IDEOSVClient(transport: fake)).audit([.maven(group: "g", artifact: "a", version: "1.0")])
        XCTAssertEqual(report.findings.first?.recommendation, .noFixAvailable)
        XCTAssertNil(report.findings.first?.recommendedVersion)
    }

    func testTheAuditUsesTheHighestFixWhenSeveralAdvisoriesApply() async throws {
        let fake = FakeOSV()
        fake.affected = ["g:a@1.0": ["X", "Z"]]
        fake.advisories["X"] = advisoryJSON("X", name: "g:a", introduced: "0", fixed: "1.1")
        fake.advisories["Z"] = advisoryJSON("Z", name: "g:a", introduced: "0.5", fixed: "1.4", vector: "CVSS:3.1/AV:L/AC:H/PR:H/UI:R/S:U/C:L/I:N/A:N")
        let report = try await IDEDependencyAuditor(client: IDEOSVClient(transport: fake)).audit([.maven(group: "g", artifact: "a", version: "1.0")])
        XCTAssertEqual(report.findings.first?.recommendation, .upgrade(to: "1.4"))
        XCTAssertEqual(report.advisoryCount, 2)
    }

    func testAnAdvisoryThatCannotBeLoadedIsReportedAndNeverCalledClean() async throws {
        let fake = FakeOSV()
        fake.affected = ["g:a@1.0": ["X"], "g:b@1.0": ["W"]]
        fake.advisories["X"] = advisoryJSON("X", name: "g:a", introduced: "0", fixed: "1.1")
        fake.advisories["W"] = advisoryJSON("W", name: "g:b", introduced: "0", fixed: "1.1")
        fake.failingAdvisories = ["W"]
        let report = try await IDEDependencyAuditor(client: IDEOSVClient(transport: fake)).audit([
            .maven(group: "g", artifact: "a", version: "1.0"), .maven(group: "g", artifact: "b", version: "1.0")
        ])
        XCTAssertEqual(report.missingAdvisoryIDs, ["W"])
        XCTAssertEqual(report.findings.map(\.package.name), ["g:a"], "a library whose advisories did not load is not listed as vulnerable")
    }

    func testAnEmptyAuditAsksNothing() async throws {
        let fake = FakeOSV()
        let report = try await IDEDependencyAuditor(client: IDEOSVClient(transport: fake)).audit([])
        XCTAssertTrue(report.findings.isEmpty)
        XCTAssertTrue(fake.batches.isEmpty)
    }

    func testFindingsAreListedWorstFirst() async throws {
        let fake = FakeOSV()
        fake.affected = ["g:low@1": ["L"], "g:crit@1": ["C"], "g:high@1": ["H"]]
        fake.advisories["L"] = advisoryJSON("L", name: "g:low", introduced: "0", fixed: "2", label: "LOW")
        fake.advisories["C"] = advisoryJSON("C", name: "g:crit", introduced: "0", fixed: "2", label: "CRITICAL")
        fake.advisories["H"] = advisoryJSON("H", name: "g:high", introduced: "0", fixed: "2", label: "HIGH")
        let report = try await IDEDependencyAuditor(client: IDEOSVClient(transport: fake)).audit([
            .maven(group: "g", artifact: "low", version: "1"), .maven(group: "g", artifact: "crit", version: "1"), .maven(group: "g", artifact: "high", version: "1")
        ])
        XCTAssertEqual(report.findings.map(\.package.name), ["g:crit", "g:high", "g:low"])
    }

    // MARK: In a window

    @MainActor
    private func waitUntil(_ what: String, timeout: TimeInterval = 10, _ condition: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return XCTFail("timed out waiting for \(what)") }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    @MainActor
    func testAWindowChecksItsLibrariesAndUpdatesTheOneThePomDeclares() async throws {
        IDEWorkspace.isSessionPersistenceEnabled = false
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("audit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pom = directory.appendingPathComponent("pom.xml")
        try """
        <project>
          <dependencies>
            <dependency>
              <groupId>org.apache.logging.log4j</groupId>
              <artifactId>log4j-core</artifactId>
              <version>2.14.1</version>
            </dependency>
          </dependencies>
        </project>
        """.write(to: pom, atomically: true, encoding: .utf8)

        let workspace = IDEWorkspace()
        defer { workspace.teardown() }
        workspace.openProjectFolder(directory)
        // The jars as a Maven repository lays them out; only the paths are read.
        func jar(_ group: String, _ artifact: String, _ version: String) -> JavaExternalLibrary {
            JavaExternalLibrary(jar: directory
                .appendingPathComponent("repository/\(group.replacingOccurrences(of: ".", with: "/"))/\(artifact)/\(version)/\(artifact)-\(version).jar"))
        }
        workspace.externalLibraries.update(libraries: [
            jar("org.apache.logging.log4j", "log4j-core", "2.14.1"), jar("org.example", "transitive", "1.0"), jar("org.example", "clean", "3.0")
        ])
        XCTAssertEqual(workspace.dependencyAuditPackages().map(\.name), ["org.apache.logging.log4j:log4j-core", "org.example:clean", "org.example:transitive"])

        let fake = FakeOSV()
        fake.affected = ["org.apache.logging.log4j:log4j-core@2.14.1": ["X"], "org.example:transitive@1.0": ["T"]]
        fake.advisories["X"] = advisoryJSON("X", name: "org.apache.logging.log4j:log4j-core", introduced: "2.13.0", fixed: "2.17.1", label: "CRITICAL")
        fake.advisories["T"] = advisoryJSON("T", name: "org.example:transitive", introduced: "0", fixed: "1.1", label: "LOW")
        workspace.dependencyAudit.auditor = IDEDependencyAuditor(client: IDEOSVClient(transport: fake))

        XCTAssertFalse(workspace.showsDependencyAuditTab)
        workspace.analyzeDependencyVulnerabilities()
        XCTAssertTrue(workspace.showsDependencyAuditTab)
        XCTAssertTrue(workspace.bottomTabs.isSelected(.dependencyAudit))
        try await waitUntil("the audit") { workspace.dependencyAudit.state == .finished }

        let report = try XCTUnwrap(workspace.dependencyAudit.report)
        XCTAssertEqual(report.checkedCount, 3)
        XCTAssertEqual(report.findings.map(\.package.name), ["org.apache.logging.log4j:log4j-core", "org.example:transitive"])
        let core = try XCTUnwrap(report.findings.first)
        let transitive = try XCTUnwrap(report.findings.last)
        XCTAssertEqual(workspace.dependencyAudit.selectedFindingID, core.id, "the worst one is selected")
        XCTAssertEqual(workspace.dependencyAudit.declarations[core.id], "pom.xml: <version>")
        XCTAssertNil(workspace.dependencyAudit.declarations[transitive.id], "a library the build files do not declare cannot be updated")
        XCTAssertTrue(workspace.menuContributions(for: .tools).contains { $0.id == "dependencyAudit.analyze" }, "Tools ▸ Check Dependencies for Vulnerabilities")

        workspace.updateVulnerableDependency(core.id)
        try await waitUntil("the update") { workspace.dependencyAudit.updated[core.id] != nil }
        XCTAssertEqual(workspace.dependencyAudit.updated[core.id], "2.17.1")
        let text = try String(contentsOf: pom, encoding: .utf8)
        XCTAssertTrue(text.contains("<artifactId>log4j-core</artifactId>\n      <version>2.17.1</version>"), text)

        // Pressing Update on a library nobody declares changes nothing and says so.
        let before = workspace.notifications.items.count
        workspace.updateVulnerableDependency(transitive.id)
        try await waitUntil("the notice") { workspace.notifications.items.count > before }
        XCTAssertNil(workspace.dependencyAudit.updated[transitive.id])
        XCTAssertEqual(try String(contentsOf: pom, encoding: .utf8), text)
    }

    @MainActor
    func testAWindowWithNoLibrariesSaysSoInsteadOfAskingOSV() throws {
        IDEWorkspace.isSessionPersistenceEnabled = false
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("audit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let workspace = IDEWorkspace()
        defer { workspace.teardown() }
        let fake = FakeOSV()
        workspace.dependencyAudit.auditor = IDEDependencyAuditor(client: IDEOSVClient(transport: fake))
        workspace.openProjectFolder(directory)
        workspace.analyzeDependencyVulnerabilities()
        guard case .failed(let message) = workspace.dependencyAudit.state else { return XCTFail("\(workspace.dependencyAudit.state)") }
        XCTAssertTrue(message.contains("No Gradle or Maven libraries"))
        XCTAssertTrue(fake.batches.isEmpty, "nothing was sent")
    }

    // MARK: The panel

    /// Draws the Vulnerabilities tab offscreen so it can be looked at. Writes a PNG only when `UMBRA_AUDIT_PNG_DIR` is set.
    @MainActor
    func testThePanelShowsTheFindingsWithTheirActions() async throws {
        IDEWorkspace.isSessionPersistenceEnabled = false
        let fake = FakeOSV()
        fake.affected = [
            "org.apache.logging.log4j:log4j-core@2.14.1": ["A", "B"], "org.springframework:spring-core@5.3.10": ["C"],
            "com.example:abandoned@1.0": ["D"], "com.google.guava:guava@31.0-jre": ["E"]
        ]
        fake.advisories["A"] = advisoryJSON("A", name: "org.apache.logging.log4j:log4j-core", introduced: "2.0-beta9", fixed: "2.16.0", vector: "CVSS:3.1/AV:N/AC:L/PR:N/UI:N/S:C/C:H/I:H/A:H")
        fake.advisories["B"] = advisoryJSON("B", name: "org.apache.logging.log4j:log4j-core", introduced: "2.13.0", fixed: "2.15.0", vector: "CVSS:3.1/AV:N/AC:L/PR:N/UI:N/S:C/C:H/I:H/A:H")
        fake.advisories["C"] = advisoryJSON("C", name: "org.springframework:spring-core", introduced: "5.0.0", fixed: "5.3.18", label: "HIGH")
        fake.advisories["D"] = advisoryJSON("D", name: "com.example:abandoned", introduced: "0", fixed: nil, label: "MODERATE")
        fake.advisories["E"] = advisoryJSON("E", name: "com.google.guava:guava", introduced: "0", fixed: "32.0.0-jre", vector: "CVSS:3.1/AV:L/AC:H/PR:H/UI:R/S:U/C:L/I:N/A:N")
        let model = IDEDependencyAuditModel()
        model.auditor = IDEDependencyAuditor(client: IDEOSVClient(transport: fake))
        let packages: [IDEAuditPackage] = [
            .maven(group: "org.apache.logging.log4j", artifact: "log4j-core", version: "2.14.1"),
            .maven(group: "org.springframework", artifact: "spring-core", version: "5.3.10"),
            .maven(group: "com.example", artifact: "abandoned", version: "1.0"),
            .maven(group: "com.google.guava", artifact: "guava", version: "31.0-jre"),
            .maven(group: "org.slf4j", artifact: "slf4j-api", version: "2.0.13")
        ]
        model.start(packages: packages) { report in
            // Only log4j-core is written in a build file of this project.
            Dictionary(uniqueKeysWithValues: report.findings.filter { $0.package.name.hasSuffix("log4j-core") }.map { ($0.id, "pom.xml: <version>") })
        }
        try await waitUntil("the audit") { model.state == .finished }
        XCTAssertEqual(model.report?.findings.map(\.package.name), [
            "org.apache.logging.log4j:log4j-core", "org.springframework:spring-core", "com.example:abandoned", "com.google.guava:guava"
        ])
        model.markUpdated(try XCTUnwrap(model.report?.findings.last?.id), to: "32.0.0-jre")

        let workspace = IDEWorkspace()
        defer { workspace.teardown() }
        let view = IDEDependencyAuditPanel(model: model, ref: workspace.reference)
            .frame(width: 1100, height: 420)
            .background(IDEAppearance.ColorToken.window)
            .preferredColorScheme(IDEAppearance.preferredColorScheme)
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: 1100, height: 420)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(500))
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.fittingSize.width, 0)
        guard let directory = ProcessInfo.processInfo.environment["UMBRA_AUDIT_PNG_DIR"],
              let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: directory).appendingPathComponent("dependency-audit-panel.png"))
    }

    // MARK: osv.dev itself

    /// Asks the real osv.dev about log4j-core 2.14.1 (Log4Shell). Off unless `UMBRA_OSV_LIVE=1`: it needs a network.
    func testLiveOSVKnowsLog4ShellAndFindsAVersionThatIsClean() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["UMBRA_OSV_LIVE"] == "1", "set UMBRA_OSV_LIVE=1 to ask osv.dev")
        let package = IDEAuditPackage.maven(group: "org.apache.logging.log4j", artifact: "log4j-core", version: "2.14.1")
        let report = try await IDEDependencyAuditor().audit([package, .maven(group: "org.slf4j", artifact: "slf4j-api", version: "2.0.13")])
        let finding = try XCTUnwrap(report.findings.first { $0.package == package })
        XCTAssertTrue(finding.matches.contains { $0.advisory.cves.contains("CVE-2021-44228") }, "Log4Shell")
        XCTAssertEqual(finding.severity, .critical)
        let safe = try XCTUnwrap(finding.recommendedVersion, "\(finding.recommendation)")
        XCTAssertNotEqual(JavaMavenVersionOrder.compare(safe, "2.15.0"), .orderedAscending, "at least the first fix")
        // Whatever it recommends, osv.dev must agree it is clean.
        let again = try await IDEOSVClient().advisoryIDs(for: [.maven(group: "org.apache.logging.log4j", artifact: "log4j-core", version: safe)])
        XCTAssertTrue(again.values.allSatisfy(\.isEmpty), "\(safe) still has \(again)")
        print("OSVLIVE \(finding.matches.count) advisories, safe version \(safe), worst \(finding.severity.title) \(finding.highestScore ?? 0)")
    }

    // MARK: Changing a version in a build file

    private func file(_ name: String, _ text: String) -> IDEDependencyBuildFile {
        IDEDependencyBuildFile(url: URL(fileURLWithPath: "/project/\(name)"), text: text)
    }

    /// The text with every edit to `file` applied, the way the editor would.
    private func applied(_ edits: [IDEDependencyVersionEdit], to file: IDEDependencyBuildFile) -> String {
        var text = file.text as NSString
        for edit in edits.filter({ $0.file == file.url }).sorted(by: { $0.range.location > $1.range.location }) {
            text = text.replacingCharacters(in: edit.range, with: edit.replacement) as NSString
        }
        return text as String
    }

    func testAMavenVersionWrittenInTheDependencyIsChanged() {
        let pom = file("pom.xml", """
        <project><dependencies>
          <dependency>
            <groupId>org.apache.logging.log4j</groupId>
            <artifactId>log4j-core</artifactId>
            <version>2.14.1</version>
          </dependency>
          <dependency>
            <groupId>org.apache.logging.log4j</groupId>
            <artifactId>log4j-api</artifactId>
            <version>2.14.1</version>
          </dependency>
        </dependencies></project>
        """)
        let edits = IDEDependencyVersionEditor.edits(group: "org.apache.logging.log4j", artifact: "log4j-core", from: "2.14.1", to: "2.17.1", in: [pom])
        XCTAssertEqual(edits.count, 1)
        let result = applied(edits, to: pom)
        XCTAssertTrue(result.contains("<artifactId>log4j-core</artifactId>\n    <version>2.17.1</version>"))
        XCTAssertTrue(result.contains("<artifactId>log4j-api</artifactId>\n    <version>2.14.1</version>"), "the neighbour is untouched")
    }

    func testAMavenVersionKeptInAPropertyChangesTheProperty() {
        let parent = file("pom.xml", "<project><properties><log4j.version>2.14.1</log4j.version><other>2.14.1</other></properties></project>")
        let child = file("service/pom.xml", """
        <project><dependencies><dependency>
          <groupId>org.apache.logging.log4j</groupId><artifactId>log4j-core</artifactId><version>${log4j.version}</version>
        </dependency></dependencies></project>
        """)
        let edits = IDEDependencyVersionEditor.edits(group: "org.apache.logging.log4j", artifact: "log4j-core", from: "2.14.1", to: "2.17.1", in: [parent, child])
        XCTAssertEqual(edits.map(\.file), [parent.url])
        XCTAssertEqual(edits.first?.summary, "property log4j.version in pom.xml")
        XCTAssertEqual(applied(edits, to: parent), "<project><properties><log4j.version>2.17.1</log4j.version><other>2.14.1</other></properties></project>")
    }

    func testAMavenDependencyWithNoVersionOfItsOwnIsLeftAlone() {
        let pom = file("pom.xml", "<project><dependencies><dependency><groupId>g</groupId><artifactId>a</artifactId></dependency></dependencies></project>")
        XCTAssertTrue(IDEDependencyVersionEditor.edits(group: "g", artifact: "a", from: "1.0", to: "2.0", in: [pom]).isEmpty)
    }

    func testAVersionThatIsNotTheOneBeingLeftIsNotChanged() {
        let pom = file("pom.xml", "<project><dependencies><dependency><groupId>g</groupId><artifactId>a</artifactId><version>3.0</version></dependency></dependencies></project>")
        XCTAssertTrue(IDEDependencyVersionEditor.edits(group: "g", artifact: "a", from: "1.0", to: "2.0", in: [pom]).isEmpty)
    }

    func testGradleStringNotationIsChangedInGroovyAndKotlin() {
        let kotlin = file("build.gradle.kts", """
        dependencies {
            implementation("org.apache.logging.log4j:log4j-core:2.14.1")
            implementation("org.apache.logging.log4j:log4j-core:2.14.10")
            runtimeOnly("com.example:lib:1.0:jdk8")
        }
        """)
        let groovy = file("app/build.gradle", "dependencies {\n    compile 'org.apache.logging.log4j:log4j-core:2.14.1'\n    api \"com.example:lib:1.0@aar\"\n}\n")
        let core = IDEDependencyVersionEditor.edits(group: "org.apache.logging.log4j", artifact: "log4j-core", from: "2.14.1", to: "2.17.1", in: [kotlin, groovy])
        XCTAssertEqual(core.count, 2)
        XCTAssertTrue(applied(core, to: kotlin).contains("log4j-core:2.17.1\")"))
        XCTAssertTrue(applied(core, to: kotlin).contains("log4j-core:2.14.10\")"), "2.14.10 is another version")
        XCTAssertTrue(applied(core, to: groovy).contains("'org.apache.logging.log4j:log4j-core:2.17.1'"))
        let lib = IDEDependencyVersionEditor.edits(group: "com.example", artifact: "lib", from: "1.0", to: "2.0", in: [kotlin, groovy])
        XCTAssertTrue(applied(lib, to: kotlin).contains("com.example:lib:2.0:jdk8"), "a classifier stays")
        XCTAssertTrue(applied(lib, to: groovy).contains("com.example:lib:2.0@aar"), "an extension stays")
    }

    func testAGradleVariableIsChangedWhereItIsDefined() {
        let build = file("build.gradle.kts", """
        val log4j = "2.14.1"
        val unrelated = "2.14.1"
        dependencies { implementation("org.apache.logging.log4j:log4j-core:$log4j") }
        """)
        let groovy = file("sub/build.gradle", "def v = '2.14.1'\ndependencies { implementation \"org.apache.logging.log4j:log4j-core:${v}\" }\n")
        let properties = file("gradle.properties", "org.gradle.jvmargs=-Xmx2g\nlog4jVersion=2.14.1\n")
        let viaProperties = file("lib/build.gradle", "dependencies { implementation \"org.apache.logging.log4j:log4j-core:$log4jVersion\" }\n")
        let edits = IDEDependencyVersionEditor.edits(
            group: "org.apache.logging.log4j", artifact: "log4j-core", from: "2.14.1", to: "2.17.1", in: [build, groovy, properties, viaProperties]
        )
        XCTAssertEqual(applied(edits, to: build), build.text.replacingOccurrences(of: "val log4j = \"2.14.1\"", with: "val log4j = \"2.17.1\""))
        XCTAssertTrue(applied(edits, to: groovy).hasPrefix("def v = '2.17.1'"))
        XCTAssertEqual(applied(edits, to: properties), "org.gradle.jvmargs=-Xmx2g\nlog4jVersion=2.17.1\n")
    }

    func testAGradleMapNotationIsChanged() {
        let build = file("build.gradle", "dependencies {\n    implementation group: 'g', name: 'a', version: '1.0'\n}\n")
        let edits = IDEDependencyVersionEditor.edits(group: "g", artifact: "a", from: "1.0", to: "1.1", in: [build])
        XCTAssertEqual(applied(edits, to: build), "dependencies {\n    implementation group: 'g', name: 'a', version: '1.1'\n}\n")
    }

    func testAVersionCatalogIsChangedByLiteralOrByReference() {
        let catalog = file("gradle/libs.versions.toml", """
        [versions]
        log4j = "2.14.1"
        guava = "31.0-jre"

        [libraries]
        log4j-core = { module = "org.apache.logging.log4j:log4j-core", version.ref = "log4j" }
        log4j-api = { group = "org.apache.logging.log4j", name = "log4j-api", version = "2.14.1" }
        guava = "com.google.guava:guava:31.0-jre"
        slf4j = { module = "org.slf4j:slf4j-api", version = { ref = "slf4j" } }
        """)
        let core = IDEDependencyVersionEditor.edits(group: "org.apache.logging.log4j", artifact: "log4j-core", from: "2.14.1", to: "2.17.1", in: [catalog])
        XCTAssertTrue(applied(core, to: catalog).contains("log4j = \"2.17.1\""))
        XCTAssertTrue(applied(core, to: catalog).contains("name = \"log4j-api\", version = \"2.14.1\""), "the other library keeps its own literal")
        let api = IDEDependencyVersionEditor.edits(group: "org.apache.logging.log4j", artifact: "log4j-api", from: "2.14.1", to: "2.17.1", in: [catalog])
        XCTAssertTrue(applied(api, to: catalog).contains("name = \"log4j-api\", version = \"2.17.1\""))
        let guava = IDEDependencyVersionEditor.edits(group: "com.google.guava", artifact: "guava", from: "31.0-jre", to: "32.1.3-jre", in: [catalog])
        XCTAssertTrue(applied(guava, to: catalog).contains("guava = \"com.google.guava:guava:32.1.3-jre\""))
        XCTAssertTrue(IDEDependencyVersionEditor.edits(group: "org.slf4j", artifact: "slf4j-api", from: "2.0.9", to: "2.0.13", in: [catalog]).isEmpty,
                      "a reference with no [versions] entry has nothing to change")
    }

    func testNothingIsChangedForALibraryThatIsNotDeclaredOrForNoRealChange() {
        let build = file("build.gradle", "dependencies { implementation 'g:a:1.0' }")
        XCTAssertTrue(IDEDependencyVersionEditor.edits(group: "g", artifact: "other", from: "1.0", to: "2.0", in: [build]).isEmpty)
        XCTAssertTrue(IDEDependencyVersionEditor.edits(group: "g", artifact: "a", from: "1.0", to: "1.0", in: [build]).isEmpty)
        XCTAssertTrue(IDEDependencyVersionEditor.edits(group: "", artifact: "a", from: "1.0", to: "2.0", in: [build]).isEmpty)
    }

    func testEditsBecomeAWorkspaceEditWithLinesAndColumns() throws {
        let build = file("build.gradle", "plugins {}\ndependencies {\n    implementation 'g:a:1.0'\n}\n")
        let edits = IDEDependencyVersionEditor.edits(group: "g", artifact: "a", from: "1.0", to: "2.0", in: [build])
        let edit = IDEDependencyVersionEditor.workspaceEdit(from: edits, texts: [build.url: build.text], title: "Update a to 2.0")
        XCTAssertEqual(edit.title, "Update a to 2.0")
        let change = try XCTUnwrap(edit.changes[build.url]?.first)
        XCTAssertEqual(change.replacement, "2.0")
        XCTAssertEqual(change.range.start.line, 2)
        XCTAssertEqual(change.range.start.column, 24)
        XCTAssertEqual(change.range.end.column, 27)
        XCTAssertEqual(change.range.start.utf16Offset, (build.text as NSString).range(of: "1.0").location)
    }
}
