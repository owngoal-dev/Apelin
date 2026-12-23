import Foundation
import KWWKAgent
import KWWKAI
import Network

/// Whether the device has a network route (`NWPathMonitor`).
struct NetworkPath: Sendable {
    var isSatisfied: @Sendable () -> Bool

    static var system: NetworkPath {
        let monitor = PathMonitor.shared
        return NetworkPath { monitor.isSatisfied }
    }
}

private final class PathMonitor: @unchecked Sendable {
    static let shared = PathMonitor()
    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    @objc private dynamic var unsatisfied = false

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in self?.update(unsatisfied: path.status == .unsatisfied) }
        monitor.start(queue: DispatchQueue(label: "wiki.qaq.apelin.agent.network-path"))
    }

    @objc dynamic var isSatisfied: Bool {
        lock.withLock { !unsatisfied }
    }

    @objc private dynamic func update(unsatisfied: Bool) {
        lock.withLock { self.unsatisfied = unsatisfied }
    }
}

/// Detects spent account/plan allowance (#67) that kwwk would otherwise retry as a burst rate limit.
enum SpentAllowance {
    private static let codes: Set<String> = ["quota_exceeded"]
    private static let words = [
        "quota_exceeded", "premium request", "monthly chat messages limit",
        "limit will reset", "limit exhausted", "package has expired", "plan has expired",
        "reached your usage limit", "reached your monthly", "reached your weekly", "reached your daily",
        "quota will reset", "quota will be refreshed",
        "per day", "per-day", "daily limit",
        "使用上限", "限额将在", "额度已用", "额度用尽", "额度已耗尽", "额度不足", "配额已用", "套餐已过期", "套餐已到期",
    ]
    private static let shortWindow = #"\b(?:per|a|each|/)\s?(?:second|sec|minute|min)\b|\b(?:rpm|tpm|rps)\b|每分钟|每秒"#

    static func isSpent(_ failure: ProviderFailure) -> Bool {
        switch failure.category {
        case .quota: return true
        case .rateLimit, .unknown:
            if codes.contains(failure.providerCode?.lowercased() ?? "") {
                return true
            }
            let text = [failure.providerCode, failure.message, failure.upstreamMessage].compactMap(\.self).joined(separator: " ").lowercased()
            guard text.range(of: shortWindow, options: .regularExpression) == nil else { return false }
            return words.contains(where: text.contains)
        default: return false
        }
    }

    static func settled(_ failure: ProviderFailure) -> ProviderFailure {
        guard failure.isRetryable, isSpent(failure) else { return failure }
        var settled = failure
        settled.shouldRetry = false
        return settled
    }

    static func stream(_ inner: @escaping StreamFn) -> StreamFn {
        NetworkRecovery.stream(path: NetworkPath { true }, inner: inner) { _ in }
    }
}

/// Single-pass `StreamFn` relay: journals failed attempts, marks spent allowance
/// non-retryable, waits for a network route on offline failures, and retries
/// transient TLS handshake drops before any content has streamed.
enum NetworkRecovery {
    enum Wait: Sendable { case route, handshake }

    struct Patience: Sendable {
        var pathWait: UInt64 = 30000
        var pathPoll: UInt64 = 100
        var secureConnectionPause: UInt64 = 1000
        var secureConnectionRetries = 2
        static let standard = Patience()
    }

    static func stream(
        path: NetworkPath,
        patience: Patience = .standard,
        inner: @escaping StreamFn = { model, context, options in
            // kwwk's Cursor wire sends images whatever the model takes, and Trae's drops them without a word (#121).
            var context = context
            context.messages = TransformMessages.downgradeUnsupportedImages(context.messages, model: model)
            return try await KWWKAI.stream(model: model, context: context, options: options)
        },
        onFailure: (@Sendable (AssistantMessage, Model) -> Void)? = nil,
        onWait: @escaping @Sendable (Wait) async -> Void,
    ) -> StreamFn {
        { model, context, options in
            let first: AssistantMessageStream
            do { first = try await inner(model, context, options) }
            catch let failure as ProviderFailure { throw SpentAllowance.settled(failure) }
            let (stream, out) = AssistantMessageStream.makeStream()
            Task {
                await relay(first, model: model, to: out, path: path, patience: patience, cancellation: options?.cancellation, onFailure: onFailure, onWait: onWait) {
                    try await inner(model, context, options)
                }
            }
            return stream
        }
    }

    static func isLostConnection(_ failure: ProviderFailure) -> Bool {
        failure.isRetryable && [.transport, .timeout].contains(failure.category)
    }

    /// `NSURLErrorSecureConnectionFailed` only; certificate errors (-1201…-1206) are never retried.
    static func isFailedHandshake(_ failure: ProviderFailure) -> Bool {
        failure.transportDomain == NSURLErrorDomain && failure.transportCode == NSURLErrorSecureConnectionFailed
    }

    private static func relay(
        _ first: AssistantMessageStream,
        model: Model,
        to out: AssistantMessageStream.Continuation,
        path: NetworkPath,
        patience: Patience,
        cancellation: CancellationHandle?,
        onFailure: (@Sendable (AssistantMessage, Model) -> Void)?,
        onWait: @Sendable (Wait) async -> Void,
        ask: @Sendable () async throws -> AssistantMessageStream,
    ) async {
        var attempt = first
        var answered = false
        var retries = 0
        while true {
            var ending: AssistantMessageEvent?
            for await event in attempt {
                switch event {
                case .done, .error: ending = event
                case .start: out.push(event)
                default: answered = true; out.push(event)
                }
            }
            var final = await attempt.result()
            if final.stopReason == .error {
                onFailure?(final, model)
                if let failure = final.providerFailure {
                    let settled = SpentAllowance.settled(failure)
                    if settled != failure {
                        final.failure = settled
                        ending = .error(reason: .error, error: final)
                    }
                }
            }
            guard !answered, final.stopReason == .error, let failure = final.providerFailure else {
                finish(out, ending, final)
                return
            }
            let asksAgain = isFailedHandshake(failure) && retries < patience.secureConnectionRetries
            let lacksRoute = !asksAgain && isLostConnection(failure) && !path.isSatisfied()
            guard asksAgain || lacksRoute else {
                finish(out, ending, final)
                return
            }
            await onWait(lacksRoute ? .route : .handshake)
            do {
                var waited: UInt64 = 0
                while !path.isSatisfied(), waited < patience.pathWait {
                    try await ProviderRetryPolicy.wait(patience.pathPoll, cancellation: cancellation)
                    waited += patience.pathPoll
                }
                if asksAgain {
                    try await ProviderRetryPolicy.wait(patience.secureConnectionPause, cancellation: cancellation)
                }
            } catch {
                let stopped = AssistantMessage(content: [], api: final.api, provider: final.provider, model: final.model, stopReason: .aborted, errorMessage: "Request was aborted")
                finish(out, .error(reason: .aborted, error: stopped), stopped)
                return
            }
            guard asksAgain, let next = try? await ask() else {
                finish(out, ending, final)
                return
            }
            attempt = next
            retries += 1
        }
    }

    private static func finish(_ out: AssistantMessageStream.Continuation, _ ending: AssistantMessageEvent?, _ final: AssistantMessage) {
        if let ending {
            out.push(ending)
        }
        out.end(final)
    }
}
