import enum ApelinProtocol.AgentContextBudget
import struct ApelinProtocol.AgentModelLimits
import enum ApelinProtocol.AgentProvider
import enum ApelinProtocol.AgentToolName
import struct ApelinToolCore.ToolManifestPolicy
import Foundation
import KWWKAgent
import KWWKAI

/// Immutable session settings filled by the host from app preferences and the project record.
struct AgentSessionConfiguration: Sendable {
    var id: String = UUID().uuidString
    var project: ProjectIdentity
    var temporaryID: String?
    var provider: ProviderConfiguration
    var agentProvider: AgentProvider?
    var approval: ApprovalPolicy
    var dataRoot: ApelinDataRoot = .current
    var thinking: ThinkingLevel = .off
    var serviceTier: ServiceTier?
    var modelLimits: AgentModelLimits?
    var maxTurns: Int?
    var installRoot: String?
    var systemState: SystemStateSource = .device
    var network: NetworkPath = .system
    var hostRestarted = false
    var toolExtensionPolicy = ToolManifestPolicy()
}

extension AgentModelLimits {
    /// Applies user context window, max output, reasoning, and image overrides to `model` (#68, #91, #121),
    /// capping automatic output at a quarter of a custom window, sending explicit output limits on
    /// wires that omit automatic ones, and enabling `reasoning_effort` on OpenAI-completions hosts
    /// where URL heuristics would otherwise suppress it. A model whose map rules out every level (Trae,
    /// Raccoon) drops it once the user asks for levels, or each choice would clamp to off. Without
    /// `.image` in its input, kwwk sends a line of text in place of each picture.
    func applied(to model: Model) -> Model {
        var model = model
        if let window = contextWindow {
            model.contextWindow = window
            if maxOutputTokens == nil, model.maxTokens > 0, let capped = Self.automaticOutput(model.maxTokens, window: window) {
                model.maxTokens = capped
            }
        }
        if let output = maxOutputTokens {
            model.maxTokens = output
            var compat = model.compat ?? ModelCompat()
            compat.omitsAutomaticOutputLimit = false
            model.compat = compat
        }
        if let reasoning {
            model.reasoning = reasoning
            if reasoning, model.api == "openai-completions", model.compat?.supportsReasoningEffort == nil {
                var compat = model.compat ?? ModelCompat()
                compat.supportsReasoningEffort = true
                model.compat = compat
            }
            if reasoning, supportedThinkingLevels(model).allSatisfy({ $0 == .off }) {
                model.thinkingLevelMap = nil
            }
        }
        if let images, images != model.input.contains(.image) {
            model.input = images ? model.input + [.image] : model.input.filter { $0 != .image }
        }
        return model
    }

    static func automatic(of model: Model) -> AgentModelLimits {
        AgentModelLimits(
            contextWindow: model.contextWindow > 0 ? model.contextWindow : nil,
            maxOutputTokens: OutputTokenPolicy.automaticLimit(for: model),
            images: model.input.contains(.image),
        )
    }
}

/// Emits one-shot `<context-usage>` tool-result notes as usage crosses `AgentContextBudget.suggestions`,
/// resetting thresholds whenever usage drops back below them (e.g. after compaction).
struct ContextNote {
    private(set) var told = 0
    static let tag = "context-usage"
    static let automaticPercent = Int((AgentContextBudget.automaticCompaction * 100).rounded())

    mutating func note(percent: Int) -> String? {
        told = AgentContextBudget.suggestions.last { $0 <= percent && $0 <= told } ?? 0
        guard percent < Self.automaticPercent,
              let due = AgentContextBudget.suggestions.last(where: { $0 <= percent }), due > told
        else { return nil }
        told = due
        return Self.text(percent: percent)
    }

    static func text(percent: Int) -> String {
        let tool = AgentToolName.conversationCompact.rawValue
        return "\n\n<\(tag)>The context is \(percent)% full. At a good stopping point, consider calling \(tool) to save space; at \(automaticPercent)% Apelin compacts it automatically.</\(tag)>"
    }

    static func removing(_ note: String, from content: [ToolResultBlock]) -> [ToolResultBlock] {
        guard case let .text(last)? = content.last, last.text == note else { return content }
        return Array(content.dropLast())
    }

    static func percent(_ usage: AgentContextUsage) -> Int {
        usage.window > 0 ? Int((Double(usage.tokens) * 100 / Double(usage.window)).rounded(.down)) : 0
    }
}
