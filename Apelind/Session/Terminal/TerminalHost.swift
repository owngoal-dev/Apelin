import ApelinCore
import ApelinProtocol
import Darwin
import Foundation

/// App-only mobile terminals: streams PTY output into `terminal` tasks and bridges live sockets via `ptyAttach`.
actor TerminalHost {
    static let maximumSessions = 32
    static let crashSignals: Set<Int32> = [SIGSEGV, SIGBUS, SIGILL, SIGABRT, SIGTRAP, SIGFPE, SIGSYS]
    private static let sizeRange = 1 ... 1000

    private let installRoot: String
    private let home: String
    private let scopes: FileScopes
    private let registry: TaskRegistry
    private let queue = DispatchQueue(label: "wiki.qaq.apelind.terminal")
    private var sessions: [String: TerminalSession] = [:]
    private var opening = 0

    init(installRoot: String, home: String, scopes: FileScopes, registry: TaskRegistry) {
        self.installRoot = installRoot; self.home = home; self.scopes = scopes; self.registry = registry
    }

    var count: Int {
        sessions.count
    }

    func open(_ request: PtyOpenRequest) async throws -> PtyOpenResponse {
        guard sessions.count + opening < Self.maximumSessions else { throw ApelinError(.unavailable, "too many terminals are open") }
        try Self.checkSize(columns: request.columns, rows: request.rows)
        var directory = home
        var projectDirectory: String?
        if let project = request.projectID {
            guard case let .directory(path) = try scopes.resolve(project, caller: .app) else {
                throw ApelinError(.badRequest, "projectID does not name a project")
            }
            (directory, projectDirectory) = (path, path)
        }
        let launch = try Self.launch(installRoot: installRoot, home: home, directory: directory, project: projectDirectory, columns: request.columns, rows: request.rows)
        let session: TerminalSession
        do { session = try TerminalSession.spawn(launch, queue: queue) }
        catch { throw ApelinError(.unavailable, "the terminal did not start: \(error)") }

        opening += 1
        let handle = await registry.create(kind: .terminal, owner: nil)
        opening -= 1
        let id = handle.taskID.rawValue
        sessions[id] = session
        var started: [String: JSONValue] = ["pid": .number(Double(session.pid)), "shell": .string(launch.shell), "cwd": .string(launch.workingDirectory)]
        if let creds = ProcessCredentials(pid: session.pid) {
            started["uid"] = .number(Double(creds.uid))
            started["gid"] = .number(Double(creds.gid))
        }
        await registry.append(handle.taskID, kind: "started", payload: .object(started))

        let registry = registry
        let taskID = handle.taskID
        let (events, sink) = AsyncStream<(kind: String, payload: JSONValue)>.makeStream()
        Task { [weak self] in
            var crash: Int32?
            for await event in events {
                await registry.append(taskID, kind: event.kind, payload: event.payload)
                if event.kind == "exit", let sig = event.payload["signal"]?.doubleValue, Self.crashSignals.contains(Int32(sig)) {
                    crash = Int32(sig)
                }
            }
            if let crash {
                await registry.finish(taskID, .failed, message: "the shell crashed with signal \(crash) (\(String(cString: strsignal(crash))))")
            } else {
                await registry.finish(taskID, .succeeded)
            }
            await self?.forget(id)
        }
        session.start(
            onOutput: { data in
                var payload: [String: JSONValue] = ["base64": .string(data.base64EncodedString())]
                if let text = String(data: data, encoding: .utf8) {
                    payload["text"] = .string(text)
                }
                sink.yield(("output", .object(payload)))
            },
            onExit: { status in
                let signal = status & 0x7F
                sink.yield(("exit", .object(signal == 0 ? ["status": .number(Double((status >> 8) & 0xFF))] : ["signal": .number(Double(signal))])))
                sink.finish()
            },
        )
        if let input = request.initialInput, !input.isEmpty {
            queue.asyncAfter(deadline: .now() + 0.3) { session.write(Data(input.utf8)) }
        }
        return PtyOpenResponse(sessionID: id, task: handle)
    }

    func descriptor(for taskID: TaskID) throws -> OwnedDescriptor {
        let session = try session(taskID.rawValue)
        do { return try OwnedDescriptor(adopting: session.attachPeer()) }
        catch { throw ApelinError(.internal, "\(error)") }
    }

    func resize(_ request: PtyResizeRequest) throws -> Acknowledged {
        let session = try session(request.sessionID)
        try Self.checkSize(columns: request.columns, rows: request.rows)
        session.resize(columns: UInt16(request.columns), rows: UInt16(request.rows))
        return Acknowledged()
    }

    func close(_ request: PtyCloseRequest) throws -> Acknowledged {
        try session(request.sessionID).terminate()
        return Acknowledged()
    }

    func stopAll() {
        sessions.values.forEach { $0.terminate(grace: 0.5) }
    }

    private func session(_ id: String) throws -> TerminalSession {
        guard let session = sessions[id] else { throw ApelinError(.notFound, "no open terminal \(id)") }
        return session
    }

    private static func checkSize(columns: Int, rows: Int) throws {
        guard sizeRange.contains(columns), sizeRange.contains(rows) else {
            throw ApelinError(.badRequest, "columns and rows must each be \(sizeRange.lowerBound) to \(sizeRange.upperBound)")
        }
    }

    private func forget(_ id: String) {
        sessions[id] = nil
    }

    static func launch(installRoot: String, home: String, directory: String, project: String? = nil, columns: Int, rows: Int) throws -> TerminalSession.Launch {
        let candidates = ["/usr/bin/bash", "/bin/bash", "/usr/bin/zsh", "/bin/zsh", "/bin/sh"].map { bootstrapPath($0, installRoot: installRoot) } + ["/bin/sh"]
        guard let shell = candidates.first(where: { access($0, X_OK) == 0 }) else { throw ApelinError(.unavailable, "no shell is installed") }
        var environment = [
            "TERM": "xterm-256color", "COLORTERM": "truecolor", "TERM_PROGRAM": "Apelin",
            "HOME": home, "USER": "mobile", "LOGNAME": "mobile", "SHELL": shell,
            // iOS only ships the UTF-8 locale; LANG=en_US.UTF-8 makes setlocale fail and crashes readline 8.2 in bash.
            "LC_CTYPE": "UTF-8",
            // Disallow implicit bare repo discovery (cannot be overridden by repo config).
            "GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "safe.bareRepository", "GIT_CONFIG_VALUE_0": "explicit",
        ]
        let path = ["/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"].map { bootstrapPath($0, installRoot: installRoot) }
            + ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        environment.merge(DevelopmentEnvironment.prepared(home: home, projectDirectory: project).variables(basePath: path)) { _, prepared in prepared }
        return TerminalSession.Launch(
            shell: shell, arguments: (shell as NSString).lastPathComponent == "sh" ? ["-i"] : ["-il"],
            environment: environment, identity: geteuid() == 0 ? .mobile : nil,
            workingDirectory: directory, fallbackDirectory: home, columns: UInt16(columns), rows: UInt16(rows),
        )
    }
}
