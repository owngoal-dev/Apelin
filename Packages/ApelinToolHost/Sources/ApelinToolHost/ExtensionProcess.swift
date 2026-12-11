import ApelinToolCore
import Darwin
import Foundation

/// libSystem posix_spawn credential SPI: child identity is set in the kernel before exec.
@_silgen_name("posix_spawnattr_set_uid_np")
private func toolSpawnSetUID(_ attr: UnsafeMutablePointer<posix_spawnattr_t?>, _ uid: uid_t) -> Int32
@_silgen_name("posix_spawnattr_set_gid_np")
private func toolSpawnSetGID(_ attr: UnsafeMutablePointer<posix_spawnattr_t?>, _ gid: gid_t) -> Int32
@_silgen_name("posix_spawnattr_set_groups_np")
private func toolSpawnSetGroups(_ attr: UnsafeMutablePointer<posix_spawnattr_t?>, _ count: Int32, _ groups: UnsafeMutablePointer<gid_t>, _ membershipUID: uid_t) -> Int32
@_silgen_name("proc_pidinfo")
private func toolProcPIDInfo(_ pid: Int32, _ flavor: Int32, _ arg: UInt64, _ buf: UnsafeMutableRawPointer?, _ size: Int32) -> Int32

public struct ToolProcessIdentity: Hashable, Sendable {
    public var uid: uid_t
    public var gid: gid_t

    public init(uid: uid_t, gid: gid_t) {
        self.uid = uid
        self.gid = gid
    }

    public static let mobile = ToolProcessIdentity(uid: 501, gid: 501)

    /// Verifies effective, real, and saved uid/gid in `struct proc_bsdinfo` (ids at offset 20).
    func isHeld(by pid: pid_t) -> Bool {
        var buffer = [UInt8](repeating: 0, count: 136)
        guard buffer.withUnsafeMutableBytes({ toolProcPIDInfo(pid, 3, 0, $0.baseAddress, 136) }) == 136 else { return false }
        let ids = (0 ..< 6).map { index in buffer.withUnsafeBytes { $0.load(fromByteOffset: 20 + index * 4, as: UInt32.self) } }
        return ids[0] == uid && ids[2] == uid && ids[4] == uid && ids[1] == gid && ids[3] == gid && ids[5] == gid
    }
}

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
            if let dropTo {
                var groups = [dropTo.gid]
                guard toolSpawnSetGroups(&attributes, 1, &groups, dropTo.uid) == 0 else { throw Failure.system("set groups", errno) }
                guard toolSpawnSetGID(&attributes, dropTo.gid) == 0 else { throw Failure.system("set gid", errno) }
                guard toolSpawnSetUID(&attributes, dropTo.uid) == 0 else { throw Failure.system("set uid", errno) }
            }

            var env = environment
            env[ToolProtocol.attachmentEnvironmentKey] = String(ToolProtocol.attachmentDescriptor)
            env[ToolProtocol.protocolEnvironmentKey] = String(ToolProtocol.version)
            let argv = ([executable] + arguments).map { strdup($0) } + [nil]
            let envp = env.sorted { $0.key < $1.key }.map { strdup("\($0.key)=\($0.value)") } + [nil]
            defer { argv.forEach { free($0) }; envp.forEach { free($0) } }

            var pid: pid_t = 0
            let status = posix_spawn(&pid, executable, &actions, &attributes, argv, envp)
            guard status == 0 else { throw Failure.system("posix_spawn \(executable)", status) }
            if let dropTo, !dropTo.isHeld(by: pid) {
                kill(pid, SIGKILL)
                var ignored: Int32 = 0
                waitpid(pid, &ignored, 0)
                throw Failure.privilegesKept
            }

            [input.read, output.write, errors.write, sockets.1].forEach { close($0) }
            return ExtensionProcess(pid: pid, stdinWrite: input.write, stdoutRead: output.read, stderrRead: errors.read, attachmentSocket: sockets.0)
        } catch {
            opened.forEach { close($0) }
            throw error
        }
    }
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
