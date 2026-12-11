import ApelinProtocol
import Foundation
import KWWKAgent
import KWWKAI

/// Another conversation of the project, as a message it sent names it.
struct ConversationSender: Sendable, Hashable {
    var sessionID: String
    var title: String?

    var prefix: String {
        let name = title.map { "“\($0)” (\(sessionID))" } ?? sessionID
        return "[Message from conversation \(name), another agent working in this project, not from the user]"
    }
}

/// Extracts plain-text history/turn summaries from kwwk's compaction recap message.
enum CompactionRecap {
    private static let sections = ["history", "current-turn-prefix"]

    static func summary(of messages: [Message]) -> String? {
        guard case let .user(recap)? = messages.first, recap.source == .compaction else { return nil }
        let text = recap.content.compactMap {
            if case let .text(c) = $0 {
                c.text
            } else {
                nil
            }
        }.joined(separator: "\n")
        let summaries = sections.compactMap { section(named: $0, in: text) }
        let summary = (summaries.isEmpty ? text : summaries.joined(separator: "\n\n")).trimmingCharacters(in: .whitespacesAndNewlines)
        return summary.isEmpty ? nil : summary
    }

    private static func section(named name: String, in text: String) -> String? {
        guard let open = text.range(of: "<\(name)>"),
              let close = text.range(of: "</\(name)>", range: open.upperBound ..< text.endIndex)
        else { return nil }
        let content = String(text[open.upperBound ..< close.lowerBound])
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return content.isEmpty ? nil : content
    }
}

/// Native compaction wrapper: falls back to kwwk summary when Anthropic returns no summary,
/// and settles spent-allowance failures so native retry gives up immediately.
enum NativeCompactionFallback {
    static func compact(_ native: @escaping NativeCompactionFn = compactNative) -> NativeCompactionFn {
        { model, context, instructions, options in
            do { return try await native(model, context, instructions, options) }
            catch let error where returnedNoSummary(error) { return nil }
            catch {
                let failure = ProviderFailure.capture(error)
                let settled = SpentAllowance.settled(failure)
                throw settled == failure ? error : settled
            }
        }
    }

    static func returnedNoSummary(_ error: any Error) -> Bool {
        guard let failure = error as? ProviderFailure else { return false }
        return failure.httpStatus == nil && failure.transportDomain == nil && failure.transportCode == nil
            && failure.providerCode == nil && [.unknown, .invalidRequest].contains(failure.category) && !failure.isRetryable
    }

    static var configuration: AgentContextCompactionConfig {
        AgentContextCompactionConfig(nativeCompaction: compact())
    }
}

/// Throttled output-token counter for the app's `received` event.
struct OutputTally {
    static let interval: TimeInterval = 0.25
    private var ended = 0
    private var streaming = 0.0
    private var recorded: Int?
    private var recordedAt = Date.distantPast

    var total: Int {
        ended + Int(streaming.rounded())
    }

    mutating func startMessage() {
        streaming = 0
    }

    mutating func add(_ delta: String) {
        streaming += TokenEstimate.tokens(in: delta)
    }

    mutating func endMessage(reported: Int) {
        ended += reported > 0 ? reported : Int(streaming.rounded())
        streaming = 0
    }

    mutating func take(at now: Date, messageEnded: Bool = false) -> Int? {
        let total = total
        guard total > 0, total != recorded, messageEnded || now.timeIntervalSince(recordedAt) >= Self.interval else { return nil }
        recorded = total
        recordedAt = now
        return total
    }
}

/// Migrates transcripts recorded before tools were renamed to current `AgentToolName` values.
enum LegacyToolNames {
    static func migrate(_ messages: [Message]) -> [Message] {
        messages.map { message in
            switch message {
            case var .assistant(a):
                a.content = a.content.map { block in
                    guard case var .toolCall(c) = block else { return block }
                    c.name = current(c.name)
                    return .toolCall(c)
                }
                return .assistant(a)
            case var .toolResult(r):
                r.toolName = current(r.toolName)
                return .toolResult(r)
            case var .system(s):
                s.toolsAdded = s.toolsAdded?.map { var t = $0; t.name = current(t.name); return t }
                s.toolsRemoved = s.toolsRemoved?.map(current)
                return .system(s)
            case .user: return message
            }
        }
    }

    private static func current(_ name: String) -> String {
        AgentToolName.legacyNames[name]?.rawValue ?? name
    }
}

/// Maps kwwk's `ProviderFailure` to `ApelinError.Reason` for the app's error banner (#67, #68).
enum FailureReason {
    private static let offlineCodes = [NSURLErrorNotConnectedToInternet, NSURLErrorDataNotAllowed, NSURLErrorInternationalRoamingOff]
    private static let contextTooLarge = [
        "context is too large and compaction failed",
        "context is too large and could not be compacted",
        "input token budget even after compaction",
    ]

    static func of(_ failure: ProviderFailure, hasRoute: Bool) -> ApelinError.Reason? {
        if SpentAllowance.isSpent(failure) {
            return .quota
        }
        if failure.httpStatus == nil, failure.providerCode == nil, contextTooLarge.contains(where: failure.message.contains) {
            return .contextOverflow
        }
        switch failure.category {
        case .transport:
            let offline = failure.transportDomain == NSURLErrorDomain && offlineCodes.contains(failure.transportCode ?? 0)
            return offline || !hasRoute ? .offline : .network
        case .timeout: return hasRoute ? .timeout : .offline
        case .authentication: return .authentication
        case .quota: return .quota
        case .rateLimit: return .rateLimit
        case .server: return .server
        case .contextOverflow: return .contextOverflow
        case .invalidRequest: return NetworkRecovery.isFailedHandshake(failure) ? .network : nil
        case .cancelled, .refusal, .unknown: return nil
        }
    }

    static func of(_ error: any Error, hasRoute: Bool) -> ApelinError.Reason? {
        of(ProviderFailure.capture(error), hasRoute: hasRoute)
    }
}
