@testable import JavaIntelligence
import XCTest

/// `jfr print` is capped in heap and retried higher only when it runs out, so a big recording does
/// not make the JVM grow into a quarter of the machine's RAM.
final class JavaRecordingImporterHeapTests: XCTestCase {
    private var directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("heap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testPrintInvocationPutsTheHeapCapBeforeTheCommand() {
        let jfr = URL(fileURLWithPath: "/jdk/bin/jfr"), recording = URL(fileURLWithPath: "/r/rec.jfr")
        let capped = JavaFlightRecorder.printInvocation(jfr: jfr, recording: recording, events: ["jdk.ExecutionSample"], maxHeapGiB: 2)
        XCTAssertEqual(capped.arguments.prefix(2), ["-J-Xmx2g", "print"])
        let plain = JavaFlightRecorder.printInvocation(jfr: jfr, recording: recording, events: ["jdk.ExecutionSample"])
        XCTAssertEqual(plain.arguments.first, "print", "no cap, no flag")
    }

    func testRungsStartSmallEndUncappedAndSkipWhatTheMachineCannotAfford() {
        XCTAssertEqual(JavaRecordingImporter.heapRungs(physicalGiB: 64), [2, 4, 8, nil])
        XCTAssertEqual(JavaRecordingImporter.heapRungs(physicalGiB: 8), [2, 4, nil])
        XCTAssertEqual(JavaRecordingImporter.heapRungs(physicalGiB: 2), [nil])
    }

    /// A stand-in `jfr` that prints the fixture and then dies of `OutOfMemoryError` while it has
    /// less than `succeedsAtGiB`, as the real one does on a big recording.
    private func fakeJFR(succeedsAtGiB: Int) throws -> URL {
        let fixture = InstrumentationFixtures.url("JavaProfiling", "mixed-print.txt")
        let script = directory.appendingPathComponent("jfr")
        let body = """
        #!/bin/sh
        cap=0
        for arg in "$@"; do
          case "$arg" in -J-Xmx*g) cap=${arg#-J-Xmx}; cap=${cap%g};; esac
        done
        echo "$cap" >> "\(directory.path)/caps"
        cat "\(fixture.path)"
        if [ "$cap" != 0 ] && [ "$cap" -lt \(succeedsAtGiB) ]; then
          echo "java.lang.OutOfMemoryError: Java heap space" >&2
          exit 1
        fi
        """
        try body.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return script
    }

    func testOutOfMemoryRetriesWithMoreHeapAndKeepsNothingOfTheFailedAttempt() async throws {
        try XCTSkipIf(ProcessInfo.processInfo.physicalMemory < 8 << 30, "needs the 2, 4 GiB rungs")
        let reference = try await JavaRecordingImporter.importProfile(
            jfr: fakeJFR(succeedsAtGiB: 0), recordings: [URL(fileURLWithPath: "/r/rec.jfr")]
        )
        try? FileManager.default.removeItem(at: directory.appendingPathComponent("caps"))

        let profile = try await JavaRecordingImporter.importProfile(
            jfr: fakeJFR(succeedsAtGiB: 4), recordings: [URL(fileURLWithPath: "/r/rec.jfr")]
        )
        let caps = try String(contentsOf: directory.appendingPathComponent("caps"), encoding: .utf8)
            .split(separator: "\n").map(String.init)
        XCTAssertEqual(caps, ["2", "4"], "2 GiB ran out, 4 GiB was enough")
        XCTAssertGreaterThan(reference.cpuSamples, 0)
        XCTAssertEqual(profile.cpuSamples, reference.cpuSamples, "the events of the failed attempt were forgotten")
        XCTAssertEqual(profile.cpu.totalSamples, reference.cpu.totalSamples)
        XCTAssertEqual(profile.gcPauses.count, reference.gcPauses.count)
    }

    func testAnErrorThatIsNotOutOfMemoryIsNotRetried() async throws {
        let script = directory.appendingPathComponent("jfr")
        try "#!/bin/sh\necho 'broken recording' >&2\nexit 2\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        do {
            _ = try await JavaRecordingImporter.importProfile(jfr: script, recordings: [URL(fileURLWithPath: "/r/rec.jfr")])
            XCTFail("should have thrown")
        } catch let error as JavaRecordingImportError {
            XCTAssertEqual(error, .toolFailed(message: "broken recording"))
        }
    }
}
