import ApelinCore
import ApelinProtocol
import Darwin
import Foundation

/// Exported by libSystem on every supported iOS; marked unavailable in iOS SDK headers.
@_silgen_name("posix_spawn_file_actions_addchdir_np")
private func spawnAddChdir(_ actions: UnsafeMutablePointer<posix_spawn_file_actions_t?>, _ path: UnsafePointer<CChar>) -> Int32

/// `agentRunCode` (`shell_run`): runs in the session's project as mobile (or root when authorized), bounded by timeout and output cap.
enum AgentRunCode {
    enum Identity: Equatable { case mobile(preset: Preset?); case root }

    private static let outputCap = 256 * 1024
    private static let drainSeconds = 2
    private static let maximumSourceBytes = 256 * 1024
    private static let maximumArguments = 1024
    private static let timeoutRange = 1 ... 1800
    private static let interpreters: [(name: String, flag: String)] = [("sh", "-c"), ("bash", "-c"), ("zsh", "-c"), ("python3", "-c"), ("perl", "-e")]
    private static let running = RunningGroups()

    static func stop(session: String) {
        running.stop(session: session)
    }

    static func stopCount(session: String) -> Int {
        running.stopCount(session: session)
    }

    static func stopAll() {
        running.stopAll()
    }

    static func findExecutable(_ name: String, in searchPath: [String]) -> String? {
        guard !name.isEmpty, !name.contains("/"), name != ".", name != ".." else { return nil }
        return searchPath.lazy.compactMap { executableFile($0 + "/" + name) }.first
    }

    private static func executableFile(_ path: String) -> String? {
        guard let real = CanonicalPath.resolve(path) else { return nil }
        var m = stat()
        return stat(real, &m) == 0 && m.st_mode & S_IFMT == S_IFREG && m.st_mode & 0o111 != 0 ? real : nil
    }

    static func searchPath(for identity: Identity, environment: [String], installRoot: String) -> [String] {
        // Presets and root runs look only in bootstrap/system paths, never in a mobile-registered toolchain.
        guard identity == .mobile(preset: nil), let path = environment.first(where: { $0.hasPrefix("PATH=") }) else {
            return DevelopmentEnvironment.searchPath(installRoot: installRoot)
        }
        return path.dropFirst("PATH=".count).split(separator: ":").map(String.init)
    }

    static func invocation(_ spec: RunCodeSpec, as identity: Identity, environment: [String], installRoot: String, directory: String) throws -> (executable: String, argv: [String]) {
        let searched = searchPath(for: identity, environment: environment, installRoot: installRoot)
        let lookedIn = switch identity {
        case .mobile(preset: nil): "on shell_run's PATH (the prepared toolchain's tools, when one is installed, then the bootstrap's bin directories)"
        case .mobile: "in the bootstrap's bin directories, where a preset looks"
        case .root: "in the bootstrap's bin directories, where a run as root looks"
        }
        switch spec {
        case let .argv(argv):
            guard let name = argv.first, !name.isEmpty else { throw ApelinError(.badRequest, "shell_run needs an executable") }
            guard argv.allSatisfy({ !CanonicalPath.containsNUL($0) }), argv.count <= maximumArguments else {
                throw ApelinError(.badRequest, "shell_run takes at most \(maximumArguments) arguments, and none may contain a NUL byte")
            }
            // Keep argv[0] verbatim: symlinked tools like clang++/swiftc dispatch on argv[0].
            if name.contains("/") {
                guard let path = executableFile(name.hasPrefix("/") ? name : directory + "/" + name) else {
                    throw ApelinError(.notFound, "\(name) is not an executable file")
                }
                return (path, argv)
            }
            guard let path = findExecutable(name, in: searched) else {
                throw ApelinError(.notFound, "\(name) is not \(lookedIn): give the executable's path, or run a shell builtin with bash -c")
            }
            return (path, argv)
        case let .script(interpreter, source):
            guard let flag = interpreters.first(where: { $0.name == interpreter })?.flag else {
                throw ApelinError(.badRequest, "\(interpreter) is not one of \(interpreters.map(\.name).joined(separator: ", "))")
            }
            guard !CanonicalPath.containsNUL(source), source.utf8.count <= maximumSourceBytes else {
                throw ApelinError(.badRequest, "the script must not contain a NUL byte or be larger than \(maximumSourceBytes / 1024) KiB")
            }
            guard let path = findExecutable(interpreter, in: searched) else { throw ApelinError(.notFound, "\(interpreter) is not \(lookedIn)") }
            return (path, [path, flag, source])
        }
    }

