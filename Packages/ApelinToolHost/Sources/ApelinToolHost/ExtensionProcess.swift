import ApelinToolCore
import Darwin
import Foundation

/// Exported by libSystem on every supported iOS; marked unavailable in iOS SDK headers.
@_silgen_name("fork")
private func toolSpawnFork() -> pid_t
@_silgen_name("proc_pidinfo")
private func toolProcPIDInfo(_ pid: Int32, _ flavor: Int32, _ arg: UInt64, _ buf: UnsafeMutableRawPointer?, _ size: Int32) -> Int32
@_silgen_name("proc_pidpath")
private func toolProcPIDPath(_ pid: Int32, _ buf: UnsafeMutableRawPointer, _ size: UInt32) -> Int32

private func toolProcessPath(_ pid: pid_t) -> String? {
    var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
    let length = buffer.withUnsafeMutableBytes { toolProcPIDPath(pid, $0.baseAddress!, UInt32($0.count)) }
    return length > 0 ? String(cString: buffer) : nil
}

/// Kernel credentials from `proc_pidinfo(PROC_PIDTBSDINFO)` (`struct proc_bsdinfo` is 136 bytes; six ids from offset 20).
private struct ToolProcessCredentials {
    var uid, gid, realUID, realGID, savedUID, savedGID: uid_t

    init?(pid: pid_t) {
        errno = 0
        var buffer = [UInt8](repeating: 0, count: 136)
        guard buffer.withUnsafeMutableBytes({ toolProcPIDInfo(pid, 3, 0, $0.baseAddress, 136) }) == 136 else { return nil }
        func id(_ offset: Int) -> UInt32 {
            buffer.withUnsafeBytes { $0.load(fromByteOffset: offset, as: UInt32.self) }
        }
        uid = id(20); gid = id(24); realUID = id(28); realGID = id(32); savedUID = id(36); savedGID = id(40)
    }

    func matches(_ identity: ToolProcessIdentity) -> Bool {
        uid == identity.uid && realUID == identity.uid && savedUID == identity.uid
            && gid == identity.gid && realGID == identity.gid && savedGID == identity.gid
    }
}

public struct ToolProcessIdentity: Hashable, Sendable {
    public var uid: uid_t
    public var gid: gid_t

    public init(uid: uid_t, gid: gid_t) {
        self.uid = uid
        self.gid = gid
    }

    public static let mobile = ToolProcessIdentity(uid: 501, gid: 501)

    func isHeld(by pid: pid_t) -> Bool {
        ToolProcessCredentials(pid: pid)?.matches(self) == true
    }
}

private let toolStepFD: Int32 = 1
private let toolStepPgroup: Int32 = 2
private let toolStepDrop: Int32 = 3
private let toolStepExec: Int32 = 4

struct ExtensionProcess {
    let pid: pid_t
    let stdinWrite, stdoutRead, stderrRead, attachmentSocket: Int32

    enum Failure: Error, CustomStringConvertible {
        case system(String, Int32), refusedAsRoot, privilegesKept

        var description: String {
            switch self {
            case let .system(call, code): "\(call): \(String(cString: strerror(code)))"
            case .refusedAsRoot: "extensions run as mobile, never as root"
            case .privilegesKept: "the extension kept elevated privileges instead of running as its own user, so it was terminated"
            }
        }
    }

