import Darwin
import Dispatch
import Foundation

/// `forkpty` performs setsid + controlling terminal setup that posix_spawn cannot express.
@_silgen_name("forkpty")
private func terminalForkPTY(
    _ master: UnsafeMutablePointer<Int32>, _ name: UnsafeMutablePointer<CChar>?,
    _ termios: UnsafeMutableRawPointer?, _ winsize: UnsafeMutablePointer<winsize>?,
) -> pid_t

@_silgen_name("proc_pidpath")
private func terminalProcPIDPath(_ pid: Int32, _ buffer: UnsafeMutableRawPointer, _ size: UInt32) -> Int32

private func terminalProcessPath(_ pid: pid_t) -> String? {
    var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
    let length = buffer.withUnsafeMutableBytes { terminalProcPIDPath(pid, $0.baseAddress!, UInt32($0.count)) }
    return length > 0 ? String(cString: buffer) : nil
}

/// Pseudo-terminal shell dropped to mobile via bare syscalls post-fork and verified via `ProcessCredentials`.
final class TerminalSession: @unchecked Sendable {
    struct Launch {
        var shell: String
        var arguments: [String]
        var environment: [String: String]
        var identity: SpawnIdentity?
        var workingDirectory: String
        var fallbackDirectory: String
        var columns: UInt16
        var rows: UInt16
    }

    enum Failure: Error, CustomStringConvertible {
        case system(String, Int32)
        case child(step: Int32, code: Int32)

        var description: String {
            switch self {
            case let .system(call, code): "\(call): \(String(cString: strerror(code)))"
            case let .child(step, code):
                "\(step == TerminalSession.stepExec ? "starting the shell" : step == TerminalSession.stepTTY ? "handing the terminal to mobile" : "dropping to mobile"): \(String(cString: strerror(code)))"
            }
        }
    }

    static let stepTTY: Int32 = 1
    static let stepDrop: Int32 = 2
    static let stepExec: Int32 = 3
    static let deliveryBytes = 16 * 1024
    private static let reapAttempts = 25

    let pid: pid_t
    let master: Int32
    private let queue: DispatchQueue
    private var readSource: DispatchSourceRead?
    private var exitSource: DispatchSourceProcess?
    private var peers: [Int32: DispatchSourceRead] = [:]
    private var onOutput: ((Data) -> Void)?
    @objc private dynamic var onExit: ((Int32) -> Void)?
    @objc private dynamic var alive = true

    private init(pid: pid_t, master: Int32, queue: DispatchQueue) {
        self.pid = pid
        self.master = master
        self.queue = queue
    }

