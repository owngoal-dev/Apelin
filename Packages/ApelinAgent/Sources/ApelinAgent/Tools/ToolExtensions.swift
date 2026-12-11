import struct ApelinProtocol.AgentAttachment
import enum ApelinProtocol.AgentToolName
import struct ApelinProtocol.ApelinError
import ApelinToolCore
import Foundation
import KWWKAgent
import KWWKAI

// ApelinToolCore defines its own JSONValue and ToolDescriptor; spell both modules explicitly here.

struct OfferedToolExtension: Sendable, Hashable {
    var id: String
    var name: String
    var version: String
    var tools: [ApelinToolCore.ToolDescriptor]

    var origin: String {
        "From \(name) \(version), an agent tool extension: it runs in its own process as mobile, outside the project, so give it absolute paths."
    }

    var definitions: [(tool: ExtensionTool, description: String, parameters: KWWKAI.JSONValue)] {
        tools.map { tool in
            var schema = Self.value(tool.parameters)
            if case var .object(fields) = schema, fields["properties"] == nil {
                fields["properties"] = .object([:])
                schema = .object(fields)
            }
            let callable = ExtensionTool(
                name: tool.name, extensionID: id, extensionName: name, extensionVersion: version,
                timeoutSeconds: tool.timeoutSeconds,
                required: Set(tool.parameters["required"]?.arrayValue?.compactMap(\.stringValue) ?? []),
            )
            return (callable, "\(tool.description)\n\n\(origin)", ToolReason.adding(to: schema))
        }
    }

    /// Converts ApelinToolCore JSON to kwwk JSON, keeping whole numbers as `.int` for schema bounds.
    static func value(_ json: ApelinToolCore.JSONValue) -> KWWKAI.JSONValue {
        switch json {
        case .null: .null
        case let .bool(flag): .bool(flag)
        case let .number(n): Int(exactly: n).map(KWWKAI.JSONValue.int) ?? .double(n)
        case let .string(text): .string(text)
        case let .array(items): .array(items.map(value))
        case let .object(fields): .object(fields.mapValues(value))
        }
    }
}

struct ExtensionTool: Sendable, Hashable {
    var name: String
    var extensionID: String
    var extensionName: String
    var extensionVersion: String
    var timeoutSeconds: Double?
    var required: Set<String>
}

/// Filters installed agent tool extensions in deterministic id/manifest order for stable prompt caching.
struct ToolExtensionOffer: Sendable, Equatable {
    var extensions: [OfferedToolExtension] = []
    var leftOut: [String] = []

    static let none = ToolExtensionOffer()

    static func read(installRoot: String?, policy: ToolManifestPolicy) -> ToolExtensionOffer {
        guard let installRoot else { return .none }
        return offer(ToolManifestValidator.discover(installRoot: installRoot, policy: policy))
    }

    static func offer(_ discovered: [Result<ValidatedToolManifest, ToolManifestError>]) -> ToolExtensionOffer {
        var leftOut: [String] = [], manifests: [ValidatedToolManifest] = []
        for result in discovered {
            switch result {
            case let .success(validated): manifests.append(validated)
            case let .failure(error): leftOut.append("\(error.id): \(error.reason)")
            }
        }
        manifests.sort { $0.manifest.id < $1.manifest.id }

        func refusal(_ tool: ApelinToolCore.ToolDescriptor) -> String? {
            if !isProviderSafe(tool.name) {
                return "is not a name every model provider takes: lowercase letters, digits and single underscores, a letter first, at most 64"
            }
            if AgentToolName.canonical(tool.name) != nil {
                return "is the name of one of Apelin's own tools"
            }
            if tool.parameters["properties"]?[ToolReason.key] != nil {
                return "takes an argument named \(ToolReason.key), which every call carries for the user"
            }
            return nil
        }

        var declaring: [String: [String]] = [:]
        for validated in manifests {
            for tool in validated.manifest.tools where refusal(tool) == nil {
                declaring[tool.name, default: []].append(validated.manifest.id)
            }
        }
        var extensions: [OfferedToolExtension] = []
        for validated in manifests {
            let manifest = validated.manifest
            var tools: [ApelinToolCore.ToolDescriptor] = []
            for tool in manifest.tools {
                if let refusal = refusal(tool) {
                    leftOut.append("\(manifest.id): tool \(tool.name) \(refusal)")
                } else if let others = declaring[tool.name]?.filter({ $0 != manifest.id }), !others.isEmpty {
                    leftOut.append("\(manifest.id): tool \(tool.name) is declared by \(others.joined(separator: " and ")) as well")
                } else {
                    tools.append(tool)
                }
            }
            guard !tools.isEmpty else { continue }
            extensions.append(OfferedToolExtension(id: manifest.id, name: manifest.name, version: manifest.version, tools: tools))
        }
        return ToolExtensionOffer(extensions: extensions, leftOut: leftOut)
    }

    /// Provider-safe tool name: `[a-z][a-z0-9_]{0,63}`, no `__`, no trailing `_`.
    static func isProviderSafe(_ name: String) -> Bool {
        let bytes = Array(name.utf8), underscore = UInt8(ascii: "_")
        let letter: (UInt8) -> Bool = { $0 >= 0x61 && $0 <= 0x7A }
        let digit: (UInt8) -> Bool = { $0 >= 0x30 && $0 <= 0x39 }
        guard (1 ... 64).contains(bytes.count), letter(bytes[0]), bytes.last != underscore else { return false }
        return zip(bytes, bytes.dropFirst()).allSatisfy { prev, b in letter(b) || digit(b) || (b == underscore && prev != underscore) }
    }

