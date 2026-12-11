import ApelinCore
import ApelinProtocol
import ApelinToolHost
import Darwin
import Foundation

/// Runs validated agent tool extensions as mobile, scoped to their opening caller, with host-copied attachments.
actor ToolHostSessions {
    struct Session {
        let extensionID: String
        let owner: Caller
        let client: ToolHostClient
        let manifest: ToolManifest
    }

    static let maximumSessions = 16
    private static let maximumAttachmentFieldBytes = 255
    private static let hostVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1"

    private let installRoot: String
    private let home: String
    private let copies: AttachmentCopies
    private var sessions: [String: Session] = [:]
    private var opening = 0

    init(installRoot: String, home: String, attachments: URL) {
        self.installRoot = installRoot
        self.home = home
        copies = AttachmentCopies(directory: attachments)
        copies.sweep()
    }

    var count: Int {
        sessions.count
    }

    func open(_ request: ToolHostOpenRequest, caller: Caller) async throws -> ToolHostOpenResponse {
        sweep()
        guard sessions.count + opening < Self.maximumSessions else {
            throw ApelinError(.unavailable, "too many tool extension sessions are open")
        }
        opening += 1
        defer { opening -= 1 }
        guard ToolManifestValidator.isValidID(request.id) else {
            throw ApelinError(.badRequest, "not an extension ID: \(request.id)")
        }
        let validated: ValidatedToolManifest
        do { validated = try ToolManifestValidator.validate(installRoot: installRoot, id: request.id) }
        catch let error as ToolManifestError { throw ApelinError(.denied, "the extension's manifest was refused: \(error.reason)") }

        let environment = [
            "HOME": home,
            "PATH": "\(bootstrapPath("/usr/bin", installRoot: installRoot)):\(bootstrapPath("/bin", installRoot: installRoot)):/usr/bin:/bin",
            "TMPDIR": home + "/tmp",
            "DISABLE_TWEAKS": "1",
        ]
        let client = ToolHostClient(
            validated: validated,
            environment: environment,
            host: ToolPeer(name: "apelin", version: Self.hostVersion),
            runAs: geteuid() == 0 ? .mobile : nil,
            logHandler: { NSLog("apelind-session: agent tool %@: %@", request.id, $0) },
        )
        do { try await client.start() }
        catch { _ = await client.terminate(); throw ApelinError(.unavailable, "the extension did not start: \(error)") }

        let id = UUID().uuidString.lowercased()
        sessions[id] = Session(extensionID: request.id, owner: caller, client: client, manifest: validated.manifest)
        return ToolHostOpenResponse(sessionID: id, tools: validated.manifest.tools.map(Self.describe))
    }

    func call(_ request: ToolHostCallRequest, descriptors: [OwnedDescriptor], caller: Caller) async throws -> (ToolHostCallResponse, [OwnedDescriptor]) {
        let session = try owned(request.sessionID, by: caller)
        guard session.manifest.tool(named: request.tool) != nil else {
            throw ApelinError(.badRequest, "\(session.extensionID) declares no tool \(request.tool)")
        }
        let arguments = try Self.convert(request.arguments)
        let limits = session.client.configuration.limits
        let maxAttachments = min(limits.maxAttachmentsPerFrame, ToolHostCallRequest.maximumAttachments)
        let maxBytes = min(limits.maxAttachmentBytes, ToolHostCallRequest.maximumAttachmentBytes)
        let outgoing = try outgoingFiles(request.attachments, descriptors: descriptors, maximumAttachments: maxAttachments, maximumBytes: maxBytes)
        switch await session.client.call(tool: request.tool, arguments: arguments, attachments: outgoing, timeout: request.timeoutSeconds) {
        case let .success(result):
            var attachments: [ToolHostAttachment] = []
            var returned: [OwnedDescriptor] = []
            for item in result.content {
                guard case let .file(file) = item else { continue }
                do {
                    let copy = try copies.copy(file.descriptor, maximumBytes: maxBytes)
                    attachments.append(ToolHostAttachment(
                        descriptor: DescriptorSlot(index: returned.count),
                        name: file.name, mimeType: file.mimeType, byteCount: copy.byteCount, sha256: copy.sha256,
                    ))
                    returned.append(copy.descriptor)
                } catch let error as ApelinError {
                    return (Self.errorResponse(text: result.text, code: ToolErrorCode.attachmentRejected.rawValue, message: error.message), [])
                }
            }
            return (ToolHostCallResponse(text: result.text, attachments: attachments), returned)
        case let .failure(failure):
            return (Self.errorResponse(text: "", code: failure.code.rawValue, message: failure.message), [])
        }
    }

    func close(_ request: ToolHostCloseRequest, caller: Caller) async throws -> Acknowledged {
        let session = try owned(request.sessionID, by: caller)
        sessions[request.sessionID] = nil
        _ = await session.client.terminate()
        return Acknowledged()
    }

    func closeAll(ownedBy caller: Caller) async {
        for (id, session) in sessions where session.owner == caller {
            sessions[id] = nil
            _ = await session.client.terminate()
        }
    }

    func stopAll() async {
        for session in sessions.values {
            _ = await session.client.terminate()
        }
        sessions.removeAll()
    }

    // MARK: Private

    private static func errorResponse(text: String, code: String, message: String) -> ToolHostCallResponse {
        ToolHostCallResponse(text: text, error: .object(["code": .string(code), "message": .string(message)]))
    }

    private func outgoingFiles(_ slots: [ToolHostAttachmentSlot], descriptors: [OwnedDescriptor], maximumAttachments: Int, maximumBytes: Int) throws -> [ToolOutgoingAttachment] {
        guard slots.count <= maximumAttachments else { throw ApelinError(.badRequest, "a call carries at most \(maximumAttachments) attachments") }
        var used = Set<Int>()
        return try slots.map { slot in
            guard descriptors.indices.contains(slot.descriptor.index), used.insert(slot.descriptor.index).inserted else {
                throw ApelinError(.badRequest, "attachment slot \(slot.descriptor.index) names a descriptor this request does not carry, or one another slot already names")
            }
            for (field, value) in [("argument", slot.argument), ("mimeType", slot.mimeType), ("name", slot.name)] {
                guard let value else { continue }
                guard !value.isEmpty, value.utf8.count <= Self.maximumAttachmentFieldBytes, !ApelinCore.CanonicalPath.containsNUL(value) else {
                    throw ApelinError(.badRequest, "an attachment's \(field) must be 1–\(Self.maximumAttachmentFieldBytes) bytes with no NUL")
                }
            }
            let copy = try copies.copy(descriptors[slot.descriptor.index].rawValue, maximumBytes: maximumBytes)
            do {
                return try ToolOutgoingAttachment(duplicating: copy.descriptor.rawValue, argument: slot.argument, mimeType: slot.mimeType, name: slot.name)
            } catch {
                throw ApelinError(.unavailable, "the attachment copy cannot be passed on: \(error)")
            }
        }
    }

    private func owned(_ id: String, by caller: Caller) throws -> Session {
        sweep()
        guard let session = sessions[id], session.owner == caller else { throw ApelinError(.notFound, "no tool session \(id)") }
        return session
    }

    private func sweep() {
        sessions = sessions.filter { $0.value.client.exitStatus == nil }
    }

    private static func describe(_ tool: ApelinToolCore.ToolDescriptor) -> ApelinProtocol.ToolDescriptor {
        let risk: ApelinProtocol.ToolRisk = switch tool.risk {
        case .readOnly: .readOnly
        case .writeProject: .writesProject
        case .system: .system
        }
        let schema = (try? JSONCoding.decode(ApelinCore.JSONValue.self, from: JSONEncoder().encode(tool.parameters))) ?? .object([:])
        return ApelinProtocol.ToolDescriptor(name: tool.name, summary: tool.description, schema: schema, risk: risk)
    }

    private static func convert(_ value: ApelinCore.JSONValue) throws -> ApelinToolCore.JSONValue {
        do { return try JSONDecoder().decode(ApelinToolCore.JSONValue.self, from: JSONCoding.encode(value)) }
        catch { throw ApelinError(.badRequest, "the arguments are not JSON the extension takes") }
    }
}
