import ApelinCore
import Foundation

public protocol ApelinTransport: Sendable {
    func call(_ request: WireRequest, descriptors: [OwnedDescriptor]) async throws -> (WireReply, [OwnedDescriptor])
}

public struct ApelinService: Sendable {
    public let transport: any ApelinTransport

    public init(transport: any ApelinTransport) {
        self.transport = transport
    }

    public func send<R: OperationRequest>(_ request: R, descriptors: [OwnedDescriptor] = []) async throws -> R.Response {
        try await sendReturningDescriptors(request, descriptors: descriptors).0
    }

    public func sendReturningDescriptors<R: OperationRequest>(
        _ request: R,
        descriptors: [OwnedDescriptor] = [],
    ) async throws -> (R.Response, [OwnedDescriptor]) {
        let (reply, returned) = try await transport.call(WireRequest(request), descriptors: descriptors)
        switch reply.result {
        case let .failure(error): throw error
        case let .success(payload):
            do { return try (JSONCoding.decode(R.Response.self, from: payload), returned) }
            catch { throw ApelinError(.internal, "\(R.operation.rawValue) reply does not decode: \(error)") }
        }
    }

    func sendOpeningDescriptor<R: OperationRequest>(_ request: R, slot: (R.Response) -> DescriptorSlot) async throws -> (R.Response, OwnedDescriptor?) {
        let (response, descriptors) = try await sendReturningDescriptors(request)
        let index = slot(response).index
        return (response, descriptors.indices.contains(index) ? descriptors[index] : nil)
    }

    public func sendUntyped(
        _ operation: AppOperation,
        request: JSONValue,
        descriptors: [OwnedDescriptor] = [],
    ) async throws -> (JSONValue, [OwnedDescriptor]) {
        try await sendUntyped(operation.requestType, request: request, descriptors: descriptors)
    }

    private func sendUntyped<R: OperationRequest>(_: R.Type, request: JSONValue, descriptors: [OwnedDescriptor]) async throws -> (JSONValue, [OwnedDescriptor]) {
        let typed: R
        do { typed = try request.decode(R.self) }
        catch { throw ApelinError(.badRequest, "\(R.operation.rawValue) request: \(error)") }
        let (response, returned) = try await sendReturningDescriptors(typed, descriptors: descriptors)
        return try (JSONValue(encoding: response), returned)
    }

    public func attach(_ handle: TaskHandle, afterSeq: EventSeq, waitMilliseconds: Int = 20000) async throws -> TaskEventBatch {
        guard let type = handle.attachOperation.requestType as? any TaskAttachRequest.Type else {
            throw ApelinError(.badRequest, "\(handle.attachOperation.rawValue) is not an attach")
        }
        return try await attach(type, taskID: handle.taskID, afterSeq: afterSeq, waitMilliseconds: waitMilliseconds)
    }

    private func attach<R: TaskAttachRequest>(_: R.Type, taskID: TaskID, afterSeq: EventSeq, waitMilliseconds: Int) async throws -> TaskEventBatch {
        try await send(R(taskID: taskID, afterSeq: afterSeq, waitMilliseconds: waitMilliseconds))
    }

    public func events(of handle: TaskHandle, afterSeq: EventSeq = .start) -> AsyncThrowingStream<TaskEvent, Error> {
        AsyncThrowingStream { continuation in
            let poller = Task {
                var cursor = afterSeq
                do {
                    while !Task.isCancelled {
                        let batch = try await attach(handle, afterSeq: cursor)
                        for event in batch.events where event.seq > cursor {
                            continuation.yield(event)
                            cursor = event.seq
                        }
                        if batch.finished {
                            break
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in poller.cancel() }
        }
    }
}