    static func spawn(executable: String, arguments: [String], environment: [String: String], allowRoot: Bool, runAs: ToolProcessIdentity?) throws -> ExtensionProcess {
        let dropTo = runAs.flatMap { $0.uid != 0 && geteuid() == 0 ? $0 : nil }
        guard allowRoot || dropTo != nil || geteuid() != 0 else { throw Failure.refusedAsRoot }

        var opened: [Int32] = []
        func openPipe() throws -> (read: Int32, write: Int32) {
            let fds = try ToolAttachmentChannel.makePipe()
            opened += [fds.read, fds.write]
            return fds
        }
        do {
            let input = try openPipe(), output = try openPipe(), errors = try openPipe()
            let sockets = try ToolAttachmentChannel.makePair()
            opened += [sockets.0, sockets.1]

            var env = environment
            env[ToolProtocol.attachmentEnvironmentKey] = String(ToolProtocol.attachmentDescriptor)
            env[ToolProtocol.protocolEnvironmentKey] = String(ToolProtocol.version)
            let argv = ([executable] + arguments).map { strdup($0) } + [nil]
            let envp = env.sorted { $0.key < $1.key }.map { strdup("\($0.key)=\($0.value)") } + [nil]
            defer { argv.forEach { free($0) }; envp.forEach { free($0) } }

            let pid: pid_t
            if let dropTo {
                pid = try forkAndDrop(
                    executable: executable, argv: argv, envp: envp,
                    stdinFD: input.read, stdoutFD: output.write, stderrFD: errors.write,
                    attachmentFD: sockets.1, dropTo: dropTo,
                )
            } else {
                var actions: posix_spawn_file_actions_t?
                posix_spawn_file_actions_init(&actions)
                defer { posix_spawn_file_actions_destroy(&actions) }
                posix_spawn_file_actions_adddup2(&actions, input.read, STDIN_FILENO)
                posix_spawn_file_actions_adddup2(&actions, output.write, STDOUT_FILENO)
                posix_spawn_file_actions_adddup2(&actions, errors.write, STDERR_FILENO)
                posix_spawn_file_actions_adddup2(&actions, sockets.1, ToolProtocol.attachmentDescriptor)

                var attributes: posix_spawnattr_t?
                posix_spawnattr_init(&attributes)
                defer { posix_spawnattr_destroy(&attributes) }
                var allSignals = sigset_t(), noSignals = sigset_t()
                sigfillset(&allSignals)
                sigemptyset(&noSignals)
                posix_spawnattr_setsigdefault(&attributes, &allSignals)
                posix_spawnattr_setsigmask(&attributes, &noSignals)
                posix_spawnattr_setpgroup(&attributes, 0)
                let flags = POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETPGROUP
                posix_spawnattr_setflags(&attributes, Int16(flags))

                var spawned: pid_t = 0
                let status = posix_spawn(&spawned, executable, &actions, &attributes, argv, envp)
                guard status == 0 else { throw Failure.system("posix_spawn \(executable)", status) }
                pid = spawned
            }

            [input.read, output.write, errors.write, sockets.1].forEach { close($0) }
            return ExtensionProcess(pid: pid, stdinWrite: input.write, stdoutRead: output.read, stderrRead: errors.read, attachmentSocket: sockets.0)
        } catch {
            opened.forEach { close($0) }
            throw error
        }
    }

