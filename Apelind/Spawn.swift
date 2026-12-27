import ApelinCore
import ApelinProtocol
import Darwin
import Dispatch
import Foundation

/// Exported by libSystem on every supported iOS; marked unavailable in iOS SDK headers.
@_silgen_name("fork")
private func spawnFork() -> pid_t

@_silgen_name("posix_spawn_file_actions_addchdir_np")
private func spawnAddChdir(_ actions: UnsafeMutablePointer<posix_spawn_file_actions_t?>, _ path: UnsafePointer<CChar>) -> Int32

@_silgen_name("proc_pidinfo")
private func spawnProcPIDInfo(_ pid: Int32, _ flavor: Int32, _ argument: UInt64, _ buffer: UnsafeMutableRawPointer?, _ size: Int32) -> Int32

@_silgen_name("proc_pidpath")
private func spawnProcPIDPath(_ pid: Int32, _ buffer: UnsafeMutableRawPointer, _ size: UInt32) -> Int32

private func spawnProcessPath(_ pid: pid_t) -> String? {
    var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
    let length = buffer.withUnsafeMutableBytes { spawnProcPIDPath(pid, $0.baseAddress!, UInt32($0.count)) }
    return length > 0 ? String(cString: buffer) : nil
}

struct SpawnIdentity {
    var uid: uid_t
    var gid: gid_t
    static let mobile = SpawnIdentity(uid: uid_t(WorkerRole.mobileUID), gid: gid_t(WorkerRole.mobileGID))
}

/// Kernel credentials from `proc_pidinfo(PROC_PIDTBSDINFO)` (`struct proc_bsdinfo` is 136 bytes; six ids from offset 20).
struct ProcessCredentials {
    var uid, gid, realUID, realGID, savedUID, savedGID: uid_t

    init?(pid: pid_t) {
        let infoSize: Int32 = 136
        var buffer = [UInt8](repeating: 0, count: Int(infoSize))
        guard buffer.withUnsafeMutableBytes({ spawnProcPIDInfo(pid, 3, 0, $0.baseAddress, infoSize) }) == infoSize else { return nil }
        func id(_ offset: Int) -> UInt32 {
            buffer.withUnsafeBytes { $0.load(fromByteOffset: offset, as: UInt32.self) }
        }
        uid = id(20); gid = id(24); realUID = id(28); realGID = id(32); savedUID = id(36); savedGID = id(40)
    }

    func matches(_ identity: SpawnIdentity) -> Bool {
        [uid, realUID, savedUID].allSatisfy { $0 == identity.uid } && [gid, realGID, savedGID].allSatisfy { $0 == identity.gid }
    }
}

func verifyDropped(_ pid: pid_t, to identity: SpawnIdentity, allowExited: Bool = false) throws {
    errno = 0
    if let credentials = ProcessCredentials(pid: pid) {
        if credentials.matches(identity) {
            return
        }
        NSLog(
            "%@: process %d kept elevated privileges (uid=%u gid=%u ruid=%u rgid=%u svuid=%u svgid=%u, expected %u:%u)",
            String(cString: getprogname()), pid,
            credentials.uid, credentials.gid, credentials.realUID, credentials.realGID, credentials.savedUID, credentials.savedGID,
            identity.uid, identity.gid,
        )
    } else {
        let queryError = errno
        if allowExited {
            var info = siginfo_t()
            if waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) == 0, info.si_pid == pid {
                return
            }
        }
        NSLog(
            "%@: could not verify credentials for process %d (proc_pidinfo errno %d: %@)",
            String(cString: getprogname()), pid, queryError, String(cString: strerror(queryError)),
        )
    }
    kill(pid, SIGKILL)
    throw SpawnError.privilegesKept(pid)
}

enum SpawnError: Error, CustomStringConvertible {
    case untrustedExecutable(String)
    case failed
    case system(step: String, code: Int32)
    case privilegesKept(pid_t)

    var description: String {
        switch self {
        case let .untrustedExecutable(path): "\(path) is missing or its permissions have changed. Reinstall Apelin with your preferred package manager, then try again."
        case .failed: "Apelin could not start a background process. Try again."
        case let .system(step, code): "\(step): \(String(cString: strerror(code)))"
        case let .privilegesKept(pid): "Process \(pid) kept elevated privileges instead of running as its own user, so it was terminated."
        }
    }
}

