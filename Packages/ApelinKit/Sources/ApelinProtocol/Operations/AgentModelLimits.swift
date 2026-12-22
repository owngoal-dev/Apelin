import Foundation

public struct AgentModelLimits: Codable, Sendable, Hashable {
    public var contextWindow: Int?
    public var maxOutputTokens: Int?
    public var reasoning: Bool?
    /// Whether images are sent to the model; nil follows what the provider says of it.
    public var images: Bool?

    public static let contextWindowRange = 1024 ... 10_000_000
    public static let maxOutputRange = 1 ... 1_000_000
    public static let smallContextWindow = 64000
    public static let smallMaxOutput = 1024
    public static let automaticOutputShare = 4

    public init(contextWindow: Int? = nil, maxOutputTokens: Int? = nil, reasoning: Bool? = nil, images: Bool? = nil) {
        self.contextWindow = contextWindow; self.maxOutputTokens = maxOutputTokens; self.reasoning = reasoning; self.images = images
    }

    public var isAutomatic: Bool {
        contextWindow == nil && maxOutputTokens == nil && reasoning == nil && images == nil
    }

    public static func automaticOutput(_ automatic: Int?, window: Int?) -> Int? {
        guard let automatic, let window else { return automatic }
        return min(automatic, max(1, window / automaticOutputShare))
    }

    public enum Problem: Sendable, Hashable { case contextWindowOutOfRange, maxOutputOutOfRange, outputNotBelowWindow }
    public enum Warning: Sendable, Hashable { case smallContextWindow, outputTakesMostOfWindow, smallMaxOutput }

    public func problems(automaticWindow: Int? = nil) -> [Problem] {
        var problems: [Problem] = []
        if let contextWindow, !Self.contextWindowRange.contains(contextWindow) {
            problems.append(.contextWindowOutOfRange)
        }
        if let maxOutputTokens, !Self.maxOutputRange.contains(maxOutputTokens) {
            problems.append(.maxOutputOutOfRange)
        }
        if let maxOutputTokens, let window = contextWindow ?? automaticWindow, maxOutputTokens >= window {
            problems.append(.outputNotBelowWindow)
        }
        return problems
    }

    public func warnings(automaticWindow: Int? = nil) -> [Warning] {
        var warnings: [Warning] = []
        if let contextWindow, contextWindow < Self.smallContextWindow {
            warnings.append(.smallContextWindow)
        }
        if let maxOutputTokens, let window = contextWindow ?? automaticWindow, maxOutputTokens < window, maxOutputTokens > window / 2 {
            warnings.append(.outputTakesMostOfWindow)
        }
        if let maxOutputTokens, maxOutputTokens < Self.smallMaxOutput {
            warnings.append(.smallMaxOutput)
        }
        return warnings
    }

    public var sanitized: AgentModelLimits? {
        var limits = self
        if let window = contextWindow, !Self.contextWindowRange.contains(window) {
            limits.contextWindow = nil
        }
        if let output = maxOutputTokens, !Self.maxOutputRange.contains(output) {
            limits.maxOutputTokens = nil
        }
        if let output = limits.maxOutputTokens, let window = limits.contextWindow, output >= window {
            limits.maxOutputTokens = nil
        }
        return limits.isAutomatic ? nil : limits
    }
}

public enum AgentContextBudget {
    public static let automaticCompaction = 0.75
    public static let suggestions = [50, 60, 70]
    public static let compactionFloor = 25
}