    /// Drops privileges via `setgroups`/`setgid`/`setuid` between `fork` and `execve`, avoiding
    /// `posix_spawnattr_set_{uid,gid,groups}_np` which silently leave root credentials on iDroid.
    static func forkAndDrop(
        executable: String,
        argv: [UnsafeMutablePointer<CChar>?],
        envp: [UnsafeMutablePointer<CChar>?],
        stdinFD: Int32, stdoutFD: Int32, stderrFD: Int32,
        attachmentFD: Int32,
        attachmentTarget: Int32 = ToolProtocol.attachmentDescriptor,
        dropTo: ToolProcessIdentity?,
    ) throws -> pid_t {
        let maxTarget: Int32 = attachmentTarget > 2 ? attachmentTarget : 2
        var reportPipe: [Int32] = [-1, -1]
        guard pipe(&reportPipe) == 0 else { throw Failure.system("pipe", errno) }
        let reportRead = reportPipe[0]
        _ = fcntl(reportRead, F_SETFD, FD_CLOEXEC)
        let desiredReportFD = max(Int32(10), maxTarget + 1)
        var reportWrite = fcntl(reportPipe[1], F_DUPFD_CLOEXEC, desiredReportFD)
        if reportWrite < 0 {
            reportWrite = fcntl(reportPipe[1], F_DUPFD_CLOEXEC, maxTarget + 1)
        }
        if reportWrite < 0 || reportWrite <= maxTarget {
            let code = reportWrite < 0 ? errno : EMFILE
            if reportWrite >= 0 { close(reportWrite) }
            close(reportPipe[1]); close(reportRead)
            throw Failure.system("report pipe", code)
        }
        close(reportPipe[1])
        let childReportWrite = reportWrite

        let cPath = strdup(executable)
        let reportBuffer = UnsafeMutablePointer<Int32>.allocate(capacity: 2)
        let groupsBuffer = UnsafeMutablePointer<gid_t>.allocate(capacity: 64)
        defer { free(cPath); reportBuffer.deallocate(); groupsBuffer.deallocate() }
        guard let targetPath = cPath else {
            close(reportRead); close(childReportWrite)
            throw Failure.system("alloc", ENOMEM)
        }

        let ownPath = toolProcessPath(getpid())
        let openMax = getdtablesize()
        let hasIdentity = dropTo != nil
        let targetUID = dropTo?.uid ?? 0
        let targetGID = dropTo?.gid ?? 0

        let (pid, forkError) = try argv.withUnsafeBufferPointer { argvPtr in
            try envp.withUnsafeBufferPointer { envpPtr -> (pid_t, Int32) in
                guard let argvBase = argvPtr.baseAddress, let envpBase = envpPtr.baseAddress else {
                    close(reportRead); close(childReportWrite)
                    throw Failure.system("alloc", EINVAL)
                }
                let forked = toolSpawnFork()
                if forked == 0 {
                    runForkedExtensionChild(
                        executable: targetPath, argv: argvBase, envp: envpBase,
                        stdinFD: stdinFD, stdoutFD: stdoutFD, stderrFD: stderrFD,
                        attachmentFD: attachmentFD, attachmentTarget: attachmentTarget,
                        hasIdentity: hasIdentity, uid: targetUID, gid: targetGID,
                        reportRead: reportRead, reportWrite: childReportWrite,
                        reportBuffer: reportBuffer, groupsBuffer: groupsBuffer, openMax: openMax,
                    )
                }
                return (forked, forked < 0 ? errno : 0)
            }
        }
        close(childReportWrite)
        guard pid > 0 else {
            close(reportRead)
            throw Failure.system("fork", forkError)
        }

        var total = 0
        let wanted = MemoryLayout<Int32>.size * 2
        let softDeadline = DispatchTime.now().uptimeNanoseconds + 500_000_000
        let hardDeadline = DispatchTime.now().uptimeNanoseconds + 5_000_000_000
        while total < wanted {
            var pfd = pollfd(fd: reportRead, events: Int16(POLLIN | POLLHUP | POLLERR), revents: 0)
            let ready = poll(&pfd, 1, 10)
            if ready < 0 {
                if errno == EINTR { continue }
                break
            }
            if pfd.revents & Int16(POLLIN) != 0 {
                let n = read(reportRead, UnsafeMutableRawPointer(reportBuffer).advanced(by: total), wanted - total)
                if n > 0 { total += n; continue }
                if n < 0, errno == EINTR { continue }
                break
            }
            if pfd.revents & Int16(POLLHUP | POLLERR | POLLNVAL) != 0 {
                break
            }
            let now = DispatchTime.now().uptimeNanoseconds
            if total > 0 {
                if now >= hardDeadline { break }
                continue
            }
            var exited = siginfo_t()
            let hasExited = waitid(P_PID, id_t(pid), &exited, WEXITED | WNOHANG | WNOWAIT) == 0 && exited.si_pid == pid
            let imageChanged = ownPath.flatMap { own in toolProcessPath(pid).map { $0 != own } } ?? false
            let credentialsReady = dropTo.map { $0.isHeld(by: pid) } ?? true
            if hasExited || (imageChanged && credentialsReady) || (now >= softDeadline && credentialsReady) || now >= hardDeadline {
                var check = pollfd(fd: reportRead, events: Int16(POLLIN), revents: 0)
                if poll(&check, 1, 0) > 0, check.revents & Int16(POLLIN) != 0 { continue }
                break
            }
        }
        close(reportRead)

        if total == wanted {
            var ignored: Int32 = 0
            while waitpid(pid, &ignored, 0) < 0, errno == EINTR {}
            let step = reportBuffer[0], code = reportBuffer[1]
            if step == toolStepDrop {
                throw Failure.privilegesKept
            }
            let label = switch step {
            case toolStepFD: "setup descriptors"
            case toolStepPgroup: "setpgid"
            case toolStepExec: "execve \(executable)"
            default: "spawn"
            }
            throw Failure.system(label, code)
        }
        if total > 0 {
            kill(pid, SIGKILL)
            var ignored: Int32 = 0
            while waitpid(pid, &ignored, 0) < 0, errno == EINTR {}
            throw Failure.system("report pipe", EIO)
        }

        if let dropTo {
            errno = 0
            if let credentials = ToolProcessCredentials(pid: pid) {
                if !credentials.matches(dropTo) {
                    NSLog(
                        "ApelinToolHost: extension process %d kept elevated privileges (uid=%u gid=%u ruid=%u rgid=%u svuid=%u svgid=%u, expected %u:%u)",
                        pid, credentials.uid, credentials.gid, credentials.realUID, credentials.realGID,
                        credentials.savedUID, credentials.savedGID, dropTo.uid, dropTo.gid,
                    )
                    kill(pid, SIGKILL)
                    var ignored: Int32 = 0
                    while waitpid(pid, &ignored, 0) < 0, errno == EINTR {}
                    throw Failure.privilegesKept
                }
            } else {
                let queryError = errno
                var info = siginfo_t()
                let alreadyExited = waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) == 0 && info.si_pid == pid
                if !alreadyExited {
                    NSLog("ApelinToolHost: could not verify credentials for extension process %d (proc_pidinfo errno %d)", pid, queryError)
                    kill(pid, SIGKILL)
                    var ignored: Int32 = 0
                    while waitpid(pid, &ignored, 0) < 0, errno == EINTR {}
                    throw Failure.privilegesKept
                }
            }
        }
        return pid
    }
}

