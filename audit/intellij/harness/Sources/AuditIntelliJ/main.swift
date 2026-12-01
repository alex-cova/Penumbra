import Foundation

@main
struct AuditIntelliJ {
    static func main() async {
        let arguments = CommandLine.arguments
        let audit = URL(fileURLWithPath: arguments.count > 1 ? arguments[1] : FileManager.default.currentDirectoryPath)
            .standardizedFileURL
        let fixture = audit.appendingPathComponent("fixture-project")
        let work = audit.appendingPathComponent("work")
        let logURL = audit.appendingPathComponent("logs/harness.log")
        do {
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            let log = try Log(url: logURL)
            defer { log.close() }
            log.line("AUDIT start \(ISO8601DateFormatter().string(from: Date())) fixture \(fixture.path)")
            let runner = Runner(audit: audit, fixture: fixture, log: log, work: work)
            await runner.run(persistOnly: arguments.contains("--persist-only"))
            log.line("AUDIT done")
        } catch {
            fputs("audit failed: \(error)\n", stderr)
            exit(1)
        }
    }
}
