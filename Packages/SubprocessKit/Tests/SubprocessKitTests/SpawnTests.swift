import Darwin
import Foundation
import XCTest
@testable import SubprocessKit

final class SpawnTests: XCTestCase {
    func testDiscardDoesNotKeepAHundredMegabyteStream() async throws {
        var request = SubprocessRequest(
            executable: "/bin/dd", arguments: ["if=/dev/zero", "bs=1048576", "count=100"]
        )
        request.stdoutCapture = .discard
        request.stderrCapture = .discard
        let result = try await SubprocessRunner.run(request)
        XCTAssertTrue(result.exit.succeeded)
        XCTAssertTrue(result.stdout.isEmpty)
        XCTAssertEqual(result.stdout.omittedBytes, 100 * 1_048_576)
    }

    func testCapturesStdoutAndStderrSeparately() async throws {
        let result = try await SubprocessRunner.run(shell("echo out; echo err 1>&2"))
        XCTAssertEqual(result.exit, SubprocessExit(exitCode: 0, signal: nil))
        XCTAssertEqual(result.stdout.text, "out\n")
        XCTAssertEqual(result.stderr.text, "err\n")
        XCTAssertFalse(result.timedOut || result.cancelled)
    }

    func testMergedOutputInterleavesBothStreamsInOrder() async throws {
        var request = shell("echo one; echo two 1>&2; echo three")
        request.output = .merged
        let result = try await SubprocessRunner.run(request)
        XCTAssertEqual(result.stdout.text, "one\ntwo\nthree\n")
        XCTAssertTrue(result.stderr.isEmpty)
    }

    func testReportsExitCode() async throws {
        let result = try await SubprocessRunner.run(shell("exit 7"))
        XCTAssertEqual(result.exit, SubprocessExit(exitCode: 7, signal: nil))
        XCTAssertEqual(result.exit.status, 7)
    }

    func testReportsTheSignalAChildDiesFrom() async throws {
        let result = try await SubprocessRunner.run(shell("kill -9 $$"))
        XCTAssertNil(result.exit.exitCode)
        XCTAssertEqual(result.exit.signal, 9)
        XCTAssertEqual(result.exit.status, 9)
    }

    func testArgumentZeroIsTheExecutablePath() async throws {
        let result = try await SubprocessRunner.run(SubprocessRequest(executable: "/bin/sh", arguments: ["-c", "echo $0"]))
        XCTAssertEqual(result.stdout.text, "/bin/sh\n")
    }