@inline(__always)
private func failForkedExtensionChild(_ step: Int32, _ code: Int32, reportWrite: Int32, reportBuffer: UnsafeMutablePointer<Int32>) -> Never {
    reportBuffer[0] = step
    reportBuffer[1] = code
    _ = Darwin.write(reportWrite, reportBuffer, MemoryLayout<Int32>.size * 2)
    _exit(step == toolStepExec ? 127 : 126)
}

@inline(__always)
private func relocateExtensionFD(
    _ fd: inout Int32, maxTarget: Int32, closeLimit: inout Int32,
    reportWrite: Int32, reportBuffer: UnsafeMutablePointer<Int32>,
) {
    if fd >= 0, fd <= maxTarget {
        let moved = fcntl(fd, F_DUPFD, maxTarget + 1)
        if moved < 0 { failForkedExtensionChild(toolStepFD, errno, reportWrite: reportWrite, reportBuffer: reportBuffer) }
        if moved >= closeLimit { closeLimit = moved + 1 }
        fd = moved
    }
}

/// Bare POSIX syscalls only on pre-allocated C buffers (async-signal-safe between `fork` and `execve`).
@inline(never)
private func runForkedExtensionChild(
    executable: UnsafePointer<CChar>,
    argv: UnsafePointer<UnsafeMutablePointer<CChar>?>,
    envp: UnsafePointer<UnsafeMutablePointer<CChar>?>,
    stdinFD: Int32, stdoutFD: Int32, stderrFD: Int32,
    attachmentFD: Int32, attachmentTarget: Int32,
    hasIdentity: Bool, uid: uid_t, gid: gid_t,
    reportRead: Int32, reportWrite: Int32,
    reportBuffer: UnsafeMutablePointer<Int32>,
    groupsBuffer: UnsafeMutablePointer<gid_t>,
    openMax: Int32,
) -> Never {
    close(reportRead)

    let maxTarget: Int32 = attachmentTarget > 2 ? attachmentTarget : 2
    var closeLimit: Int32 = openMax > 0 ? openMax : 256
    if maxTarget >= closeLimit { closeLimit = maxTarget + 1 }
    if stdinFD >= closeLimit { closeLimit = stdinFD + 1 }
    if stdoutFD >= closeLimit { closeLimit = stdoutFD + 1 }
    if stderrFD >= closeLimit { closeLimit = stderrFD + 1 }
    if attachmentFD >= closeLimit { closeLimit = attachmentFD + 1 }
    var inFD = stdinFD, outFD = stdoutFD, errFD = stderrFD, attFD = attachmentFD
    relocateExtensionFD(&inFD, maxTarget: maxTarget, closeLimit: &closeLimit, reportWrite: reportWrite, reportBuffer: reportBuffer)
    relocateExtensionFD(&outFD, maxTarget: maxTarget, closeLimit: &closeLimit, reportWrite: reportWrite, reportBuffer: reportBuffer)
    relocateExtensionFD(&errFD, maxTarget: maxTarget, closeLimit: &closeLimit, reportWrite: reportWrite, reportBuffer: reportBuffer)
    relocateExtensionFD(&attFD, maxTarget: maxTarget, closeLimit: &closeLimit, reportWrite: reportWrite, reportBuffer: reportBuffer)

    if dup2(inFD, STDIN_FILENO) < 0 || dup2(outFD, STDOUT_FILENO) < 0
        || dup2(errFD, STDERR_FILENO) < 0 || dup2(attFD, attachmentTarget) < 0
    {
        failForkedExtensionChild(toolStepFD, errno, reportWrite: reportWrite, reportBuffer: reportBuffer)
    }

    var fd: Int32 = 3
    while fd < closeLimit {
        if fd != reportWrite, fd != attachmentTarget {
            close(fd)
        }
        fd += 1
    }

    if setpgid(0, 0) != 0 {
        failForkedExtensionChild(toolStepPgroup, errno, reportWrite: reportWrite, reportBuffer: reportBuffer)
    }

    if hasIdentity {
        if uid == 0 || gid == 0 { failForkedExtensionChild(toolStepDrop, EINVAL, reportWrite: reportWrite, reportBuffer: reportBuffer) }
        groupsBuffer[0] = gid
        if setgroups(1, groupsBuffer) != 0 || setgid(gid) != 0 || setuid(uid) != 0 {
            failForkedExtensionChild(toolStepDrop, errno, reportWrite: reportWrite, reportBuffer: reportBuffer)
        }
        if getuid() != uid || geteuid() != uid || getgid() != gid || getegid() != gid
            || setuid(0) == 0 || setgid(0) == 0
        {
            failForkedExtensionChild(toolStepDrop, EPERM, reportWrite: reportWrite, reportBuffer: reportBuffer)
        }
        let groupCount = getgroups(64, groupsBuffer)
        if groupCount < 0 { failForkedExtensionChild(toolStepDrop, errno, reportWrite: reportWrite, reportBuffer: reportBuffer) }
        var index: Int32 = 0
        while index < groupCount {
            if groupsBuffer[Int(index)] != gid { failForkedExtensionChild(toolStepDrop, EPERM, reportWrite: reportWrite, reportBuffer: reportBuffer) }
            index += 1
        }
    }

    var sig: Int32 = 1
    while sig < NSIG {
        if sig != SIGKILL, sig != SIGSTOP {
            signal(sig, SIG_DFL)
        }
        sig += 1
    }
    var unblocked = sigset_t()
    sigemptyset(&unblocked)
    sigprocmask(SIG_SETMASK, &unblocked, nil)

    execve(executable, argv, envp)
    failForkedExtensionChild(toolStepExec, errno, reportWrite: reportWrite, reportBuffer: reportBuffer)
}

public enum ExtensionExit: Hashable, Sendable, CustomStringConvertible {
    case exited(Int32), signalled(Int32)

    init(waitStatus status: Int32) {
        let low = status & 0x7F
        self = low == 0 ? .exited((status >> 8) & 0xFF) : .signalled(low)
    }

    public var description: String {
        switch self {
        case let .exited(code): "exited with status \(code)"
        case let .signalled(signal): "killed by signal \(signal) (\(String(cString: strsignal(signal))))"
        }
    }
}
