import Darwin
import Foundation

/// Owns one PTY master fd and the shell living on its slave side.
///
/// This is the process half of Step 3: spawn with the slave as the
/// controlling terminal (so `isatty`, job control and `SIGWINCH` work —
/// plain pipes break `vim`, `less` and interactive shells), pump master
/// output to ``onOutput`` and queued input to the shell, and report process end exactly once through
/// ``onExit``. Bytes flow into the parser half (`GhosttyVtTerminal`)
/// from `onOutput`.
///
/// Callbacks fire on a private serial queue, never the main thread.
/// Every public method is safe to call from any thread.
final class GhosttyPtyProcess: @unchecked Sendable {
    /// Raw master-side bytes. Fires on the internal I/O queue.
    var onOutput: (@Sendable (Data) -> Void)?
    /// Shell exit code, or `128 + signal` when killed by a signal.
    /// Fires exactly once per started process, on the I/O queue.
    var onExit: (@Sendable (Int32) -> Void)?

    private let lock = NSLock()
    private var masterFD: Int32 = -1
    private var childPid: pid_t = -1
    private var exitFired = false
    /// Size to apply again on first output. `spawn` keeps the slave open across
    /// posix_spawn and sets the size after it, so the child starts with the
    /// right size (closing the last slave fd first used to reset it to 0×0 for
    /// everything that ran before the first output). This is the backstop:
    /// the child must have opened the slave to produce output, and nothing
    /// reopens it afterwards.
    private var pendingSizeApply: (cols: Int, rows: Int)?
    /// Set by `terminate()`; makes the monitor tear down instead of reading.
    private var terminating = false
    /// Self-pipe: `terminate()` writes a byte so a monitor blocked in
    /// `poll()` wakes up. Both ends cloexec; owned by the monitor cycle.
    private var wakeupPipe: (read: Int32, write: Int32)?
    /// Input the shell side has not taken yet. The monitor writes it: a full tty queue (a paste into
    /// a program that has stopped reading) would block the caller, which is the main thread.
    private var pendingInput = Data()
    /// How much of `pendingInput` has been written.
    private var pendingInputOffset = 0
    private let ioQueue = DispatchQueue(label: "com.umbra.GhosttyPtyProcess.io", qos: .userInitiated)

    deinit {
        // Backstop; callers should invoke terminate() explicitly so exit
        // reporting stays ordered. Safe from any thread: only sets a flag
        // and writes one byte to the pipe.
        initiateTermination()
    }

    /// The shell pid while running, `-1` otherwise. Used to SIGHUP the
    /// shell on close (interactive shells ignore SIGTERM).
    var shellPid: pid_t {
        lock.withLock { childPid }
    }

    var running: Bool {
        lock.withLock { childPid > 0 }
    }

    /// Starts the shell. Idempotent: returns `false` without doing anything
    /// when a process is already running.
    ///
    /// - Parameters:
    ///   - executable: Resolved shell path (e.g. `/bin/zsh`).
    ///   - execName: `argv[0]` (e.g. `-zsh`) so rc files load like Terminal.app.
    ///   - currentDirectory: The shell's starting directory.
    ///   - arguments: `argv[1…]`, after `execName`.
    ///   - environment: Extra variables for the child. A non-empty `TERM` or
    ///     `COLORTERM` here names this terminal; otherwise they are
    ///     `xterm-256color` and `truecolor`.
    ///   - parentEnvironment: Everything else the child inherits. Defaults to
    ///     this process. Variables that name the parent's terminal (`TERM`,
    ///     `LINES`, `TERM_PROGRAM`, `GHOSTTY_*`…, see
    ///     ``inheritedTerminalVariables``) are dropped: they describe whatever
    ///     launched Umbra, not this PTY.
    @discardableResult
    func start(
        executable: String,
        execName: String,
        currentDirectory: String,
        arguments: [String] = [],
        environment: [String: String]? = nil,
        parentEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        cols: Int = 80,
        rows: Int = 24
    ) -> Bool {
        lock.withLock {
            guard childPid <= 0 else { return false }
            guard let (master, pid) = Self.spawn(
                executable: executable,
                execName: execName,
                currentDirectory: currentDirectory,
                arguments: arguments,
                environment: environment,
                parentEnvironment: parentEnvironment,
                cols: cols,
                rows: rows
            ) else { return false }
            masterFD = master
            childPid = pid
            exitFired = false
            terminating = false
            pendingSizeApply = (cols, rows)
            dropPendingInput()
            // The monitor writes only what the tty takes, so that it can always come back to read.
            _ = fcntl(master, F_SETFL, fcntl(master, F_GETFL) | O_NONBLOCK)
            var fds = [Int32](repeating: 0, count: 2)
            let piped = fds.withUnsafeMutableBufferPointer { ptr in
                Darwin.pipe(ptr.baseAddress!)
            }
            guard piped == 0 else {
                Darwin.close(master)
                masterFD = -1
                childPid = -1
                kill(pid, SIGKILL)
                return false
            }
            _ = fcntl(fds[0], F_SETFD, FD_CLOEXEC)
            _ = fcntl(fds[1], F_SETFD, FD_CLOEXEC)
            // Non-blocking read end so drainWakeup terminates.
            let flags = fcntl(fds[0], F_GETFL)
            _ = fcntl(fds[0], F_SETFL, flags | O_NONBLOCK)
            wakeupPipe = (fds[0], fds[1])
            startMonitor()
            return true
        }
    }

