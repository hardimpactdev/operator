import Darwin
import Foundation
import OperatorCore

/// One helper process: spawned with posix_spawn so it can get an extra pipe end as fd 3 (the
/// audio stream; Foundation's Process cannot pass one). Every other descriptor is closed in the
/// child (`POSIX_SPAWN_CLOEXEC_DEFAULT`). stdout is read as protocol lines, stderr as diagnostic
/// lines (at most 700 characters each, as main.rs kept them).
public final class HelperProcess: @unchecked Sendable {
    public struct Launch: Sendable {
        public var executable: URL
        public var arguments: [String]
        /// The child's whole environment (nothing is inherited implicitly).
        public var environment: [String: String]
        /// Becomes the child's fd 3 when set. The caller keeps and closes its own copy.
        public var fd3: Int32?
        public init(executable: URL, arguments: [String], environment: [String: String], fd3: Int32? = nil) {
            self.executable = executable; self.arguments = arguments; self.environment = environment; self.fd3 = fd3
        }
    }

    public static let stderrLineLimit = 700

    public let pid: pid_t
    private let stdinFD: Int32
    /// Guards `quiet` and `exited`.
    private let lock = NSLock()
    /// Guards stdin: held during a write, so the descriptor is never closed under a writer.
    private let writeLock = NSLock()
    private var quiet = false
    private var exited = false
    private var stdinOpen = true
    private let reaped = DispatchGroup()

    /// - Parameters:
    ///   - onLine: each stdout line, on the reader thread.
    ///   - onErrorLine: each stderr line, on its reader thread.
    ///   - onExit: the wait status after the process was reaped; not called
    ///     after `terminate()`.
    public init(_ launch: Launch, onLine: @escaping @Sendable (String) -> Void, onErrorLine: @escaping @Sendable (String) -> Void,
                onExit: @escaping @Sendable (Int32) -> Void) throws {
        let input = try Self.pipe()
        let output: (read: Int32, write: Int32)
        let errors: (read: Int32, write: Int32)
        do { output = try Self.pipe() } catch { Self.close(input); throw error }
        do { errors = try Self.pipe() } catch { Self.close(input); Self.close(output); throw error }
        var pid: pid_t = 0
        let spawned = Self.spawn(launch, stdin: input.read, stdout: output.write, stderr: errors.write, pid: &pid)
        // The child's ends stay with the child.
        Darwin.close(input.read); Darwin.close(output.write); Darwin.close(errors.write)
        guard spawned == 0 else {
            Darwin.close(input.write); Darwin.close(output.read); Darwin.close(errors.read)
            throw HelperChannelError("\(launch.executable.lastPathComponent) could not start (\(String(cString: strerror(spawned)))).")
        }
        self.pid = pid
        stdinFD = input.write
        _ = fcntl(stdinFD, F_SETNOSIGPIPE, 1)
        _ = fcntl(stdinFD, F_SETFL, fcntl(stdinFD, F_GETFL) | O_NONBLOCK)
        reaped.enter()
        Self.thread("stderr \(pid)") {
            var framer = HelperLineFramer()
            Self.readAll(errors.read) { chunk in
                for line in framer.append(chunk) { onErrorLine(String(line.prefix(Self.stderrLineLimit))) }
            }
            if let last = framer.finish() { onErrorLine(String(last.prefix(Self.stderrLineLimit))) }
            Darwin.close(errors.read)
        }
        let outputEnded = DispatchGroup()
        outputEnded.enter()
        Self.thread("stdout \(pid)") {
            defer { outputEnded.leave() }
            var framer = HelperLineFramer()
            Self.readAll(output.read) { chunk in framer.append(chunk).forEach(onLine) }
            if let last = framer.finish() { onLine(last) }
            Darwin.close(output.read)
        }
        // Reap independently: a descendant can retain stdout after this process exits.
        Self.thread("wait \(pid)") { [self] in
            var status: Int32 = 0
            while waitpid(self.pid, &status, 0) == -1 && errno == EINTR {}
            lock.lock()
            exited = true
            lock.unlock()
            closeInput()
            reaped.leave()
            // Keep protocol events before the unexpected-exit event, without making shutdown
            // wait for descendants that retained the stdout descriptor.
            outputEnded.wait()
            lock.lock(); let silent = quiet; lock.unlock()
            if !silent { onExit(status) }
        }
    }