    func testRunsInTheWorkingDirectory() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var request = shell("pwd -P")
        request.workingDirectory = directory
        let result = try await SubprocessRunner.run(request)
        let printed = URL(fileURLWithPath: result.stdout.text.trimmingCharacters(in: .whitespacesAndNewlines))
        XCTAssertEqual(printed.resolvingSymlinksInPath().path, directory.resolvingSymlinksInPath().path)
    }

    func testStandardInputIsClosedByDefault() async throws {
        // `cat` with no input only returns promptly if stdin is at EOF, not an open pipe or a terminal.
        var request = SubprocessRequest(executable: "/bin/cat")
        request.timeout = .seconds(10)
        let started = Date()
        let result = try await SubprocessRunner.run(request)
        XCTAssertEqual(result.exit.exitCode, 0)
        XCTAssertFalse(result.timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        XCTAssertTrue(result.stdout.isEmpty)
    }

    func testEnvironmentIsInheritedWhenNil() async throws {
        setenv("SUBPROCESSKIT_TEST_VALUE", "inherited", 1)
        defer { unsetenv("SUBPROCESSKIT_TEST_VALUE") }
        let result = try await SubprocessRunner.run(shell("echo $SUBPROCESSKIT_TEST_VALUE"))
        XCTAssertEqual(result.stdout.text, "inherited\n")
    }

    func testACustomEnvironmentReplacesTheInheritedOne() async throws {
        setenv("SUBPROCESSKIT_TEST_VALUE", "inherited", 1)
        defer { unsetenv("SUBPROCESSKIT_TEST_VALUE") }
        var request = shell("echo [$SUBPROCESSKIT_TEST_VALUE] [$OTHER]")
        request.environment = ["OTHER": "custom"]
        let result = try await SubprocessRunner.run(request)
        XCTAssertEqual(result.stdout.text, "[] [custom]\n")
    }

    func testAMissingExecutableIsALaunchFailure() async {
        do {
            _ = try await SubprocessRunner.run(SubprocessRequest(executable: "/does/not/exist"))
            XCTFail("expected a launch failure")
        } catch {
            XCTAssertEqual(error as? SubprocessError, .launchFailed(errno: ENOENT))
        }
    }

    func testAMissingWorkingDirectoryIsALaunchFailureNotAHang() async {
        var request = shell("echo hi")
        request.workingDirectory = URL(fileURLWithPath: "/does/not/exist")
        do {
            _ = try await SubprocessRunner.run(request)
            XCTFail("expected a launch failure")
        } catch {
            XCTAssertTrue(error is SubprocessError, "\(error)")
        }
    }

    func testLiveOutputArrivesBeforeTheChildEnds() async throws {
        let chunks = Chunks()
        let result = try await SubprocessRunner.run(shell("echo one; sleep 0.3; echo two")) { data, source in
            chunks.append(data, source)
        }
        XCTAssertEqual(chunks.text(.stdout), "one\ntwo\n")
        XCTAssertGreaterThanOrEqual(chunks.count, 2)
        XCTAssertEqual(result.stdout.text, "one\ntwo\n")
    }

    func testTheBlockingRunnerReturnsTheSameResult() throws {
        let result = try SubprocessRunner.runBlocking(shell("echo out; echo err 1>&2; exit 3"))
        XCTAssertEqual(result.exit.exitCode, 3)
        XCTAssertEqual(result.stdout.text, "out\n")
        XCTAssertEqual(result.stderr.text, "err\n")
    }

    func testTheBlockingRunnerThrowsLaunchFailures() {
        XCTAssertThrowsError(try SubprocessRunner.runBlocking(SubprocessRequest(executable: "/does/not/exist"))) {
            XCTAssertEqual($0 as? SubprocessError, .launchFailed(errno: ENOENT))
        }
    }

    func testATerminalMakesStandardOutputATerminal() async throws {
        var request = shell("if [ -t 1 ]; then echo tty; else echo pipe; fi")
        request.allocateTerminal = true
        let result = try await SubprocessRunner.run(request)
        XCTAssertTrue(result.exit.succeeded)
        XCTAssertEqual(result.stdout.text.trimmingCharacters(in: .whitespacesAndNewlines), "tty")
    }

    /// A terminal is for output. A test that reads input must see its end, not wait on the terminal.
    func testATerminalChildWithClosedInputReadsEndOfFile() async throws {
        var request = shell("if [ -t 0 ]; then echo tty-in; fi; cat; echo done")
        request.allocateTerminal = true
        request.timeout = .seconds(10)
        let result = try await SubprocessRunner.run(request)
        XCTAssertTrue(result.exit.succeeded, "\(result.exit)")
        XCTAssertEqual(result.stdout.text.trimmingCharacters(in: .whitespacesAndNewlines), "done")
    }

    func testATerminalChildReceivesTheInputData() async throws {
        var request = shell("cat; if [ -t 1 ]; then echo tty; fi")
        request.allocateTerminal = true
        request.standardInput = .data(Data("sent\n".utf8))
        request.timeout = .seconds(10)
        let result = try await SubprocessRunner.run(request)
        XCTAssertTrue(result.exit.succeeded, "\(result.exit)")
        XCTAssertEqual(result.stdout.text.split(whereSeparator: \.isNewline).map(String.init), ["sent", "tty"])
    }

    /// setsid fails with EPERM when the child is already a process group leader. A terminal
    /// launch relies on the session for the group instead of setting both flags.
    func testASessionAndAProcessGroupTogetherAreRejected() {
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        var flags = POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
        flags |= POSIX_SPAWN_SETSID | POSIX_SPAWN_SETPGROUP
        XCTAssertEqual(posix_spawnattr_setflags(&attributes, Int16(flags)), 0)
        XCTAssertEqual(posix_spawnattr_setpgroup(&attributes, 0), 0)
        var pid: pid_t = 0
        let path = strdup("/bin/echo")
        let argument = strdup("hi")
        defer {
            free(path)
            free(argument)
        }
        let argv: [UnsafeMutablePointer<CChar>?] = [path, argument, nil]
        let environment = ["PATH=/bin"]
        let envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup($0) } + [nil]
        defer { envp.forEach { free($0) } }
        let status = posix_spawn(&pid, "/bin/echo", nil, &attributes, argv, envp)
        if status == 0 { kill(pid, SIGKILL) }
        XCTAssertEqual(status, EPERM, "posix_spawn returned \(status)")
    }

    /// SwiftPM launches ask for both: a terminal so XCTest flushes each case, and a process group
    /// so cancelling the run signals the children `swift test` started.
    func testATerminalAndAProcessGroupBothStart() async throws {
        var request = shell(
            "if [ -t 1 ]; then echo tty; else echo pipe; fi; "
            + "pid=$$; pgid=$(ps -o pgid= -p \"$pid\"); echo \"$pid $pgid\""
        )
        request.allocateTerminal = true
        request.processGroup = true
        request.killGroupOnExit = true
        let result = try await SubprocessRunner.run(request)
        XCTAssertTrue(result.exit.succeeded, "\(result.exit)")
        let lines = result.stdout.text.split(whereSeparator: \.isNewline).map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        XCTAssertEqual(lines.first, "tty")
        let ids = lines.dropFirst().first?.split(whereSeparator: \.isWhitespace) ?? []
        XCTAssertEqual(ids.count, 2, "\(result.stdout.text)")
        XCTAssertEqual(ids[0], ids[1], "the session leader must be its own process group")
    }

    func testDescriptorsAreNotLeakedAcrossRuns() async throws {
        func openDescriptors() -> Int {
            (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? 0
        }
        _ = try await SubprocessRunner.run(shell("true"))
        let before = openDescriptors()
        for _ in 0..<50 {
            var request = shell("cat")
            request.standardInput = .data(Data("x".utf8))
            _ = try await SubprocessRunner.run(request)
        }
        XCTAssertLessThanOrEqual(openDescriptors(), before + 2)
    }
}