    static func spawn(_ launch: Launch, queue: DispatchQueue) throws -> TerminalSession {
        let executable = strdup(launch.shell), directory = strdup(launch.workingDirectory), fallback = strdup(launch.fallbackDirectory)
        defer { free(executable); free(directory); free(fallback) }
        var size = winsize(ws_row: launch.rows, ws_col: launch.columns, ws_xpixel: 0, ws_ypixel: 0)
        var groups: [gid_t] = launch.identity.map { [$0.gid] } ?? []
        let identity = launch.identity

        var reportPipe: [Int32] = [-1, -1]
        guard pipe(&reportPipe) == 0 else { throw Failure.system("pipe", errno) }
        let (reportRead, reportWrite) = (reportPipe[0], reportPipe[1])
        _ = fcntl(reportWrite, F_SETFD, FD_CLOEXEC)
        let report = UnsafeMutablePointer<Int32>.allocate(capacity: 2)
        defer { report.deallocate() }

        let ownPath = terminalProcessPath(getpid())
        var master: Int32 = -1
        let pid = withCStrings([launch.shell] + launch.arguments) { argv in
            withCStrings(launch.environment.map { "\($0.key)=\($0.value)" }.sorted()) { envp -> pid_t in
                let forked = terminalForkPTY(&master, nil, nil, &size)
                if forked == 0 {
                    // Child: bare syscalls only on memory allocated before fork.
                    close(reportRead)
                    var fd: Int32 = 3
                    let table = getdtablesize()
                    while fd < table {
                        if fd != reportWrite {
                            close(fd)
                        }; fd += 1
                    }
                    func fail(_ step: Int32) -> Never {
                        report[0] = step; report[1] = errno
                        _ = Darwin.write(reportWrite, report, MemoryLayout<Int32>.size * 2)
                        _exit(step == stepExec ? 127 : 126)
                    }
                    if let identity {
                        if fchown(STDIN_FILENO, identity.uid, identity.gid) != 0 {
                            fail(stepTTY)
                        }
                        _ = fchmod(STDIN_FILENO, 0o620)
                        if setgroups(1, &groups) != 0 || setgid(identity.gid) != 0 || setuid(identity.uid) != 0
                            || getuid() != identity.uid || geteuid() != identity.uid || getgid() != identity.gid || getegid() != identity.gid
                            || setuid(0) == 0
                        {
                            fail(stepDrop)
                        }
                    }
                    if chdir(directory) != 0 {
                        _ = chdir(fallback)
                    }
                    signal(SIGPIPE, SIG_DFL)
                    var unblocked = sigset_t()
                    sigemptyset(&unblocked)
                    sigprocmask(SIG_SETMASK, &unblocked, nil)
                    execve(executable, argv, envp)
                    fail(stepExec)
                }
                return forked
            }
        }
        close(reportWrite)
        guard pid > 0, master >= 0 else { close(reportRead); throw Failure.system("forkpty", errno) }

        var total = 0
        let wanted = MemoryLayout<Int32>.size * 2
        let deadline = DispatchTime.now().uptimeNanoseconds + 500_000_000
        while total < wanted {
            var fds = [
                pollfd(fd: reportRead, events: Int16(POLLIN | POLLHUP | POLLERR), revents: 0),
                pollfd(fd: master, events: Int16(POLLIN), revents: 0),
            ]
            let ready = poll(&fds, nfds_t(fds.count), 20)
            if ready < 0 {
                if errno == EINTR {
                    continue
                }
                break
            }
            if fds[0].revents & Int16(POLLIN) != 0 {
                let n = read(reportRead, UnsafeMutableRawPointer(report).advanced(by: total), wanted - total)
                if n > 0 {
                    total += n; continue
                }
                if n < 0, errno == EINTR {
                    continue
                }
                break
            }
            if fds[0].revents & Int16(POLLHUP | POLLERR | POLLNVAL) != 0 {
                break
            }
            guard total == 0 else { continue }
            let masterReadable = fds[1].revents & Int16(POLLIN) != 0
            let imageChanged = ownPath.flatMap { own in terminalProcessPath(pid).map { $0 != own } } ?? false
            let timedOut: Bool = if DispatchTime.now().uptimeNanoseconds >= deadline {
                { var status: Int32 = 0; return waitpid(pid, &status, WNOHANG) == 0 }()
            } else {
                false
            }
            if masterReadable || imageChanged || timedOut {
                var check = pollfd(fd: reportRead, events: Int16(POLLIN), revents: 0)
                if poll(&check, 1, 0) > 0, check.revents & Int16(POLLIN) != 0 { continue }
                break
            }
        }
        close(reportRead)
        if total == wanted {
            var status: Int32 = 0; waitpid(pid, &status, 0); close(master)
            throw Failure.child(step: report[0], code: report[1])
        }
        if let identity {
            do { try verifyDropped(pid, to: identity) }
            catch { var status: Int32 = 0; waitpid(pid, &status, 0); close(master); throw error }
        }
        _ = fcntl(master, F_SETFD, FD_CLOEXEC)
        _ = fcntl(master, F_SETFL, fcntl(master, F_GETFL, 0) | O_NONBLOCK)
        return TerminalSession(pid: pid, master: master, queue: queue)
    }

    func start(onOutput: @escaping (Data) -> Void, onExit: @escaping (Int32) -> Void) {
        queue.async { [self] in
            self.onOutput = onOutput
            self.onExit = onExit
            let source = DispatchSource.makeReadSource(fileDescriptor: master, queue: queue)
            source.setEventHandler { [weak self] in self?.drain() }
            readSource = source
            source.activate()
            let exit = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
            exit.setEventHandler { [weak self] in self?.pollReap(attempt: 0) }
            exitSource = exit
            exit.activate()
            pollReap(attempt: Self.reapAttempts)
        }
    }