    /// Whether the child has been reaped.
    public var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return !exited
    }

    /// Writes a protocol line with a bounded deadline. The main actor and keyboard thread both
    /// use this path; a stuck helper must never prevent AppKit from receiving Quit.
    public func write(line: String) throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 0.2
        guard writeLock.lock(before: Date().addingTimeInterval(0.2)) else {
            throw HelperChannelError("The helper stopped reading requests. Try again.")
        }
        defer { writeLock.unlock() }
        guard stdinOpen, isRunning else { throw HelperChannelError("The helper is not running. Try again.") }
        let bytes = Array((line + "\n").utf8)
        var offset = 0
        while offset < bytes.count {
            let written = bytes.withUnsafeBytes { Darwin.write(stdinFD, $0.baseAddress! + offset, bytes.count - offset) }
            if written > 0 { offset += written; continue }
            if written < 0 && errno == EINTR { continue }
            if written < 0 && errno == EAGAIN {
                let left = deadline - ProcessInfo.processInfo.systemUptime
                if left > 0 {
                    var descriptor = pollfd(fd: stdinFD, events: Int16(POLLOUT), revents: 0)
                    _ = poll(&descriptor, 1, Int32(ceil(left * 1000)))
                    continue
                }
            }
            // A partial line cannot be reused safely. Let the supervisor recover the helper,
            // and the coordinator's normal send-failure path report the failed request.
            signalProcess(SIGKILL)
            throw HelperChannelError("The helper stopped reading requests. Try again.")
        }
    }

    private func signalProcess(_ signal: Int32) {
        lock.lock(); defer { lock.unlock() }
        if !exited { kill(pid, signal) }
    }

    /// Stops on purpose, without an unexpected-exit notification.
    public func terminate(timeout: Double = 0.5) {
        lock.lock()
        quiet = true
        if !exited { kill(pid, SIGKILL) }
        lock.unlock()
        _ = reaped.wait(timeout: .now() + timeout)
    }

    /// EOF first, then TERM and KILL. Run off the main actor; the total wait is at most 0.5 s.
    /// Do not wait for a blocked stdin writer before starting the deadline.
    public func stop() {
        lock.lock(); quiet = true; lock.unlock()
        if writeLock.try() {
            if stdinOpen { stdinOpen = false; Darwin.close(stdinFD) }
            writeLock.unlock()
        }
        if reaped.wait(timeout: .now() + 0.15) == .success { return }
        signalProcess(SIGTERM)
        if reaped.wait(timeout: .now() + 0.15) == .success { return }
        terminate(timeout: 0.2)
    }

    /// Closes stdin: a helper ends when its input ends.
    public func closeInput() {
        writeLock.lock(); defer { writeLock.unlock() }
        if stdinOpen { stdinOpen = false; Darwin.close(stdinFD) }
    }

    // MARK: Spawning

    private static func spawn(_ launch: Launch, stdin: Int32, stdout: Int32, stderr: Int32, pid: inout pid_t) -> Int32 {
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer { posix_spawn_file_actions_destroy(&actions); posix_spawnattr_destroy(&attributes) }
        // Every pipe end sits at fd 10 or above (see `pipe()`), so these never overwrite each other.
        posix_spawn_file_actions_adddup2(&actions, stdin, 0)
        posix_spawn_file_actions_adddup2(&actions, stdout, 1)
        posix_spawn_file_actions_adddup2(&actions, stderr, 2)
        if let fd3 = launch.fd3 {
            if fd3 == 3 { posix_spawn_file_actions_addinherit_np(&actions, 3) }
            else { posix_spawn_file_actions_adddup2(&actions, fd3, 3) }
        }
        // Default signal handling (Operator ignores SIGPIPE; the helpers set their own) and no mask.
        var defaults = sigset_t()
        sigemptyset(&defaults)
        sigaddset(&defaults, SIGPIPE)
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        var mask = sigset_t()
        sigemptyset(&mask)
        posix_spawnattr_setsigmask(&attributes, &mask)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        let path = launch.executable.path
        let argv: [UnsafeMutablePointer<CChar>?] = ([path] + launch.arguments).map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = launch.environment.sorted { $0.key < $1.key }.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { argv.forEach { free($0) }; envp.forEach { free($0) } }
        return posix_spawn(&pid, path, &actions, &attributes, argv, envp)
    }

    /// A pipe whose ends are close-on-exec and at fd 10 or above.
    static func pipe() throws -> (read: Int32, write: Int32) {
        var fds: [Int32] = [0, 0]
        guard Darwin.pipe(&fds) == 0 else { throw HelperChannelError("Could not create a pipe (\(String(cString: strerror(errno)))).") }
        let read = fcntl(fds[0], F_DUPFD_CLOEXEC, 10)
        let write = fcntl(fds[1], F_DUPFD_CLOEXEC, 10)
        Darwin.close(fds[0]); Darwin.close(fds[1])
        guard read >= 0, write >= 0 else {
            if read >= 0 { Darwin.close(read) }
            if write >= 0 { Darwin.close(write) }
            throw HelperChannelError("Could not create a pipe (\(String(cString: strerror(errno)))).")
        }
        return (read, write)
    }

    private static func close(_ pipe: (read: Int32, write: Int32)) { Darwin.close(pipe.read); Darwin.close(pipe.write) }

    static func thread(_ name: String, _ body: @escaping @Sendable () -> Void) {
        let thread = Thread(block: body)
        thread.name = "operator helper \(name)"
        thread.start()
    }

    /// Reads until end of file or an error.
    static func readAll(_ fd: Int32, _ chunk: ([UInt8]) -> Void) {
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count > 0 { chunk(Array(buffer[0..<count])) }
            else if count < 0 && errno == EINTR { continue }
            else { return }
        }
    }

    /// Writes every byte; false on an error (a closed reader is EPIPE, never a signal).
    static func writeAll(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
        var offset = 0
        while offset < bytes.count {
            let written = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + offset, bytes.count - offset) }
            if written > 0 { offset += written }
            else if written < 0 && errno == EINTR { continue }
            else { return false }
        }
        return true
    }
}