struct SpawnRequest {
    var path: String
    var arguments: [String]
    var environment: [String]
    var workingDirectory: String?
    var stdinFD: Int32 = -1
    var stdoutFD: Int32 = -1
    var stderrFD: Int32 = -1
    var extraFD: (source: Int32, target: Int32)?
    var setProcessGroup = false
    var identity: SpawnIdentity?
    var allowExitedBeforeVerify = false
}

private let spawnStepFD: Int32 = 1
private let spawnStepPgroup: Int32 = 2
private let spawnStepDrop: Int32 = 3
private let spawnStepChdir: Int32 = 4
private let spawnStepExec: Int32 = 5

func spawnProcess(path: String, arguments: [String], environment: [String], channel: Int32, identity: SpawnIdentity?) throws -> pid_t {
    guard let canonical = CanonicalPath.resolve(path), isRootOwnedExecutable(canonical) else {
        throw SpawnError.untrustedExecutable(path)
    }
    do {
        // Pre-exec drop failures report over reportPipe before _exit, so a zombie after clean EOF
        // already dropped privileges and exec'd.
        return try spawnChild(SpawnRequest(
            path: canonical, arguments: arguments, environment: environment,
            extraFD: (channel, 3), identity: identity, allowExitedBeforeVerify: true,
        ))
    } catch let error as SpawnError {
        if case let .system(step, code) = error {
            NSLog("%@: %@: %@", String(cString: getprogname()), step, String(cString: strerror(code)))
            throw SpawnError.failed
        }
        throw error
    }
}

func spawnChild(_ request: SpawnRequest) throws -> pid_t {
    if request.identity == nil {
        return try posixSpawnChild(request)
    }
    return try forkAndExecChild(request)
}

private func posixSpawnChild(_ request: SpawnRequest) throws -> pid_t {
    var actions: posix_spawn_file_actions_t?
    var attributes: posix_spawnattr_t?
    posix_spawn_file_actions_init(&actions)
    posix_spawnattr_init(&attributes)
    defer { posix_spawn_file_actions_destroy(&actions); posix_spawnattr_destroy(&attributes) }

    func wire(_ source: Int32, to target: Int32) {
        if source >= 0 {
            posix_spawn_file_actions_adddup2(&actions, source, target)
        } else {
            posix_spawn_file_actions_addopen(&actions, target, "/dev/null", target == 0 ? O_RDONLY : O_WRONLY, 0)
        }
    }
    wire(request.stdinFD, to: 0)
    wire(request.stdoutFD, to: 1)
    wire(request.stderrFD, to: 2)
    if let extra = request.extraFD {
        posix_spawn_file_actions_adddup2(&actions, extra.source, extra.target)
    }
    if let directory = request.workingDirectory {
        let chdirStatus = spawnAddChdir(&actions, directory)
        guard chdirStatus == 0 else { throw SpawnError.system(step: "chdir \(directory)", code: chdirStatus) }
    }

    var everySignal = sigset_t()
    var noSignal = sigset_t()
    sigfillset(&everySignal)
    sigemptyset(&noSignal)
    posix_spawnattr_setsigdefault(&attributes, &everySignal)
    posix_spawnattr_setsigmask(&attributes, &noSignal)
    var flags = Int32(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK)
    if request.setProcessGroup {
        posix_spawnattr_setpgroup(&attributes, 0)
        flags |= Int32(POSIX_SPAWN_SETPGROUP)
    }
    posix_spawnattr_setflags(&attributes, Int16(flags))

    var pid: pid_t = 0
    let status = withCStrings(request.arguments) { argv in
        withCStrings(request.environment) { envp in posix_spawn(&pid, request.path, &actions, &attributes, argv, envp) }
    }
    guard status == 0 else { throw SpawnError.system(step: "posix_spawn \(request.path)", code: status) }
    return pid
}

