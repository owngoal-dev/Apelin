import ApelinCore
import Foundation

public enum Wire {
    public static let protocolVersion: Int64 = 2
    public static let operationKey = "op"
    public static let protocolVersionKey = "protocolVersion"
    public static let requestIDKey = "requestID"
    public static let payloadKey = "payload"
    public static let descriptorsKey = "fds"
    public static let okKey = "ok"
    public static let errorKey = "error"
    public static let errorCodeKey = "code"
    public static let errorMessageKey = "message"
    public static let errorReasonKey = "reason"
}

public struct WireRequest: Sendable, Equatable {
    public var operation: AppOperation
    public var protocolVersion: Int64
    public var requestID: String
    public var payload: Data

    public init(operation: AppOperation, protocolVersion: Int64 = Wire.protocolVersion, requestID: String = UUID().uuidString, payload: Data) {
        self.operation = operation; self.protocolVersion = protocolVersion; self.requestID = requestID; self.payload = payload
    }

    public init<R: OperationRequest>(_ request: R) throws {
        try self.init(operation: R.operation, payload: JSONCoding.encode(request))
    }

    public func decode<R: OperationRequest>(_: R.Type) throws -> R {
        guard operation == R.operation else {
            throw ApelinError(.badRequest, "\(operation.rawValue) does not decode as \(R.operation.rawValue)")
        }
        do { return try JSONCoding.decode(R.self, from: payload) }
        catch { throw ApelinError(.badRequest, "\(operation.rawValue): \(error)") }
    }
}

public struct WireReply: Sendable, Equatable {
    public var requestID: String
    public var result: Result<Data, ApelinError>

    public init(requestID: String, result: Result<Data, ApelinError>) {
        self.requestID = requestID; self.result = result
    }

    public static func success(_ requestID: String, _ value: some Encodable) -> WireReply {
        do { return try WireReply(requestID: requestID, result: .success(JSONCoding.encode(value))) }
        catch { return WireReply(requestID: requestID, result: .failure(ApelinError(.internal, "encoding the reply: \(error)"))) }
    }

    public static func failure(_ requestID: String, _ error: ApelinError) -> WireReply {
        WireReply(requestID: requestID, result: .failure(error))
    }
}

public struct ApelinError: Error, Codable, Sendable, Equatable, CustomStringConvertible {
    public enum Code: String, Codable, Sendable {
        case unimplemented, badRequest, unknownOperation, unsupportedVersion
        case denied, notFound, conflict, cancelled, timeout
        case backendUnavailable, unavailable, `internal`
    }

    public struct Reason: RawRepresentable, Codable, Hashable, Sendable {
        public var rawValue: String
        public init(rawValue: String) {
            self.rawValue = rawValue
        }

        public static let notAPreset = Reason(rawValue: "notAPreset")
        public static let authenticationRequired = Reason(rawValue: "authenticationRequired")
    }

    public var code: Code
    public var message: String
    public var reason: Reason?

    public init(_ code: Code, _ message: String = "", reason: Reason? = nil) {
        self.code = code; self.message = message; self.reason = reason
    }

    public static func unimplemented(_ operation: AppOperation) -> ApelinError {
        ApelinError(.unimplemented, "\(operation.rawValue) is not implemented yet")
    }

    public var description: String {
        message.isEmpty ? code.rawValue : "\(code.rawValue): \(message)"
    }
}

public struct HelloRequest: OperationRequest {
    public typealias Response = HelloResponse
    public static let operation = AppOperation.hello
    public init() {}
}

public struct HelloResponse: Codable, Sendable, Equatable {
    public var installRoot: String
    public var protocolVersion: Int64
    public var operations: [AppOperation]

    public init(installRoot: String, protocolVersion: Int64 = Wire.protocolVersion, operations: [AppOperation] = AppOperation.allCases) {
        self.installRoot = installRoot; self.protocolVersion = protocolVersion; self.operations = operations
    }
}

public extension ApelinService {
    func hello() async throws -> HelloResponse {
        try await send(HelloRequest())
    }
}
