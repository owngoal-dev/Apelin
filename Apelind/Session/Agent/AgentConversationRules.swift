import ApelinCore
import ApelinProtocol
import Foundation

/// Host-enforced rules for agent-to-agent conversations across projects.
enum AgentConversationRules {
    static let maximumTitleLength = 80
    static let otherProjectDetail = "otherProject"

    static func childOpen(_ open: AgentOpenRequest, opener: AgentSessionTable.Entry, target: ResolvedProject) throws -> AgentOpenRequest {
        guard !target.isTemporary else {
            throw ApelinError(.denied, "an agent opens conversations only in a project; name one with its projectID or folder")
        }
        guard opener.depth < AgentConversations.maximumDepth else {
            throw ApelinError(.denied, "a conversation another agent opened \(opener.depth) deep cannot open more; do the work here")
        }
        guard let prompt = open.prompt, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ApelinError(.badRequest, "a conversation an agent opens starts with a prompt")
        }
        return AgentOpenRequest(
            projectID: target.id,
            projectName: target.name,
            provider: open.provider,
            model: open.model,
            approvalMode: opener.mode,
            asksBeforeScreen: opener.asksBeforeScreen,
            reasoningEffort: open.reasoningEffort,
            serviceTier: open.serviceTier,
            modelLimits: open.modelLimits,
            prompt: prompt,
            title: title(open.title),
        )
    }

    static func childPrompt(
        _ prompt: AgentPromptRequest,
        sender: AgentSessionTable.Entry,
        target: AgentSessionTable.Entry?,
        descriptorCount: Int,
    ) throws -> AgentPromptRequest {
        guard descriptorCount == 0, prompt.attachments?.isEmpty ?? true else {
            throw ApelinError(.badRequest, "a message from another conversation carries no files")
        }
        guard let target else { throw ApelinError(.notFound, "no conversation \(prompt.sessionID)") }
        guard target.sessionID != sender.sessionID else {
            throw ApelinError(.badRequest, "a conversation does not send messages to itself")
        }
        guard !target.project.isTemporary else {
            throw ApelinError(.denied, "conversation \(target.sessionID) is a temporary chat, which takes messages only from the user")
        }
        guard !prompt.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ApelinError(.badRequest, "the message is empty")
        }
        let switchesModel = prompt.provider != nil || prompt.model != nil
            || prompt.reasoningEffort != nil || prompt.serviceTier != nil || prompt.modelLimits != nil
        if switchesModel {
            guard prompt.provider != nil, let model = prompt.model, !model.isEmpty else {
                throw ApelinError(.badRequest, "switching a conversation's model requires both provider and model")
            }
        }
        return AgentPromptRequest(
            sessionID: target.sessionID,
            text: prompt.text,
            provider: switchesModel ? prompt.provider : nil,
            model: switchesModel ? prompt.model : nil,
            reasoningEffort: switchesModel ? prompt.reasoningEffort : nil,
            serviceTier: switchesModel ? prompt.serviceTier : nil,
            modelLimits: switchesModel ? prompt.modelLimits : nil,
            fromSessionID: sender.sessionID,
        )
    }

    static func appPrompt(_ prompt: AgentPromptRequest) -> AgentPromptRequest {
        var prompt = prompt
        prompt.fromSessionID = nil
        return prompt
    }

    static func mayStop(_ target: AgentSessionTable.Entry?, caller: AgentSessionTable.Entry, sessionID: String) throws {
        guard let target else { throw ApelinError(.notFound, "no conversation \(sessionID)") }
        guard target.parentSessionID == caller.sessionID else {
            throw ApelinError(.denied, "an agent stops only the conversations it opened")
        }
    }

    static func mayRead(_ taskID: TaskID, target: AgentSessionTable.Entry?, caller: AgentSessionTable.Entry, reachable: Bool = false) throws {
        guard let target else { throw ApelinError(.denied, "task \(taskID) is not a conversation of this project") }
        try mayReach(target.project, caller: caller, reachable: reachable)
    }

    static func mayReach(_ project: ResolvedProject, caller: AgentSessionTable.Entry, reachable: Bool) throws {
        guard project != caller.project else { return }
        guard !project.isTemporary else { throw ApelinError(.denied, "a temporary chat's conversations are the user's alone") }
        guard !caller.mode.asks || reachable else {
            throw ApelinError(.denied, "approval required: the user has not let this conversation reach the project \(project.name)")
        }
    }

    static func coversOpen(_ open: AgentOpenRequest, target: ResolvedProject, asked: JSONValue) -> Bool {
        guard let detail = AgentApprovals.detail(asked, tool: .conversationCreate, key: otherProjectDetail),
              detail["action"]?.stringValue == "create"
        else { return false }
        return detail["projectID"]?.stringValue == target.id && detail["text"]?.stringValue == open.prompt
    }

    static func coversSend(_ prompt: AgentPromptRequest, target: AgentSessionTable.Entry, asked: JSONValue) -> Bool {
        guard let detail = AgentApprovals.detail(asked, tool: .conversationSend, key: otherProjectDetail),
              detail["action"]?.stringValue == "send"
        else { return false }
        return detail["projectID"]?.stringValue == target.project.id
            && detail["sessionID"]?.stringValue == target.sessionID
            && detail["text"]?.stringValue == prompt.text
    }

    static func openedEvent(
        sessionID: String, task: TaskHandle, title: String?, prompt: String, project: ResolvedProject? = nil,
        provider: AgentProvider? = nil, model: String? = nil,
        reasoningEffort: AgentReasoningEffort? = nil, serviceTier: AgentServiceTier? = nil,
    ) -> JSONValue {
        var payload: [String: JSONValue] = [
            "sessionID": .string(sessionID),
            "task": .object(["taskID": .string(task.taskID.rawValue), "kind": .string(task.kind.rawValue)]),
            "prompt": .string(prompt),
        ]
        if let title {
            payload["title"] = .string(title)
        }
        if let project, !project.isTemporary {
            payload["projectID"] = .string(project.id)
            payload["projectName"] = .string(project.name)
        }
        if let provider {
            payload["provider"] = .string(provider.rawValue)
        }
        if let model, !model.isEmpty {
            payload["model"] = .string(model)
        }
        if let reasoningEffort {
            payload["reasoningEffort"] = .string(reasoningEffort.rawValue)
        }
        if let serviceTier {
            payload["serviceTier"] = .string(serviceTier.rawValue)
        }
        return .object(payload)
    }

    static func title(_ text: String?) -> String? {
        guard let text else { return nil }
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : String(trimmed.prefix(maximumTitleLength))
    }
}