/// Drops privileges via `setgroups`/`setgid`/`setuid` between `fork` and `execve`, avoiding
/// `posix_spawnattr_set_{uid,gid,groups}_np` which silently leave root credentials on iDroid.
func forkAndExecChild(_ request: SpawnRequest) throws -> pid_t {
    let stdinFD = request.stdinFD
    let stdoutFD = request.stdoutFD
    let stderrFD = request.stderrFD
    let extraSource = request.extraFD?.source ?? -1
    let extraTarget = request.extraFD?.target ?? -1
    let setProcessGroup = request.setProcessGroup
    let hasIdentity = request.identity != nil
    let targetUID = request.identity?.uid ?? 0
    let targetGID = request.identity?.gid ?? 0
    let maxTarget: Int32 = extraSource >= 0 && extraTarget > 2 ? extraTarget : 2

    var reportPipe: [Int32] = [-1, -1]
    guard pipe(&reportPipe) == 0 else { throw SpawnError.system(step: "pipe", code: errno) }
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
        throw SpawnError.system(step: "report pipe", code: code)
    }
    close(reportPipe[1])
    let childReportWrite = reportWrite

    let cPath = strdup(request.path)
    let cDir = request.workingDirectory.flatMap { strdup($0) }
    let cDevNull = strdup("/dev/null")
    let reportBuffer = UnsafeMutablePointer<Int32>.allocate(capacity: 2)
    let groupsBuffer = UnsafeMutablePointer<gid_t>.allocate(capacity: 64)
    defer {
        free(cPath); free(cDir); free(cDevNull)
        reportBuffer.deallocate(); groupsBuffer.deallocate()
    }
    guard let executable = cPath, let devNull = cDevNull,
          request.workingDirectory == nil || cDir != nil
    else {
        close(reportRead); close(childReportWrite)
        throw SpawnError.system(step: "alloc", code: ENOMEM)
    }

    let ownPath = spawnProcessPath(getpid())
    let openMax = getdtablesize()

    let (pid, forkError) = withCStrings(request.arguments) { argv in
        withCStrings(request.environment) { envp -> (pid_t, Int32) in
            let forked = spawnFork()
            if forked == 0 {
                runForkedChild(
                    executable: executable, argv: argv, envp: envp, workingDirectory: cDir, devNull: devNull,
                    stdinFD: stdinFD, stdoutFD: stdoutFD, stderrFD: stderrFD,
                    extraSourceFD: extraSource, extraTargetFD: extraTarget,
                    setProcessGroup: setProcessGroup,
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
        throw SpawnError.system(step: "fork", code: forkError)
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
        let imageChanged = ownPath.flatMap { own in spawnProcessPath(pid).map { $0 != own } } ?? false
        let credentialsReady = request.identity.map { ProcessCredentials(pid: pid)?.matches($0) == true } ?? true
        if hasExited || (imageChanged && credentialsReady) || (now >= softDeadline && credentialsReady) || now >= hardDeadline {
            var check = pollfd(fd: reportRead, events: Int16(POLLIN), revents: 0)
            if poll(&check, 1, 0) > 0, check.revents & Int16(POLLIN) != 0 { continue }
            break
        }
    }
    close(reportRead)

    if total == wanted {
        reapSynchronously(pid)
        let step = reportBuffer[0], code = reportBuffer[1]
        if step == spawnStepDrop {
            NSLog("%@: child %d failed to drop privileges (errno %d: %@)", String(cString: getprogname()), pid, code, String(cString: strerror(code)))
            throw SpawnError.privilegesKept(pid)
        }
        let label = switch step {
        case spawnStepFD: "setup descriptors"
        case spawnStepPgroup: "setpgid"
        case spawnStepChdir: "chdir \(request.workingDirectory ?? "")"
        case spawnStepExec: "execve \(request.path)"
        default: "spawn"
        }
        throw SpawnError.system(step: label, code: code)
    }
    if total > 0 {
        kill(pid, SIGKILL)
        reapSynchronously(pid)
        throw SpawnError.system(step: "report pipe", code: EIO)
    }

    if let identity = request.identity {
        do {
            try verifyDropped(pid, to: identity, allowExited: request.allowExitedBeforeVerify)
        } catch {
            reapSynchronously(pid)
            throw error
        }
    }
    return pid
}

@inline(__always)
private func failForkedChild(_ step: Int32, _ code: Int32, reportWrite: Int32, reportBuffer: UnsafeMutablePointer<Int32>) -> Never {
    reportBuffer[0] = step
    reportBuffer[1] = code
    _ = Darwin.write(reportWrite, reportBuffer, MemoryLayout<Int32>.size * 2)
    _exit(step == spawnStepExec ? 127 : 126)
}

@inline(__always)
private func relocateCollidingFD(
    _ fd: inout Int32, maxTarget: Int32, closeLimit: inout Int32,
    reportWrite: Int32, reportBuffer: UnsafeMutablePointer<Int32>,
) {
    if fd >= 0, fd <= maxTarget {
        let moved = fcntl(fd, F_DUPFD, maxTarget + 1)
        if moved < 0 { failForkedChild(spawnStepFD, errno, reportWrite: reportWrite, reportBuffer: reportBuffer) }
        if moved >= closeLimit { closeLimit = moved + 1 }
        fd = moved
    }
}

@inline(__always)
private func wireStandardFD(
    _ source: Int32, to target: Int32, openFlags: Int32, devNull: UnsafePointer<CChar>,
    reportWrite: Int32, reportBuffer: UnsafeMutablePointer<Int32>,
) {
    if source >= 0 {
        if dup2(source, target) < 0 { failForkedChild(spawnStepFD, errno, reportWrite: reportWrite, reportBuffer: reportBuffer) }
    } else {
        let nullFD = open(devNull, openFlags)
        if nullFD < 0 { failForkedChild(spawnStepFD, errno, reportWrite: reportWrite, reportBuffer: reportBuffer) }
        if nullFD != target {
            if dup2(nullFD, target) < 0 { failForkedChild(spawnStepFD, errno, reportWrite: reportWrite, reportBuffer: reportBuffer) }
            close(nullFD)
        }
    }
}

/// Bare POSIX syscalls only on pre-allocated C buffers (async-signal-safe between `fork` and `execve`).
@inline(never)
private func runForkedChild(
    executable: UnsafePointer<CChar>,
    argv: UnsafePointer<UnsafeMutablePointer<CChar>?>,
    envp: UnsafePointer<UnsafeMutablePointer<CChar>?>,
    workingDirectory: UnsafePointer<CChar>?,
    devNull: UnsafePointer<CChar>,
    stdinFD: Int32, stdoutFD: Int32, stderrFD: Int32,
    extraSourceFD: Int32, extraTargetFD: Int32,
    setProcessGroup: Bool,
    hasIdentity: Bool, uid: uid_t, gid: gid_t,
    reportRead: Int32, reportWrite: Int32,
    reportBuffer: UnsafeMutablePointer<Int32>,
    groupsBuffer: UnsafeMutablePointer<gid_t>,
    openMax: Int32,
) -> Never {
    close(reportRead)

    let maxTarget: Int32 = extraSourceFD >= 0 && extraTargetFD > 2 ? extraTargetFD : 2
    var closeLimit: Int32 = openMax > 0 ? openMax : 256
    if maxTarget >= closeLimit { closeLimit = maxTarget + 1 }
    if stdinFD >= closeLimit { closeLimit = stdinFD + 1 }
    if stdoutFD >= closeLimit { closeLimit = stdoutFD + 1 }
    if stderrFD >= closeLimit { closeLimit = stderrFD + 1 }
    if extraSourceFD >= closeLimit { closeLimit = extraSourceFD + 1 }
    var inFD = stdinFD, outFD = stdoutFD, errFD = stderrFD, extFD = extraSourceFD
    relocateCollidingFD(&inFD, maxTarget: maxTarget, closeLimit: &closeLimit, reportWrite: reportWrite, reportBuffer: reportBuffer)
    relocateCollidingFD(&outFD, maxTarget: maxTarget, closeLimit: &closeLimit, reportWrite: reportWrite, reportBuffer: reportBuffer)
    relocateCollidingFD(&errFD, maxTarget: maxTarget, closeLimit: &closeLimit, reportWrite: reportWrite, reportBuffer: reportBuffer)
    relocateCollidingFD(&extFD, maxTarget: maxTarget, closeLimit: &closeLimit, reportWrite: reportWrite, reportBuffer: reportBuffer)

    wireStandardFD(inFD, to: STDIN_FILENO, openFlags: O_RDONLY, devNull: devNull, reportWrite: reportWrite, reportBuffer: reportBuffer)
    wireStandardFD(outFD, to: STDOUT_FILENO, openFlags: O_WRONLY, devNull: devNull, reportWrite: reportWrite, reportBuffer: reportBuffer)
    wireStandardFD(errFD, to: STDERR_FILENO, openFlags: O_WRONLY, devNull: devNull, reportWrite: reportWrite, reportBuffer: reportBuffer)
    if extFD >= 0, dup2(extFD, extraTargetFD) < 0 {
        failForkedChild(spawnStepFD, errno, reportWrite: reportWrite, reportBuffer: reportBuffer)
    }

    var fd: Int32 = 3
    while fd < closeLimit {
        if fd != reportWrite && !(extFD >= 0 && fd == extraTargetFD) {
            close(fd)
        }
        fd += 1
    }

    if setProcessGroup, setpgid(0, 0) != 0 {
        failForkedChild(spawnStepPgroup, errno, reportWrite: reportWrite, reportBuffer: reportBuffer)
    }

    if hasIdentity {
        if uid == 0 || gid == 0 { failForkedChild(spawnStepDrop, EINVAL, reportWrite: reportWrite, reportBuffer: reportBuffer) }
        groupsBuffer[0] = gid
        if setgroups(1, groupsBuffer) != 0 || setgid(gid) != 0 || setuid(uid) != 0 {
            failForkedChild(spawnStepDrop, errno, reportWrite: reportWrite, reportBuffer: reportBuffer)
        }
        if getuid() != uid || geteuid() != uid || getgid() != gid || getegid() != gid
            || setuid(0) == 0 || setgid(0) == 0
        {
            failForkedChild(spawnStepDrop, EPERM, reportWrite: reportWrite, reportBuffer: reportBuffer)
        }
        let groupCount = getgroups(64, groupsBuffer)
        if groupCount < 0 { failForkedChild(spawnStepDrop, errno, reportWrite: reportWrite, reportBuffer: reportBuffer) }
        var index: Int32 = 0
        while index < groupCount {
            if groupsBuffer[Int(index)] != gid { failForkedChild(spawnStepDrop, EPERM, reportWrite: reportWrite, reportBuffer: reportBuffer) }
            index += 1
        }
    }

    if let dir = workingDirectory, chdir(dir) != 0 {
        failForkedChild(spawnStepChdir, errno, reportWrite: reportWrite, reportBuffer: reportBuffer)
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
    failForkedChild(spawnStepExec, errno, reportWrite: reportWrite, reportBuffer: reportBuffer)
}

private func reapSynchronously(_ pid: pid_t) {
    var status: Int32 = 0
    while waitpid(pid, &status, 0) < 0, errno == EINTR {}
}

func reapWhenExited(_ pid: pid_t, queue: DispatchQueue, _ exited: @escaping (Int32) -> Void) {
    let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
    var reaped = false
    let reap = {
        guard !reaped else { return }
        var status: Int32 = 0
        guard waitpid(pid, &status, WNOHANG) == pid else { return }
        reaped = true
        source.cancel()
        exited(status)
    }
    source.setEventHandler(handler: reap)
    source.activate()
    queue.async(execute: reap) // A child that exited before arming raises no event.
}

func isRootOwnedExecutable(_ path: String) -> Bool {
    var metadata = stat()
    guard stat(path, &metadata) == 0 else { return false }
    return metadata.st_uid == 0 && metadata.st_mode & S_IFMT == S_IFREG
        && metadata.st_mode & S_IXUSR != 0 && metadata.st_mode & (S_IWGRP | S_IWOTH) == 0
}

func withCStrings<T>(_ strings: [String], _ body: (UnsafePointer<UnsafeMutablePointer<CChar>?>) -> T) -> T {
    var pointers = strings.map { strdup($0) }
    pointers.append(nil)
    defer { pointers.forEach { free($0) } }
    return pointers.withUnsafeBufferPointer { body($0.baseAddress!) }
}