    func write(_ data: Data) {
        queue.async { [self] in writeAll(data) }
    }

    @objc dynamic func resize(columns: UInt16, rows: UInt16) {
        queue.async { [self] in
            guard alive else { return }
            var size = winsize(ws_row: rows, ws_col: columns, ws_xpixel: 0, ws_ypixel: 0)
            _ = ioctl(master, TIOCSWINSZ, &size)
        }
    }

    func attachPeer() throws -> Int32 {
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw Failure.system("socketpair", errno) }
        pair.forEach { _ = fcntl($0, F_SETFD, FD_CLOEXEC) }
        var on: Int32 = 1
        setsockopt(pair[0], SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(pair[0], F_SETFL, fcntl(pair[0], F_GETFL, 0) | O_NONBLOCK)
        let local = pair[0]
        queue.async { [self] in
            let source = DispatchSource.makeReadSource(fileDescriptor: local, queue: queue)
            source.setEventHandler { [weak self] in self?.readPeer(local) }
            source.setCancelHandler { close(local) }
            peers[local] = source
            source.activate()
        }
        return pair[1]
    }

    @objc dynamic func terminate(grace: TimeInterval = 2) {
        queue.async { [self] in
            guard alive else { return }
            kill(-pid, SIGHUP); kill(pid, SIGHUP)
            queue.asyncAfter(deadline: .now() + grace) {
                [self] in if alive {
                    kill(-pid, SIGKILL); kill(pid, SIGKILL)
                }
            }
        }
    }

    @objc private dynamic func drain() {
        var chunk = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while chunk.count < Self.deliveryBytes {
            let n = buffer.withUnsafeMutableBytes { read(master, $0.baseAddress, $0.count) }
            if n > 0 {
                chunk.append(contentsOf: buffer[0 ..< n]); continue
            }
            if n < 0, errno == EINTR {
                continue
            }
            if n == 0 || (n < 0 && errno != EAGAIN) {
                readSource?.cancel(); readSource = nil
            }
            break
        }
        guard !chunk.isEmpty else { return }
        onOutput?(chunk)
        for peer in peers.keys {
            chunk.withUnsafeBytes { bytes in
                var sent = 0
                while sent < bytes.count {
                    let n = send(peer, bytes.baseAddress!.advanced(by: sent), bytes.count - sent, 0)
                    if n > 0 {
                        sent += n; continue
                    }
                    if n < 0, errno == EINTR {
                        continue
                    }
                    break
                }
            }
        }
    }

    @objc private dynamic func readPeer(_ peer: Int32) {
        var buffer = [UInt8](repeating: 0, count: 4096)
        let n = buffer.withUnsafeMutableBytes { recv(peer, $0.baseAddress, $0.count, 0) }
        if n > 0 {
            writeAll(Data(buffer[0 ..< n]))
        } else if n == 0 || (errno != EAGAIN && errno != EINTR) {
            peers.removeValue(forKey: peer)?.cancel()
        }
    }

    private func writeAll(_ data: Data) {
        guard alive else { return }
        data.withUnsafeBytes { bytes in
            var written = 0, spins = 0
            while written < bytes.count {
                let n = Darwin.write(master, bytes.baseAddress!.advanced(by: written), bytes.count - written)
                if n > 0 {
                    written += n; continue
                }
                if n < 0, errno == EINTR {
                    continue
                }
                if n < 0, errno == EAGAIN, spins < 200 {
                    spins += 1; usleep(5000); continue
                }
                break
            }
        }
    }

    @objc private dynamic func pollReap(attempt: Int) {
        guard alive else { return }
        var status: Int32 = 0
        let result = waitpid(pid, &status, WNOHANG)
        if result == pid {
            alive = false
            drain()
            readSource?.cancel(); readSource = nil
            exitSource?.cancel(); exitSource = nil
            peers.values.forEach { $0.cancel() }; peers.removeAll()
            close(master)
            onExit?(status); onExit = nil; onOutput = nil
            return
        }
        guard result == 0, attempt < Self.reapAttempts else { return }
        queue.asyncAfter(deadline: .now() + 0.2) { [weak self] in self?.pollReap(attempt: attempt + 1) }
    }
}
