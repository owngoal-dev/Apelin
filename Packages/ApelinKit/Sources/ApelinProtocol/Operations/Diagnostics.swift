import ApelinCore
import Foundation

public struct LoadEvidence: Codable, Sendable, Equatable {
    public var kind: String
    public var passed: Bool
    public var detail: String
    public init(kind: String, passed: Bool, detail: String) {
        self.kind = kind; self.passed = passed; self.detail = detail
    }
}

public enum LoadTrigger: String, Codable, Sendable { case respring }

/// Still decoded for backward compatibility, always refused (`badRequest`).
public enum LoadImageCheck: String, Codable, Sendable { case regionPaths }

public struct ConfirmLoadedRequest: OperationRequest {
    public typealias Response = TaskHandle
    public static let operation = AppOperation.confirmLoaded
    public static let logWindowRange: ClosedRange<Double> = 1 ... 600
    public static func defaultLogWindowSeconds(trigger: LoadTrigger?) -> Double {
        trigger == .respring ? 30 : 15
    }

    public var buildID: String
    public var targetID: String
    public var projectID: String?
    public var trigger: LoadTrigger?
    public var logWindowSeconds: Double?
    public var imageCheck: LoadImageCheck?

    public init(
        buildID: String, targetID: String, projectID: String? = nil,
        trigger: LoadTrigger? = nil, logWindowSeconds: Double? = nil, imageCheck: LoadImageCheck? = nil,
    ) {
        self.buildID = buildID; self.targetID = targetID; self.projectID = projectID
        self.trigger = trigger; self.logWindowSeconds = logWindowSeconds; self.imageCheck = imageCheck
    }
}

public struct LoadTargetProcess: Codable, Sendable, Equatable {
    public var runningAtStart: [Int32]
    public var startedDuring: [Int32]
    public var watchedSeconds: Double
    public var ran: Bool {
        !runningAtStart.isEmpty || !startedDuring.isEmpty
    }

    public init(runningAtStart: [Int32], startedDuring: [Int32], watchedSeconds: Double) {
        self.runningAtStart = runningAtStart; self.startedDuring = startedDuring; self.watchedSeconds = watchedSeconds
    }
}

public struct ConfirmLoadedResponse: Codable, Sendable, Equatable {
    public static let stateMember = "result"
    public var loaded: Bool
    public var evidence: [LoadEvidence]
    public var process: LoadTargetProcess?

    public init(loaded: Bool, evidence: [LoadEvidence] = [], process: LoadTargetProcess? = nil) {
        self.loaded = loaded; self.evidence = evidence; self.process = process
    }

    public static func from(finalState event: TaskEvent) throws -> ConfirmLoadedResponse {
        let payload = event.payload
        let state = payload?["state"]?.stringValue.flatMap(TaskState.init(rawValue:))
        if state == .succeeded, let result = payload?[stateMember], let response = try? result.decode(ConfirmLoadedResponse.self) {
            return response
        }
        let message = payload?["message"]?.stringValue ?? "the load check ended \(state?.rawValue ?? "without a state")"
        switch state {
        case .cancelled?: throw ApelinError(.cancelled, message)
        case .interrupted?: throw ApelinError(.unavailable, message)
        default: throw ApelinError(.internal, message)
        }
    }
}

public enum ConfirmLoadedAttachTag: TaskOperationTag { public static let operation = AppOperation.confirmLoadedAttach }
public enum ConfirmLoadedCancelTag: TaskOperationTag { public static let operation = AppOperation.confirmLoadedCancel }
public typealias ConfirmLoadedAttachRequest = TaskAttach<ConfirmLoadedAttachTag>
public typealias ConfirmLoadedCancelRequest = TaskCancel<ConfirmLoadedCancelTag>

public struct CaptureScreenRequest: OperationRequest {
    public typealias Response = CaptureScreenResponse
    public static let operation = AppOperation.captureScreen
    public var targetID: String?
    public init(targetID: String? = nil) {
        self.targetID = targetID
    }
}

public struct CaptureScreenResponse: Codable, Sendable, Equatable {
    public var image: DescriptorSlot
    public var width: Int
    public var height: Int
    public init(image: DescriptorSlot, width: Int, height: Int) {
        self.image = image; self.width = width; self.height = height
    }
}

public struct ReadUITreeRequest: OperationRequest {
    public typealias Response = ReadUITreeResponse
    public static let operation = AppOperation.readUITree
    public var targetID: String?
    public init(targetID: String? = nil) {
        self.targetID = targetID
    }
}

public struct ReadUITreeResponse: Codable, Sendable, Equatable {
    public var tree: JSONValue
    public init(tree: JSONValue) {
        self.tree = tree
    }
}

public enum UIAction: Codable, Sendable, Equatable {
    case tap(x: Double, y: Double)
    case tapElement(text: String?, identifier: String?)
    case type(text: String)
    case swipe(fromX: Double, fromY: Double, toX: Double, toY: Double, durationMilliseconds: Int)
    case press(button: String)
}

public struct UIActionResponse: Codable, Sendable, Equatable {
    public var locked: Bool?
    public var screenOff: Bool?
    public var typedTextMatches: Bool?
    public var fieldValues: [String]?
    public var unlockedBy: DeviceUnlockPath?

    public init(
        locked: Bool? = nil, screenOff: Bool? = nil, typedTextMatches: Bool? = nil,
        fieldValues: [String]? = nil, unlockedBy: DeviceUnlockPath? = nil,
    ) {
        self.locked = locked; self.screenOff = screenOff; self.typedTextMatches = typedTextMatches
        self.fieldValues = fieldValues; self.unlockedBy = unlockedBy
    }
}

