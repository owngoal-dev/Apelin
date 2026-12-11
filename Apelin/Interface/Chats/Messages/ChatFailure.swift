import ApelinProtocol
import Foundation

/// User-facing title and guidance for an error recorded in a conversation.
struct ChatFailure: Hashable {
    var title: String
    var detail: String

    init(message: String, reason: ApelinError.Reason?) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        title = reason.flatMap(Self.title(for:)) ?? String(localized: "Something Went Wrong")
        detail = reason.flatMap(Self.advice(for:)) ?? (trimmed.isEmpty ? reason.flatMap(Self.fallback(for:)) ?? "" : trimmed)
    }

    static func title(for reason: ApelinError.Reason) -> String? {
        switch reason {
        case .offline: String(localized: "No Internet Connection")
        case .network: String(localized: "Unable to Reach Model Provider")
        case .timeout: String(localized: "Request Timed Out")
        case .authentication: String(localized: "Sign-In Not Accepted")
        case .quota: String(localized: "Usage Limit Reached")
        case .rateLimit: String(localized: "Too Many Requests")
        case .server: String(localized: "Model Provider Error")
        case .contextOverflow: String(localized: "Chat Too Long")
        case .unstopped: String(localized: "Did Not Stop in Time")
        default: nil
        }
    }

    private static func advice(for reason: ApelinError.Reason) -> String? {
        switch reason {
        case .offline: String(localized: "Connect to the internet, then send your message again.")
        case .network: String(localized: "Check your network or proxy, then send your message again.")
        case .timeout: String(localized: "The model provider did not answer in time. Send your message again.")
        case .authentication: String(localized: "Check this provider’s sign-in in Settings ▸ Model Providers.")
        case .contextOverflow: String(localized: "Compact the context or start a new chat, then send your message again.")
        case .unstopped: String(localized: "Apelin ended this reply. Send a message to continue.")
        default: nil
        }
    }

    private static func fallback(for reason: ApelinError.Reason) -> String? {
        switch reason {
        case .rateLimit, .server: String(localized: "Wait a moment, then send your message again.")
        default: nil
        }
    }

    var spoken: String {
        [title, detail].filter { !$0.isEmpty }.joined(separator: "\n")
    }
}