    static func workingDirectory(_ relative: String, project: String) throws -> String {
        let relative = relative.isEmpty ? "." : relative
        guard relative == "." || CanonicalPath.isPlainRelative(relative),
              let path = CanonicalPath.resolve(project + "/" + relative),
              CanonicalPath.isCanonical(path, inside: project)
        else { throw ApelinError(.denied, "the working directory must stay inside the project") }
        var m = stat()
        guard stat(path, &m) == 0, m.st_mode & S_IFMT == S_IFDIR else {
            throw ApelinError(.notFound, "\(relative) is not a directory in the project")
        }
        return path
    }

    static func run(_ request: AgentRunCodeRequest, as identity: Identity, project: ResolvedProject, installRoot: String, home: String, stopsSeen: Int) async throws -> AgentRunCodeResponse {
        guard timeoutRange.contains(request.timeoutSeconds) else {
            throw ApelinError(.badRequest, "timeoutSeconds must be \(timeoutRange.lowerBound)–\(timeoutRange.upperBound)")
        }
        let preset: Preset? = if case let .mobile(preset) = identity {
            preset
        } else {
            nil
        }
        let asRoot = identity == .root
        let directory = try workingDirectory(request.workingDirectory, project: project.path)
        let env = environment(preset: preset, project: project, installRoot: installRoot, home: home, asRoot: asRoot)
        let cmd = try invocation(preset.map { .argv($0.argv) } ?? request.spec, as: identity, environment: env, installRoot: installRoot, directory: directory)
        let (timeout, session) = (request.timeoutSeconds, request.sessionID)
        return try await offThePool {
            try execute(cmd.executable, argv: cmd.argv, environment: env, directory: directory, timeoutSeconds: timeout, asMobile: !asRoot, session: session, stopsSeen: stopsSeen)
        }
    }

    static var rootHome: String {
        getpwuid(0).flatMap { $0.pointee.pw_dir.map { String(cString: $0) } } ?? "/var/root"
    }

    static func environment(preset: Preset?, project: ResolvedProject, installRoot: String, home: String, asRoot: Bool = false) -> [String] {
        let base = DevelopmentEnvironment.searchPath(installRoot: installRoot)
        let common = [
            "HOME=\(asRoot ? rootHome : home)", "LANG=en_US.UTF-8", "TERM=dumb",
            "TMPDIR=\(bootstrapPath("/var/tmp", installRoot: installRoot))", "APELIN_PROJECT_ROOT=\(project.path)",
        ]
        if let preset {
            return preset.environment + ["PATH=\(base.joined(separator: ":"))"] + common
        }
        return common + DevelopmentEnvironment.prepared(home: home, projectDirectory: project.isTemporary ? nil : project.path).entries(basePath: base)
    }

    private static func offThePool<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { c in DispatchQueue.global().async { c.resume(with: Result { try body() }) } }
    }

    static func capture(_ argv: [String], environment: [String], directory: String = "/", timeoutSeconds: Int, session: String? = nil, stopsSeen: Int = 0) async -> AgentRunCodeResponse? {
        try? await offThePool {
            try execute(argv[0], argv: argv, environment: environment, directory: directory, timeoutSeconds: timeoutSeconds, asMobile: geteuid() == 0, session: session, stopsSeen: stopsSeen)
        }
    }

    private static func execute(
        _ executable: String, argv: [String], environment: [String], directory: String,
        timeoutSeconds: Int, asMobile: Bool, session: String?, stopsSeen: Int,
    ) throws -> AgentRunCodeResponse {
        var out: [Int32] = [-1, -1], err: [Int32] = [-1, -1]
        guard pipe(&out) == 0 else { throw ApelinError(.internal, "pipe: \(String(cString: strerror(errno)))") }
        guard pipe(&err) == 0 else { close(out[0]); close(out[1]); throw ApelinError(.internal, "pipe: \(String(cString: strerror(errno)))") }
        let pipes = out + err
        pipes.forEach { _ = fcntl($0, F_SETFD, FD_CLOEXEC) }

        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer { posix_spawn_file_actions_destroy(&actions); posix_spawnattr_destroy(&attributes) }

        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, out[1], 1)
        posix_spawn_file_actions_adddup2(&actions, err[1], 2)
        guard spawnAddChdir(&actions, directory) == 0 else {
            pipes.forEach { close($0) }; throw ApelinError(.internal, "could not set shell_run's working directory")
        }
        posix_spawnattr_setpgroup(&attributes, 0)
        do {
            try configureSpawnAttributes(&attributes, identity: asMobile ? .mobile : nil, extraFlags: POSIX_SPAWN_SETPGROUP) { _, _ in
                throw ApelinError(.internal, "could not set mobile's identity for shell_run")
            }
        } catch { pipes.forEach { close($0) }; throw error }

        let started = Date()
        var pid: pid_t = 0
        let status = withCStrings(argv) { argvPtr in withCStrings(environment) { posix_spawn(&pid, executable, &actions, &attributes, argvPtr, $0) } }
        close(out[1]); close(err[1])
        guard status == 0 else { close(out[0]); close(err[0]); throw ApelinError(.internal, "posix_spawn \(executable): \(String(cString: strerror(status)))") }

        let stdout = CappedReader(descriptor: out[0], cap: outputCap), stderr = CappedReader(descriptor: err[0], cap: outputCap)
        let timedOut = SharedFlag()
        let killer = DispatchWorkItem { timedOut.set(); kill(-pid, SIGKILL); kill(pid, SIGKILL) }
        DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(timeoutSeconds), execute: killer)
        if let session {
            Self.running.insert(pid, session: session, stopsSeen: stopsSeen)
        }

        var waitStatus: Int32 = 0
        while waitpid(pid, &waitStatus, 0) < 0, errno == EINTR {}
        Self.running.remove(pid)
        killer.cancel()
        kill(-pid, SIGKILL)
        // A descendant that called setsid may still hold pipe write ends; bound draining by drainSeconds.
        let drained = DispatchTime.now() + .seconds(drainSeconds)
        let (output, errors) = (stdout.finish(by: drained), stderr.finish(by: drained))
        let exitCode: Int32 = timedOut.isSet ? -1 : (waitStatus & 0x7F == 0 ? (waitStatus >> 8) & 0xFF : 128 + (waitStatus & 0x7F))
        return AgentRunCodeResponse(
            exitCode: exitCode, stdout: output.text, stderr: errors.text,
            truncated: output.truncated || errors.truncated || timedOut.isSet, timedOut: timedOut.isSet,
            durationMilliseconds: Int(Date().timeIntervalSince(started) * 1000),
        )
    }
}

