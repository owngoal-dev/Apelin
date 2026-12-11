import ApelinCore
import ApelinDiagnosticsCore
import ApelinLogReaderWorker
import ApelinProtocol
import Foundation

public enum DiagnosticsWorker {
    public static func main() -> Never {
        #if os(iOS) && canImport(IcliKit)
            let diagnostics = Diagnostics()
        #else
            let diagnostics = Diagnostics(icli: UnavailableIcli())
        #endif
        let pump = LogStreamPump(source: diagnostics)
        let loadChecks = LoadCheckRegistry()
        let passcodeTurns = PthreadLock()
        WorkerMain.run(role: .diagnostics, onCancel: { taskID, _ in
            pump.cancel(taskID)
            loadChecks.cancel(taskID)
        }) { request, context in
            if request.request.operation == .logStream {
                return LogReaderWorker.serve(request, context: context, pump: pump)
            }
            var service = DiagnosticsService(
                diagnostics: diagnostics,
                host: context.host,
                home: context.assignment.home,
                installRoot: context.assignment.installRoot,
                emit: { context.emit($0, $1, $2) },
            )
            service.loadChecks = loadChecks
            service.deviceUnlock = DeviceUnlock(
                diagnostics: diagnostics,
                keybag: IcliPasscodeCommand(installRoot: context.assignment.installRoot, home: context.assignment.home),
                store: KeychainDevicePasscodeStore(),
                serial: passcodeTurns,
            )
            return await service.handle(request)
        }
    }
}

struct DiagnosticsService: Sendable {
    let diagnostics: Diagnostics
    let host: ApelinService
    let home: String
    let installRoot: String
    var emit: @Sendable (TaskID, String, JSONValue?) -> Void = { _, _, _ in }
    var deviceUnlock: DeviceUnlock?
    var loadChecks = LoadCheckRegistry()
    var processLookInterval = ConfirmLoaded.defaultLookInterval

    func handle(_ request: ChannelRequest) async -> (WireReply, [OwnedDescriptor]) {
        switch request.request.operation {
        case .crashList:
            await WorkerMain.serve(CrashListRequest.self, request) { list in
                try await blocking { try crashList(list) }
            }
        case .crashSymbolicate:
            await WorkerMain.serve(CrashSymbolicateRequest.self, request) { try await crashSymbolicate($0) }
        case .confirmLoaded:
            await WorkerMain.serve(ApelinProtocol.ConfirmLoadedRequest.self, request) { confirm in
                guard let taskID = request.taskID else { throw ApelinError(.badRequest, "A confirmLoaded request needs a task ID.") }
                try await startConfirmLoaded(confirm, taskID: taskID)
                return TaskHandle(taskID: taskID, kind: .confirmLoaded)
            }
        case .captureScreen:
            await reply(request) {
                let shot = try await blocking { try mapped { try diagnostics.screenshot() } }
                let descriptor = try DescriptorFile.holding(shot.jpeg)
                return (ApelinProtocol.CaptureScreenResponse(image: DescriptorSlot(index: 0), width: shot.width, height: shot.height), [descriptor])
            }
        case .readUITree:
            await WorkerMain.serve(ApelinProtocol.ReadUITreeRequest.self, request) { try await readUITree($0) }
        case .uiAction:
            await WorkerMain.serve(ApelinProtocol.UIActionRequest.self, request) { try await uiAction($0) }
        case .devicePasscodeState:
            await WorkerMain.serve(DevicePasscodeStateRequest.self, request) { _ in
                let passcodes = try requireDeviceUnlock()
                return try await blocking { try passcodes.state() }
            }
        case .devicePasscodeSave:
            await WorkerMain.serve(DevicePasscodeSaveRequest.self, request) { save in
                let passcodes = try requireDeviceUnlock()
                return try await blocking { try mapped { try passcodes.saveAndTest(save.passcode) } }
            }
        case .devicePasscodeRemove:
            await WorkerMain.serve(DevicePasscodeRemoveRequest.self, request) { _ in
                let passcodes = try requireDeviceUnlock()
                try await blocking { try passcodes.remove() }
                return Acknowledged()
            }
        default:
            WorkerMain.unimplemented(request)
        }
    }

    func requireDeviceUnlock() throws -> DeviceUnlock {
        guard let deviceUnlock else { throw ApelinError(.unavailable, "The device passcode is not available here.") }
        return deviceUnlock
    }

    private func reply(_ request: ChannelRequest, _ body: () async throws -> (Encodable & Sendable, [OwnedDescriptor])) async -> (WireReply, [OwnedDescriptor]) {
        do {
            let (value, descriptors) = try await body()
            return (.success(request.request.requestID, EncodableBox(value)), descriptors)
        } catch let error as ApelinError {
            return (.failure(request.request.requestID, error), [])
        } catch {
            return (.failure(request.request.requestID, ApelinError(.internal, String(describing: error))), [])
        }
    }
}

func blocking<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
            continuation.resume(with: Result { try body() })
        }
    }
}

func blocking<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
            continuation.resume(returning: body())
        }
    }
}

func mapped<T>(_ body: () throws -> T) throws -> T {
    do {
        return try body()
    } catch let error as DiagnosticsError {
        switch error {
        case let .invalidParameter(message): throw ApelinError(.badRequest, message)
        case let .unavailable(message): throw ApelinError(.unavailable, message)
        case .locked: throw ApelinError(.conflict, error.localizedDescription)
        case let .failed(message): throw ApelinError(.internal, message)
        }
    }
}

private struct EncodableBox: Encodable {
    let value: any Encodable
    init(_ value: any Encodable) {
        self.value = value
    }

    func encode(to encoder: Encoder) throws {
        try value.encode(to: encoder)
    }
}

/// Unlinked temp file rewound to 0 so passing large attachments never blocks on a pipe buffer.
enum DescriptorFile {
    static func holding(_ data: Data) throws -> OwnedDescriptor {
        var template = Array((NSTemporaryDirectory() + "apelin-diagnostics.XXXXXX").utf8CString)
        let descriptor = template.withUnsafeMutableBufferPointer { mkstemp($0.baseAddress!) }
        guard descriptor >= 0 else {
            throw ApelinError(.internal, "Could not create a temporary file: \(String(cString: strerror(errno)))")
        }
        let owned = OwnedDescriptor(adopting: descriptor)
        unlink(String(cString: template))
        let written = data.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
        guard written == data.count, lseek(descriptor, 0, SEEK_SET) == 0 else {
            throw ApelinError(.internal, "Could not prepare the attachment.")
        }
        return owned
    }
}