    var tools: [ExtensionTool] {
        extensions.flatMap { $0.definitions.map(\.tool) }
    }

    func offers(_ name: String) -> Bool {
        extensions.contains { $0.tools.contains { $0.name == name } }
    }

    static func environmentLines(_ extensions: [OfferedToolExtension]) -> [String] {
        guard !extensions.isEmpty else { return [] }
        let header = "- Agent tool extensions, packages the user installs and removes with their package manager, whose tools are among yours. Each runs in its own process as mobile, outside the project, so give it absolute paths; their tools ask in Strict mode:"
        return [header] + extensions.map { "  - \($0.name) \($0.version) (\($0.id)): \($0.tools.map(\.name).joined(separator: ", "))." }
    }

    func logLeftOut() {
        for line in leftOut {
            NSLog("apelin-agent: agent tool extension not offered: %@", line)
        }
    }
}

/// Lazily opens and caches one host tool-extension session per extension ID until session close.
actor ToolExtensionSessions {
    private enum Entry { case opening(Task<String, Error>), open(String) }

    private let host: HostClient
    private var entries: [String: Entry] = [:]
    private var closed = false
    private static let closing = ConversationClosingError()

    init(host: HostClient) {
        self.host = host
    }

    func call(_ tool: ExtensionTool, arguments: KWWKAI.JSONValue) async throws -> ToolExtensionCallResponse {
        let id = try await session(for: tool.extensionID)
        do {
            return try await host.callToolExtension(sessionID: id, tool: tool.name, arguments: arguments, timeoutSeconds: tool.timeoutSeconds)
        } catch let error as ApelinError where error.code == .notFound {
            if case .open(id)? = entries[tool.extensionID] {
                entries[tool.extensionID] = nil
            }
            let reopened = try await session(for: tool.extensionID)
            return try await host.callToolExtension(sessionID: reopened, tool: tool.name, arguments: arguments, timeoutSeconds: tool.timeoutSeconds)
        }
    }

    func closeAll() async {
        closed = true
        let closing = entries
        entries = [:]
        for id in closing.keys.sorted() {
            if case let .open(session)? = closing[id] {
                try? await host.closeToolExtension(sessionID: session)
            }
        }
    }

    private func session(for extensionID: String) async throws -> String {
        guard !closed else { throw Self.closing }
        switch entries[extensionID] {
        case let .open(session)?: return session
        case let .opening(task)?:
            let session = try await task.value
            guard !closed else { throw Self.closing }
            return session
        case nil:
            let host = host
            let task = Task { try await host.openToolExtension(id: extensionID) }
            entries[extensionID] = .opening(task)
            let session: String
            do { session = try await task.value } catch {
                if case .opening(task)? = entries[extensionID] {
                    entries[extensionID] = nil
                }
                throw error
            }
            guard !closed else { try? await host.closeToolExtension(sessionID: session); throw Self.closing }
            entries[extensionID] = .open(session)
            return session
        }
    }
}

struct ToolExtensionError: Error, LocalizedError {
    var message: String
    var code: String
    var errorDescription: String? {
        message
    }

    init(_ tool: ExtensionTool, _ failure: ToolExtensionFailure) {
        message = "\(tool.extensionName) answered \(failure.code): \(failure.message)"
        code = failure.code
    }
}

extension ToolRunner {
    func runExtension(_ tool: ExtensionTool, arguments: KWWKAI.JSONValue, cancellation: CancellationHandle?) async throws -> AgentToolResult {
        let sessions = toolExtensions
        let response = try await Self.untilCancelled(cancellation) { try await sessions.call(tool, arguments: arguments) }
        if let failure = response.failure {
            throw ToolExtensionError(tool, failure)
        }
        var copies: [AgentAttachment] = [], images: [ToolResultBlock] = [], listed: [String] = []
        do {
            for file in response.files {
                let data = try Self.readExtensionFile(file)
                let copy = try FileShow.saveAttachment(data, name: file.name ?? "file", mimeType: file.mimeType, in: root)
                copies.append(copy)
                listed.append("- \(copy.path): \(copy.name), \(copy.mimeType), \(data.count) bytes")
                if let image = try? FileImage.read(data, frame: nil, name: copy.name) {
                    images.append(.image(ImageContent(data: image.data.base64EncodedString(), mimeType: image.mimeType)))
                }
            }
        } catch {
            FileShow.removeAttachments(copies, in: root)
            throw error
        }
        var parts = response.text.isEmpty ? [] : [response.text]
        if !listed.isEmpty {
            parts.append("Files it returned, shown to the user in this conversation and saved for file_read:\n" + listed.joined(separator: "\n"))
        }
        let text = parts.isEmpty ? "\(tool.name) answered with nothing." : parts.joined(separator: "\n\n")
        return AgentToolResult(content: [.text(TextContent(text: text))] + images, details: FileShow.details(copies))
    }

    private static func readExtensionFile(_ file: ToolExtensionFile) throws -> Data {
        defer { file.descriptor.close() }
        let limit = AgentSession.maximumAttachmentBytes
        let data = try FileHandle(fileDescriptor: file.descriptor.rawValue, closeOnDealloc: false).read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else {
            throw ToolArgumentError("\(file.name ?? "A file") the tool returned is over the \(limit >> 20) MB an attachment may be")
        }
        return data
    }
}