private final class CappedReader: @unchecked Sendable {
    private let done = DispatchSemaphore(value: 0)
    private let stopped = SharedFlag()
    private var data = Data()
    @objc private dynamic var overflow = false
    @objc private dynamic var cut = false

    init(descriptor: Int32, cap: Int) {
        Thread.detachNewThread { [self] in
            var buffer = [UInt8](repeating: 0, count: 16 * 1024)
            while true {
                if stopped.isSet {
                    cut = true; break
                }
                var ready = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
                let polled = poll(&ready, 1, 100)
                if polled == 0 || (polled < 0 && errno == EINTR) {
                    continue
                }
                if polled < 0 {
                    break
                }
                let n = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
                if n < 0, errno == EINTR {
                    continue
                }
                if n <= 0 {
                    break
                }
                let room = cap - data.count
                if room > 0 {
                    data.append(contentsOf: buffer[0 ..< min(room, n)])
                }
                if n > max(room, 0) {
                    overflow = true
                }
            }
            close(descriptor)
            done.signal()
        }
    }

    func finish(by deadline: DispatchTime) -> (text: String, truncated: Bool) {
        if done.wait(timeout: deadline) == .timedOut {
            stopped.set(); done.wait()
        }
        return (String(decoding: data, as: UTF8.self), overflow || cut)
    }
}

private final class RunningGroups: @unchecked Sendable {
    private let lock = PthreadLock()
    @objc private dynamic var sessions: [pid_t: String] = [:]
    @objc private dynamic var stops: [String: Int] = [:]

    @objc dynamic func stopCount(session: String) -> Int {
        lock.withLock { stops[session, default: 0] }
    }

    @objc dynamic func remove(_ group: pid_t) {
        lock.withLock { sessions[group] = nil }
    }

    @objc dynamic func insert(_ group: pid_t, session: String, stopsSeen: Int) {
        lock.withLock {
            sessions[group] = session
            if stops[session, default: 0] != stopsSeen {
                kill(-group, SIGKILL); kill(group, SIGKILL)
            }
        }
    }

    @objc dynamic func stop(session: String) {
        lock.withLock {
            stops[session, default: 0] += 1
            for (group, owner) in sessions where owner == session {
                kill(-group, SIGKILL); kill(group, SIGKILL)
            }
        }
    }

    @objc dynamic func stopAll() {
        lock.withLock { for g in sessions.keys {
            kill(-g, SIGKILL); kill(g, SIGKILL)
        } }
    }
}

private final class SharedFlag: @unchecked Sendable {
    private let lock = PthreadLock()
    @objc private dynamic var value = false
    @objc dynamic func set() {
        lock.withLock { value = true }
    }

    @objc dynamic var isSet: Bool {
        lock.withLock { value }
    }
}
