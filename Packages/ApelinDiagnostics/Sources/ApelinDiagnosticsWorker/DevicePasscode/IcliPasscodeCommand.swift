import ApelinProtocol
import Darwin
import Foundation

/// Runs `icli device passcode` with the passcode passed only via stdin, root-only executable verification,
/// and a SIGKILL process-group watchdog.
struct IcliPasscodeCommand: PasscodeKeybag {
    struct Run {
        var status: Int32?
        var answer: [String: Any]?
        var timedOut: Bool

        var summary: String {
            if timedOut {
                return "no answer in time"
            }
            guard let status else { return "ended by a signal" }
            return "status \(status)"
        }
    }

    static let usageStatus: Int32 = 64
    static let maximumAnswerBytes = 64 * 1024

    let executable: String
    let environment: [String]
    var timeout: TimeInterval = 30
    var owner: uid_t = 0

    init(installRoot: String, home: String) {
        let prefix = installRoot == "/" ? "" : installRoot
        executable = "\(prefix)/usr/bin/icli"
        environment = ["PATH=\(prefix)/usr/bin:/usr/bin:/bin", "HOME=\(home)", "DISABLE_TWEAKS=1"]
    }

    init(executable: String, environment: [String], timeout: TimeInterval, owner: uid_t) {
        self.executable = executable
        self.environment = environment
        self.timeout = timeout
        self.owner = owner
    }

    func status() throws -> KeybagStatus {
        let run = try run(["device", "passcode", "status"], input: nil)
        guard run.status == 0, let answer = run.answer, let status = KeybagStatus(json: answer) else {
            throw KeybagFailure.failed("icli's passcode status did not read (\(run.summary))")
        }
        return status
    }

    func unlock(passcode: String) -> UnlockAnswer {
        do {
            let run = try run(["device", "passcode", "unlock", "--passcode-stdin", "--max-failures", String(DevicePasscode.maximumFailures)], input: passcode)
            return UnlockAnswer.reading(status: run.status, answer: run.answer)
        } catch let failure as KeybagFailure {
            return UnlockAnswer(outcome: .refused, detail: failure.detail)
        } catch {
            return UnlockAnswer(outcome: .unknown, detail: "\(error)")
        }
    }

    func forgetRejected() throws {
        let run = try run(["device", "passcode", "forget", "--force"], input: nil)
        guard run.status == 0 else {
            throw KeybagFailure.failed("icli could not clear its rejected passcodes (\(run.summary))")
        }
    }

    func run(_ arguments: [String], input: String?) throws -> Run {
        try checkExecutable()
        var output: [Int32] = [0, 0]
        guard pipe(&output) == 0 else { throw KeybagFailure.failed("no pipe for icli's answer") }
        var feed: [Int32] = [-1, -1]
        if input != nil {
            guard pipe(&feed) == 0 else {
                close(output[0]); close(output[1])
                throw KeybagFailure.failed("no pipe for icli's input")
            }
            _ = fcntl(feed[1], F_SETNOSIGPIPE, 1)
        }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        if input != nil {
            posix_spawn_file_actions_adddup2(&actions, feed[0], 0)
        } else {
            posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        }
        posix_spawn_file_actions_adddup2(&actions, output[1], 1)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        posix_spawnattr_setpgroup(&attributes, 0)
        var defaults = sigset_t(); sigfillset(&defaults)
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        var empty = sigset_t(); sigemptyset(&empty)
        posix_spawnattr_setsigmask(&attributes, &empty)

        var pid: pid_t = 0
        let spawned = Self.withCStrings(["icli"] + arguments) { argv in
            Self.withCStrings(environment) { envp in
                posix_spawn(&pid, executable, &actions, &attributes, argv, envp)
            }
        }
        close(output[1])
        if input != nil {
            close(feed[0])
        }
        guard spawned == 0 else {
            close(output[0])
            if input != nil {
                close(feed[1])
            }
            throw KeybagFailure.failed("icli could not be started: \(String(cString: strerror(spawned)))")
        }

        let watchdog = Watchdog(pid: pid)
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog.item)
        if let input {
            var bytes = Array(input.utf8) + [0x0A]
            _ = bytes.withUnsafeBytes { write(feed[1], $0.baseAddress, $0.count) }
            bytes.withUnsafeMutableBytes {
                if let base = $0.baseAddress {
                    memset_s(base, $0.count, 0, $0.count)
                }
            }
            close(feed[1])
        }
        let data = Self.readAll(output[0], limit: Self.maximumAnswerBytes)
        close(output[0])
        var wait: Int32 = 0
        while waitpid(pid, &wait, 0) < 0, errno == EINTR {}
        let timedOut = watchdog.disarm()

        let exited = wait & 0x7F == 0
        let status: Int32? = exited && !timedOut ? (wait >> 8) & 0xFF : nil
        let answer = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        if status == Self.usageStatus, arguments.starts(with: ["device", "passcode"]) {
            throw KeybagFailure.outdated
        }
        return Run(status: status, answer: answer, timedOut: timedOut)
    }

    private func checkExecutable() throws {
        var file = stat()
        guard lstat(executable, &file) == 0 else { throw KeybagFailure.failed("icli is not installed at \(executable)") }
        guard file.st_mode & S_IFMT == S_IFREG, file.st_uid == owner, file.st_mode & 0o022 == 0 else {
            throw KeybagFailure.failed("\(executable) is not a regular file only root may write")
        }
        var folder = stat()
        let parent = (executable as NSString).deletingLastPathComponent
        guard stat(parent, &folder) == 0, folder.st_uid == owner, folder.st_mode & 0o022 == 0 else {
            throw KeybagFailure.failed("\(parent) is writable by others than root")
        }
    }

    private static func readAll(_ descriptor: Int32, limit: Int) -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = read(descriptor, &buffer, buffer.count)
            if count < 0, errno == EINTR {
                continue
            }
            guard count > 0 else { break }
            // Drain past limit so child never blocks on a full pipe.
            if data.count < limit {
                data.append(buffer, count: min(count, limit - data.count))
            }
        }
        return data
    }

    private static func withCStrings<T>(_ strings: [String], _ body: (UnsafePointer<UnsafeMutablePointer<CChar>?>) -> T) -> T {
        var pointers = strings.map { strdup($0) }
        pointers.append(nil)
        defer { pointers.forEach { free($0) } }
        return pointers.withUnsafeBufferPointer { body($0.baseAddress!) }
    }

    private final class Watchdog: @unchecked Sendable {
        private let lock = NSLock()
        private let pid: pid_t
        @objc private dynamic var fired = false
        @objc private dynamic var disarmed = false
        private(set) var item: DispatchWorkItem!

        init(pid: pid_t) {
            self.pid = pid
            item = DispatchWorkItem { [weak self] in self?.fire() }
        }

        @objc dynamic func fire() {
            lock.withLock {
                guard !disarmed else { return }
                fired = true
                killpg(pid, SIGKILL)
            }
        }

        @objc dynamic func disarm() -> Bool {
            lock.withLock {
                disarmed = true
                item.cancel()
                return fired
            }
        }
    }
}