    /// Sends stdin bytes to the shell, in order. Never blocks: bytes wait here until the program
    /// reads them, and are dropped when it ends.
    func write(_ data: Data) {
        guard !data.isEmpty else {
            return
        }
        lock.withLock {
            guard masterFD >= 0, !terminating else {
                return
            }
            // The monitor watches for room for as long as something waits: one wake-up is enough.
            if pendingInput.isEmpty, let wakeupPipe { Self.signal(wakeupPipe.write) }
            pendingInput.append(data)
        }
    }

    /// Propagates a view resize to the foreground job (`stty size` reflects it).
    func setWindowSize(cols: Int, rows: Int) {
        lock.withLock {
            pendingSizeApply = (cols, rows)
            // Under the lock, so the descriptor cannot be closed (and reused) in between.
            guard masterFD >= 0 else {
                return
            }
            Self.applySize(fd: masterFD, cols: cols, rows: rows)
            if childPid > 0 { killpg(childPid, SIGWINCH) }
        }
    }

    private static func applySize(fd: Int32, cols: Int, rows: Int) {
        var ws = winsize()
        ws.ws_col = UInt16(clamping: max(cols, 1))
        ws.ws_row = UInt16(clamping: max(rows, 1))
        _ = withUnsafeMutablePointer(to: &ws) { ptr in
            ioctl(fd, TIOCSWINSZ, ptr)
        }
    }

    /// Ends the shell and its foreground jobs. `terminate()` in SwiftTerm
    /// closes the terminal side and sends SIGTERM, which an interactive
    /// shell ignores — SIGHUP is what a closing terminal sends, so the
    /// monitor sends that and then closes the master (the kernel hangup
    /// SIGHUPs the foreground group directly, which is what actually kills
    /// jobs whose shell ignores the first SIGHUP). Safe to call when
    /// nothing is running.
    ///
    /// The monitor owns every fd operation: on Darwin, `close()` blocks
    /// while another thread is inside `read()` on the same fd (the tty
    /// layer serializes them), which deadlocks teardown. So this only
    /// flags and wakes the monitor; the exit callback still fires exactly
    /// once, from the monitor.
    func terminate() {
        initiateTermination()
    }

    private func initiateTermination() {
        lock.withLock {
            terminating = true
            if let wakeupPipe { Self.signal(wakeupPipe.write) }
        }
    }

    private static func signal(_ fd: Int32) {
        var byte: UInt8 = 1
        _ = Darwin.write(fd, &byte, 1)
    }

    // MARK: - Private

    private func startMonitor() {
        ioQueue.async { [weak self] in
            self?.monitorLoop()
        }
    }

