import ApelinCore
import Darwin
import Foundation

public struct WorkerContext: Sendable {
    public let assignment: WorkerAssignment
    public let channel: WorkerChannel

    public init(assignment: WorkerAssignment, channel: WorkerChannel) {
        self.assignment = assignment; self.channel = channel
    }

    public var host: ApelinService {
        ApelinService(transport: ChannelTransport(channel: channel))
    }

    public var dataFolder: DataFolder {
        DataFolder(home: assignment.home)
    }

    public func emit(_ taskID: TaskID, _ kind: String, _ payload: JSONValue? = nil) {
        try? channel.sendEvent(taskID: taskID, kind: kind, payload: payload)
    }

    public func finish(_ taskID: TaskID, _ state: TaskState, message: String? = nil) {
        var payload: [String: JSONValue] = ["state": .string(state.rawValue)]
        if let message {
            payload["message"] = .string(message)
        }
        emit(taskID, TaskEvent.stateKind, .object(payload))
    }
}

public enum WorkerMain {
    public static let channelDescriptor: Int32 = 3
    public typealias Handler = @Sendable (ChannelRequest, WorkerContext) async -> (WireReply, [OwnedDescriptor])

    public static func run(
        role: WorkerRole,
        onCancel: (@Sendable (TaskID, WorkerContext) -> Void)? = nil,
        onClose: (@Sendable () -> Void)? = nil,
        handler: @escaping Handler,
    ) -> Never {
        signal(SIGPIPE, SIG_IGN)
        var metadata = stat()
        guard fstat(channelDescriptor, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFSOCK else {
            fputs("\(role.executableName): start this through apelind's session host\n", stderr)
            exit(EX_USAGE)
        }
        let channel = WorkerChannel(adopting: channelDescriptor)
        let assigned = DispatchSemaphore(value: 0)
        let box = AssignmentBox()
        channel.onClose { onClose?(); exit(0) }
        channel.onControl { frame in
            switch frame.header.name {
            case WorkerControl.assign?:
                box.value = try? JSONCoding.decode(WorkerAssignment.self, from: frame.body)
                assigned.signal()
            case WorkerControl.cancel?:
                if let taskID = frame.header.taskID, let assignment = box.value {
                    onCancel?(taskID, WorkerContext(assignment: assignment, channel: channel))
                }
            default: break
            }
        }
        channel.start()
        guard assigned.wait(timeout: .now() + 10) == .success, let assignment = box.value else {
            fputs("\(role.executableName): no assignment from the host\n", stderr)
            exit(EX_PROTOCOL)
        }
        guard assignment.role == role, assignment.protocolVersion == Wire.protocolVersion else {
            fputs("\(role.executableName): assigned \(assignment.role.rawValue) v\(assignment.protocolVersion)\n", stderr)
            exit(EX_PROTOCOL)
        }
        guard role.runsAsRoot || dropToMobile() else {
            fputs("\(role.executableName): could not drop to mobile\n", stderr)
            exit(EX_NOPERM)
        }
        setenv("HOME", assignment.home, 1)
        let context = WorkerContext(assignment: assignment, channel: channel)
        channel.onRequest { await handler($0, context) }
        try? channel.sendControl(WorkerControl.ready)
        dispatchMain()
    }

    public static func unimplemented(_ request: ChannelRequest) -> (WireReply, [OwnedDescriptor]) {
        (.failure(request.request.requestID, .unimplemented(request.request.operation)), [])
    }

    public static func serve<R: OperationRequest>(_: R.Type, _ request: ChannelRequest, _ body: (R) async throws -> R.Response) async -> (WireReply, [OwnedDescriptor]) {
        do { return try await (.success(request.request.requestID, body(request.request.decode(R.self))), []) }
        catch let error as ApelinError { return (.failure(request.request.requestID, error), []) }
        catch { return (.failure(request.request.requestID, ApelinError(.internal, String(describing: error))), []) }
    }

    static func dropToMobile() -> Bool {
        let uid = uid_t(WorkerRole.mobileUID), gid = gid_t(WorkerRole.mobileGID)
        let alreadyMobile = getuid() == uid && geteuid() == uid && getgid() == gid && getegid() == gid
        if !alreadyMobile {
            var groups = [gid]
            guard setgroups(1, &groups) == 0, setgid(gid) == 0, setuid(uid) == 0 else { return false }
        }
        guard getuid() == uid, geteuid() == uid, getgid() == gid, getegid() == gid, setuid(0) != 0, setgid(0) != 0 else { return false }
        var held = [gid_t](repeating: 0, count: 64)
        let count = getgroups(Int32(held.count), &held)
        return count >= 0 && held[..<Int(count)].allSatisfy { $0 == gid }
    }
}

private final class AssignmentBox: @unchecked Sendable {
    private let lock = PthreadLock()
    private var stored: WorkerAssignment?
    var value: WorkerAssignment? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