public struct UIActionRequest: OperationRequest {
    public typealias Response = UIActionResponse
    public static let operation = AppOperation.uiAction
    public var targetID: String?
    public var action: UIAction
    public var refusedBundleIDs: [String]?

    public init(targetID: String? = nil, action: UIAction, refusedBundleIDs: [String]? = nil) {
        self.targetID = targetID; self.action = action; self.refusedBundleIDs = refusedBundleIDs
    }
}

public enum DevicePasscode {
    public static let unlockButton = "unlock"
    public static let maximumFailures = 1
    public static let maximumBytes = 128

    public static func problem(_ passcode: String) -> String? {
        guard !passcode.isEmpty else { return "the passcode is empty" }
        guard passcode.utf8.count <= maximumBytes else { return "the passcode is longer than \(maximumBytes) bytes" }
        guard !passcode.unicodeScalars.contains(where: { $0 == "\0" || $0 == "\n" || $0 == "\r" }) else {
            return "the passcode holds a line break or a NUL character"
        }
        return nil
    }
}

public enum DeviceUnlockPath: String, Codable, Sendable { case nothing, wake, lockScreen, passcode }
public enum DevicePasscodeDevice: String, Codable, Sendable { case passcode, noPasscode, icliOutdated, unknown }
public enum DevicePasscodeTestOutcome: String, Codable, Sendable { case saved, noPasscode, rejected, refused, didNotLock, icliOutdated, failed }

public struct DevicePasscodeState: Codable, Sendable, Equatable {
    public var saved: Bool
    public var device: DevicePasscodeDevice
    public init(saved: Bool, device: DevicePasscodeDevice) {
        self.saved = saved; self.device = device
    }
}

public struct DevicePasscodeStateRequest: OperationRequest {
    public typealias Response = DevicePasscodeState
    public static let operation = AppOperation.devicePasscodeState
    public init() {}
}

public struct DevicePasscodeSaveRequest: OperationRequest {
    public typealias Response = DevicePasscodeSaveResponse
    public static let operation = AppOperation.devicePasscodeSave
    public var passcode: String
    public init(passcode: String) {
        self.passcode = passcode
    }
}

public struct DevicePasscodeSaveResponse: Codable, Sendable, Equatable {
    public var outcome: DevicePasscodeTestOutcome
    public var failedAttempts: Int?
    public var detail: String?
    public var state: DevicePasscodeState

    public init(outcome: DevicePasscodeTestOutcome, failedAttempts: Int? = nil, detail: String? = nil, state: DevicePasscodeState) {
        self.outcome = outcome; self.failedAttempts = failedAttempts; self.detail = detail; self.state = state
    }
}

public struct DevicePasscodeRemoveRequest: OperationRequest {
    public typealias Response = Acknowledged
    public static let operation = AppOperation.devicePasscodeRemove
    public init() {}
}

public extension ApelinError.Reason {
    static let devicePasscodeNotSaved = ApelinError.Reason(rawValue: "devicePasscodeNotSaved")
    static let devicePasscodeRefused = ApelinError.Reason(rawValue: "devicePasscodeRefused")
    static let devicePasscodeRejected = ApelinError.Reason(rawValue: "devicePasscodeRejected")
}

public extension ApelinService {
    func confirmLoadedStart(_ request: ConfirmLoadedRequest) async throws -> TaskHandle {
        try await send(request)
    }

    func confirmLoadedCancel(taskID: TaskID) async throws {
        _ = try await send(ConfirmLoadedCancelRequest(taskID: taskID))
    }

    func confirmLoaded(
        buildID: String, targetID: String, projectID: String? = nil,
        trigger: LoadTrigger? = nil, logWindowSeconds: Double? = nil, imageCheck: LoadImageCheck? = nil,
    ) async throws -> ConfirmLoadedResponse {
        let handle = try await confirmLoadedStart(ConfirmLoadedRequest(
            buildID: buildID, targetID: targetID, projectID: projectID,
            trigger: trigger, logWindowSeconds: logWindowSeconds, imageCheck: imageCheck,
        ))
        var last: TaskEvent?
        for try await event in events(of: handle) where event.kind == TaskEvent.stateKind {
            last = event
        }
        guard let last else { throw ApelinError(.internal, "the load check ended without a state") }
        return try ConfirmLoadedResponse.from(finalState: last)
    }

    func captureScreen(targetID: String? = nil) async throws -> (CaptureScreenResponse, OwnedDescriptor?) {
        try await sendOpeningDescriptor(CaptureScreenRequest(targetID: targetID), slot: \.image)
    }

    func readUITree(targetID: String? = nil) async throws -> ReadUITreeResponse {
        try await send(ReadUITreeRequest(targetID: targetID))
    }

    @discardableResult
    func uiAction(_ action: UIAction, targetID: String? = nil) async throws -> UIActionResponse {
        try await send(UIActionRequest(targetID: targetID, action: action))
    }

    func devicePasscodeState() async throws -> DevicePasscodeState {
        try await send(DevicePasscodeStateRequest())
    }

    func devicePasscodeSave(_ request: DevicePasscodeSaveRequest) async throws -> DevicePasscodeSaveResponse {
        try await send(request)
    }

    func devicePasscodeRemove() async throws {
        _ = try await send(DevicePasscodeRemoveRequest())
    }
}
