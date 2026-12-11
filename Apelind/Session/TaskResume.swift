import ApelinCore
import ApelinProtocol
import Foundation

/// Resumes eligible app-initiated build and environment tasks across session-host restarts.
struct TaskResume: Sendable {
    static let maximumResumes = 2
    static let operations: Set<AppOperation> = [.buildStart, .toolchainSetup, .sdkImport, .gitClone, .transferExport]

    struct Plan: Codable, Equatable {
        var operation: AppOperation
        var request: JSONValue?
        var callerRole: WorkerRole?
        var callerInstance: String?
        var resumes: Int
        var refused: String?
    }

    typealias Dispatch = @Sendable (_ record: TaskRegistry.Record, _ request: WireRequest) async throws -> WireReply
    typealias Recheck = @Sendable (_ caller: Caller, _ request: WireRequest) async -> ApelinError?

    let registry: TaskRegistry
    let dispatch: Dispatch
    let recheck: Recheck

    init(registry: TaskRegistry, dispatch: @escaping Dispatch, recheck: @escaping Recheck = { _, _ in nil }) {
        self.registry = registry
        self.dispatch = dispatch
        self.recheck = recheck
    }

    static func plan(_ request: WireRequest, descriptorCount: Int, caller: Caller) -> JSONValue? {
        var plan = Plan(operation: request.operation, request: nil, resumes: 0)
        if case let .worker(role, instance) = caller {
            plan.callerRole = role
            plan.callerInstance = instance
        }
        if case .worker(.agent, _) = caller {
            plan.refused = "The agent session has ended."
        } else if request.operation == .toolchainRemove {
            plan.refused = "Package removal resumes separately. Wait for it to finish before trying again."
        } else if request.operation == .transferImport {
            plan.refused = "Imports cannot resume automatically. Open the file again; a toolchain already installed from it will be reused."
        } else if !operations.contains(request.operation) {
            plan.refused = "\(request.operation.rawValue) cannot resume automatically. Start the task again."
        } else if descriptorCount > 0 {
            plan.refused = "The task's open file was closed. Start the task again."
        } else if let payload = try? JSONCoding.decode(JSONValue.self, from: request.payload) {
            if carriesCredentials(payload) {
                plan.refused = "The request URL may contain credentials, so it was not saved. Start the task again."
            } else {
                plan.request = payload
            }
        } else {
            plan.refused = "The task request could not be saved. Start the task again."
        }
        return try? JSONValue(encoding: plan)
    }

    func resume(_ record: TaskRegistry.Record) async -> Bool {
        guard let value = record.resume, var plan = try? value.decode(Plan.self) else { return false }
        if record.cancelRequested {
            await registry.finish(record.id, .cancelled, message: "Cancelled before the background service stopped.")
            return true
        }
        if let refused = plan.refused {
            await registry.interrupt(record.id, message: "The background service stopped. This task could not resume: \(refused)")
            return true
        }
        guard plan.resumes < Self.maximumResumes else {
            await registry.interrupt(record.id, message: "The background service stopped \(plan.resumes + 1) times. Start the task again.")
            return true
        }
        guard let payload = plan.request, let body = try? JSONCoding.encode(payload) else { return false }
        plan.resumes += 1 // Persist incremented count before spawning to prevent crash loops.
        await registry.setResume(record.id, try? JSONValue(encoding: plan))
        await registry.append(record.id, kind: "resumed", payload: .object(["resumes": .number(Double(plan.resumes))]))
        let request = WireRequest(operation: plan.operation, payload: body)
        let caller: Caller = plan.callerRole.map { .worker($0, instance: plan.callerInstance) } ?? .app
        Task { await restart(record, request, caller: caller) }
        return true
    }

    private func restart(_ record: TaskRegistry.Record, _ request: WireRequest, caller: Caller) async {
        if let refusal = await recheck(caller, request) {
            await registry.finish(record.id, .failed, message: refusal.description)
            return
        }
        do {
            let reply = try await dispatch(record, request)
            if case let .failure(error) = reply.result {
                await registry.finish(record.id, .failed, message: error.description)
            }
        } catch {
            let failure = (error as? ApelinError) ?? ApelinError(.unavailable, String(describing: error))
            await registry.finish(record.id, .failed, message: failure.description)
        }
    }

    static func carriesCredentials(_ value: JSONValue) -> Bool {
        switch value {
        case let .string(text):
            guard text.contains(":"), let c = URLComponents(string: text), c.scheme != nil else { return false }
            return c.user != nil || c.password != nil || (c.host != nil && (c.query != nil || c.fragment != nil))
        case let .array(items): return items.contains(where: carriesCredentials)
        case let .object(members): return members.values.contains(where: carriesCredentials)
        default: return false
        }
    }
}
