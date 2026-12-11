import ApelinProtocol
import Darwin
import Foundation

/// Present in libSystem on every supported iOS but marked unavailable in the SDK header, so declared by symbol.
@_silgen_name("posix_spawn_file_actions_addchdir_np")
private func spawnAddChdir(_ actions: UnsafeMutablePointer<posix_spawn_file_actions_t?>, _ path: UnsafePointer<CChar>) -> Int32

struct ToolInvocation: Sendable, Equatable {
    var executable: String
    var arguments: [String]
    var workingDirectory: String
    var environment: [String: String]

    /// Display-only argv line with minimal single-quoting; never parsed back.
    var displayLine: String {
        ([executable] + arguments).map { word in
            word.isEmpty || word.contains(where: { " \"'\\$`".contains($0) }) ? "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'" : word
        }.joined(separator: " ")
    }
}

struct ToolResult: Sendable, Equatable {
    var status: Int32
    var output: String
}

/// Stops tools of one build: every child runs in its own process group; `cancel()` sends SIGTERM then SIGKILL after 2s.
final class BuildCancellation: @unchecked Sendable {
    private let lock = PthreadLock()
    @objc private dynamic var cancelled = false
    @objc private dynamic var timedOut = false
    @objc private dynamic var groups: Set<pid_t> = []

    @objc dynamic var isCancelled: Bool {
        lock.withLock { cancelled }
    }

    @objc dynamic func checkCancelled() throws {
        guard !isCancelled else { throw BuildCancelled() }
    }

    @objc private dynamic func signalRunning(_ signal: Int32) {
        lock.withLock { cancelled = true; return groups }.forEach { killpg($0, signal) }
    }

    @objc dynamic func cancel() {
        signalRunning(SIGTERM)
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [self] in
            lock.withLock { groups }.forEach { killpg($0, SIGKILL) }
        }
    }

    /// Immediate SIGKILL for worker teardown so no stray tool writes into a resumed build's folder.
    @objc dynamic func kill() {
        signalRunning(SIGKILL)
    }

    @objc dynamic func register(_ pid: pid_t) -> Bool {
        lock.withLock {
            guard !cancelled else { return false }
            groups.insert(pid)
            return true
        }
    }

    @objc dynamic func unregister(_ pid: pid_t) {
        lock.withLock { _ = groups.remove(pid) }
    }

    func withTimeout<T>(_ seconds: TimeInterval, failure: Error, body: () throws -> T) throws -> T {
        let deadline = DispatchWorkItem { [self] in
            lock.withLock { timedOut = true }
            cancel()
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: deadline)
        defer { deadline.cancel() }
        do {
            let result = try body()
            guard !lock.withLock({ timedOut }) else { throw failure }
            try checkCancelled()
            return result
        } catch is BuildCancelled where lock.withLock({ timedOut }) {
            throw failure
        }
    }
}

struct BuildCancelled: Error, CustomStringConvertible, Sendable {
    var description: String {
        "the build was cancelled"
    }
}

/// Runs one argv invocation via `posix_spawn` with `/dev/null` stdin, merged stdout/stderr pipe,
/// `POSIX_SPAWN_CLOEXEC_DEFAULT`, and its own process group.
enum ToolRunner {
    static func run(_ invocation: ToolInvocation, cancellation: BuildCancellation, onLine: ((String) -> Void)? = nil) throws -> ToolResult {
        try cancellation.checkCancelled()
        var pipe: [Int32] = [0, 0]
        guard Darwin.pipe(&pipe) == 0 else { throw POSIXError(.EMFILE) }
        let (readEnd, writeEnd) = (pipe[0], pipe[1])
        _ = fcntl(readEnd, F_SETFD, FD_CLOEXEC)

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, writeEnd, 1)
        posix_spawn_file_actions_adddup2(&actions, writeEnd, 2)
        guard spawnAddChdir(&actions, invocation.workingDirectory) == 0 else {
            close(readEnd); close(writeEnd)
            throw BuildFailure("cannot set the working directory of \(invocation.executable)")
        }

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        posix_spawnattr_setpgroup(&attributes, 0)
        var defaults = sigset_t(); sigfillset(&defaults); posix_spawnattr_setsigdefault(&attributes, &defaults)
        var empty = sigset_t(); sigemptyset(&empty); posix_spawnattr_setsigmask(&attributes, &empty)

        let argv = [invocation.executable] + invocation.arguments
        let environment = invocation.environment.map { "\($0.key)=\($0.value)" }.sorted()
        var pid: pid_t = 0
        let status = withCStrings(argv) { argvPtr in withCStrings(environment) { posix_spawn(&pid, invocation.executable, &actions, &attributes, argvPtr, $0) } }
        close(writeEnd)
        guard status == 0 else {
            close(readEnd)
            throw BuildFailure("could not start \(invocation.executable): \(String(cString: strerror(status)))")
        }
        guard cancellation.register(pid) else {
            killpg(pid, SIGKILL); close(readEnd)
            var ignored: Int32 = 0
            waitpid(pid, &ignored, 0)
            throw BuildCancelled()
        }
        defer { cancellation.unregister(pid) }

        var collected = Data(), pending = Data(), buffer = [UInt8](repeating: 0, count: 16384)
        while true {
            let count = read(readEnd, &buffer, buffer.count)
            guard count >= 0 || errno != EINTR else { continue }
            guard count > 0 else { break }
            collected.append(buffer, count: count)
            if let onLine {
                pending.append(buffer, count: count)
                while let newline = pending.firstIndex(of: 0x0A) {
                    onLine(String(decoding: pending[pending.startIndex ..< newline], as: UTF8.self))
                    pending.removeSubrange(pending.startIndex ... newline)
                }
            }
        }
        if let onLine, !pending.isEmpty {
            onLine(String(decoding: pending, as: UTF8.self))
        }
        close(readEnd)
        var waitStatus: Int32 = 0
        while waitpid(pid, &waitStatus, 0) < 0, errno == EINTR {}
        try cancellation.checkCancelled()
        let exitCode: Int32 = waitStatus & 0x7F == 0 ? (waitStatus >> 8) & 0xFF : 128 + (waitStatus & 0x7F)
        return ToolResult(status: exitCode, output: String(decoding: collected, as: UTF8.self))
    }

    private static func withCStrings<R>(_ strings: [String], _ body: (UnsafePointer<UnsafeMutablePointer<CChar>?>) -> R) -> R {
        let pointers = strings.map { strdup($0) } + [nil]
        defer { pointers.forEach { free($0) } }
        return pointers.withUnsafeBufferPointer { body($0.baseAddress!) }
    }
}