    // swiftlint:disable:next function_body_length
    private func monitorLoop() {
        let fd = lock.withLock { masterFD }
        let wake = lock.withLock { wakeupPipe?.read ?? -1 }
        guard fd >= 0, wake >= 0 else { return }
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let hasInput = lock.withLock { !pendingInput.isEmpty }
            var fds = [
                pollfd(fd: fd, events: Int16(hasInput ? POLLIN | POLLOUT : POLLIN), revents: 0),
                pollfd(fd: wake, events: Int16(POLLIN), revents: 0),
            ]
            let ready = fds.withUnsafeMutableBufferPointer { ptr in
                Darwin.poll(ptr.baseAddress, nfds_t(ptr.count), -1)
            }
            if ready < 0 {
                if errno == EINTR { continue }
                break
            }
            if fds[1].revents & Int16(POLLIN) != 0 {
                drainWakeup(fd: wake)
                if lock.withLock({ terminating }) {
                    forceTeardown(master: fd)
                    return
                }
            }
            let masterEvents = fds[0].revents
            if masterEvents & Int16(POLLOUT) != 0 { writePendingInput(to: fd) }
            guard masterEvents & Int16(POLLIN) != 0 else {
                if masterEvents & ~Int16(POLLOUT) != 0 { break } // ERR/HUP/NVAL: slave side gone.
                continue
            }
            let count = buffer.withUnsafeMutableBufferPointer { ptr in
                Darwin.read(fd, ptr.baseAddress, ptr.count)
            }
            if count > 0 {
                let pending: (cols: Int, rows: Int)? = lock.withLock {
                    let current = pendingSizeApply
                    pendingSizeApply = nil
                    return current
                }
                if let pending {
                    Self.applySize(fd: fd, cols: pending.cols, rows: pending.rows)
                    let pgid = lock.withLock { childPid }
                    if pgid > 0 { killpg(pgid, SIGWINCH) }
                }
                onOutput?(Data(buffer.prefix(count)))
                continue
            }
            if count < 0, errno == EINTR || errno == EAGAIN { continue }
            break // EOF or EIO/EBADF: the slave side is gone.
        }
        naturalReap(master: fd)
    }

    /// Writes what the tty has room for. An error is left for the read side to see.
    private func writePendingInput(to fd: Int32) {
        lock.withLock {
            let written = pendingInput.withUnsafeBytes { raw in
                let rest = UnsafeRawBufferPointer(rebasing: raw[pendingInputOffset...])
                return Darwin.write(fd, rest.baseAddress, min(rest.count, 4_096))
            }
            if written < 0, errno == EINTR || errno == EAGAIN {
                return
            }
            pendingInputOffset += written
            if written < 0 || pendingInputOffset >= pendingInput.count { dropPendingInput() }
        }
    }

    /// Call with the lock held.
    private func dropPendingInput() {
        pendingInput = Data()
        pendingInputOffset = 0
    }

    private func drainWakeup(fd: Int32) {
        var byte: UInt8 = 0
        while Darwin.read(fd, &byte, 1) > 0 {}
    }

    /// terminate() path: SIGHUP the shell, then close the master so the
    /// kernel hangs up the tty (SIGHUP to the whole foreground group —
    /// this kills jobs a shell-level SIGHUP alone leaves behind), then reap
    /// with SIGKILL escalation so window close never hangs. Runs on the
    /// monitor thread, which is the only thread ever touching these fds.
    private func forceTeardown(master fd: Int32) {
        let pid = lock.withLock { childPid }
        if pid > 0 { kill(pid, SIGHUP) }
        closePty(fd)
        let code = Self.waitForExit(pid: pid)
        closeWakeup()
        finishExit(code: code)
    }

    /// Shell-exited-on-its-own path: reap, close, report.
    private func naturalReap(master fd: Int32) {
        let pid = lock.withLock { childPid }
        let code = Self.waitForExit(pid: pid)
        closePty(fd)
        closeWakeup()
        finishExit(code: code)
    }

    /// Forgets the descriptor before closing it: its number can belong to another file a moment later.
    private func closePty(_ fd: Int32) {
        lock.withLock {
            masterFD = -1
            dropPendingInput()
        }
        Darwin.close(fd)
    }

    private func closeWakeup() {
        let pipe = lock.withLock { () -> (read: Int32, write: Int32)? in
            defer { wakeupPipe = nil }
            return wakeupPipe
        }
        if let pipe {
            Darwin.close(pipe.read)
            Darwin.close(pipe.write)
        }
    }

    private func finishExit(code: Int32) {
        let shouldFire = lock.withLock { () -> Bool in
            masterFD = -1
            childPid = -1
            pendingSizeApply = nil
            guard !exitFired else { return false }
            exitFired = true
            return true
        }
        if shouldFire { onExit?(code) }
    }

    /// Bounded reap: the shell should die from SIGHUP/tty hangup (or have
    /// exited on its own); escalate to SIGKILL rather than hang teardown.
    private static func waitForExit(pid: pid_t) -> Int32 {
        if pid > 0 {
            var raw: Int32 = 0
            var done: pid_t = 0
            for _ in 0..<20 {
                done = waitpid(pid, &raw, WNOHANG)
                if done == pid || (done < 0 && errno != EINTR) { break }
                usleep(100_000)
            }
            // Only a child that is still there: once reaped, its pid can be another process.
            if done != pid, done == 0 || errno == EINTR {
                kill(pid, SIGKILL)
                while waitpid(pid, &raw, 0) < 0, errno == EINTR {}
            }
            // waitpid status macros (WIFEXITED et al.) are C macros, not
            // visible to Swift: decode manually. Exited: low 7 bits zero,
            // code in the next 8. Signaled: low 7 bits hold the signal.
            let lowBits = raw & 0x7F
            if lowBits == 0 {
                return (raw >> 8) & 0xFF
            } else if lowBits != 0x7F {
                return 128 + lowBits
            }
        }
        return -1
    }

    /// Variables that describe the terminal Umbra itself was started from (`./run.sh` in Ghostty,
    /// iTerm or Terminal.app), never this PTY. `LINES`/`COLUMNS` matter most: `less` (psql's pager)
    /// prefers them over the window size, so a stale pair draws a page taller or wider than the view.
    static let inheritedTerminalVariables: Set<String> = [
        "TERM", "COLORTERM", "LINES", "COLUMNS",
        "TERM_PROGRAM", "TERM_PROGRAM_VERSION", "TERM_SESSION_ID",
        "LC_TERMINAL", "LC_TERMINAL_VERSION", "VTE_VERSION",
    ]
    static let inheritedTerminalPrefixes = ["GHOSTTY_", "ITERM_", "KITTY_", "WEZTERM_"]

    /// The child's environment: the parent's, minus what describes the parent's terminal, plus
    /// `overrides` (Settings ▸ Terminal, which may set any of them on purpose). `TERM` and
    /// `COLORTERM` default to `xterm-256color` and `truecolor`.
    static func childEnvironment(parent: [String: String], overrides: [String: String]?) -> [String: String] {
        var merged = parent.filter { key, _ in
            !inheritedTerminalVariables.contains(key)
                && !inheritedTerminalPrefixes.contains(where: { key.hasPrefix($0) })
        }
        if let overrides {
            for (key, value) in overrides { merged[key] = value }
        }
        if merged["TERM"]?.isEmpty != false { merged["TERM"] = "xterm-256color" }
        if merged["COLORTERM"]?.isEmpty != false { merged["COLORTERM"] = "truecolor" }
        return merged
    }

    private static func spawn(
        executable: String,
        execName: String,
        currentDirectory: String,
        arguments: [String],
        environment: [String: String]?,
        parentEnvironment: [String: String],
        cols: Int,
        rows: Int
    ) -> (master: Int32, pid: pid_t)? {
        var ws = winsize()
        ws.ws_col = UInt16(clamping: max(cols, 1))
        ws.ws_row = UInt16(clamping: max(rows, 1))
        var master: Int32 = -1
        var slave: Int32 = -1
        guard openpty(&master, &slave, nil, nil, &ws) == 0 else { return nil }
        // The child opens the slave by path *after* setsid, which is what makes it the controlling
        // terminal. The parent's slave fd stays open until posix_spawn has returned: closing the last
        // reference to a tty resets it, window size included, so a program that ran before the
        // shell's first output (`stty size`, psql's pager decision) used to see 0×0.
        // POSIX_SPAWN_CLOEXEC_DEFAULT keeps the child from inheriting it.
        guard let slavePath = ptsname(master).map({ String(cString: $0) }) else {
            Darwin.close(master)
            Darwin.close(slave)
            return nil
        }
        defer { Darwin.close(slave) }

        var attrs = posix_spawnattr_t?(nil)
        var actions = posix_spawn_file_actions_t?(nil)
        posix_spawnattr_init(&attrs)
        posix_spawn_file_actions_init(&actions)
        defer {
            posix_spawnattr_destroy(&attrs)
            posix_spawn_file_actions_destroy(&actions)
        }
        posix_spawnattr_setflags(&attrs, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        // Order matters: open the slave while session leader (acquires the
        // controlling terminal), dup onto stdio, then drop the extra fd.
        posix_spawn_file_actions_addclose(&actions, master)
        posix_spawn_file_actions_addopen(&actions, 3, slavePath, O_RDWR, 0o600)
        posix_spawn_file_actions_adddup2(&actions, 3, STDIN_FILENO)
        posix_spawn_file_actions_adddup2(&actions, 3, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&actions, 3, STDERR_FILENO)
        posix_spawn_file_actions_addclose(&actions, 3)
        posix_spawn_file_actions_addchdir(&actions, currentDirectory)

        let merged = childEnvironment(parent: parentEnvironment, overrides: environment)
        let envStrings = merged.map { "\($0.key)=\($0.value)" }
        let argv: [String] = [execName] + arguments

        var pid = pid_t(-1)
        let spawned: Int32 = envStrings.withCStringArray { envp in
            argv.withCStringArray { argvp in
                posix_spawn(&pid, executable, &actions, &attrs, argvp, envp)
            }
        }
        guard spawned == 0 else {
            Darwin.close(master)
            return nil
        }
        // The child has opened the slave by the time posix_spawn returns (file actions run before
        // exec); restating the size here covers a kernel that resets it on that open anyway.
        applySize(fd: master, cols: cols, rows: rows)
        return (master, pid)
    }
}

private extension Array where Element == String {
    /// Calls `body` with a NULL-terminated `char *` array of the elements.
    func withCStringArray<T>(_ body: ([UnsafeMutablePointer<CChar>?]) -> T) -> T {
        var pointers: [UnsafeMutablePointer<CChar>?] = map { strdup($0) }
        defer { pointers.forEach { if let p = $0 { free(p) } } }
        pointers.append(nil)
        return body(pointers)
    }
}
