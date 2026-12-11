import ApelinProtocol
import Foundation
import KWWKAI

/// Races kwwk's loopback listener against a callback URL pasted from Safari.
final class PasteableLoopback: OAuthLoopbackListener, @unchecked Sendable {
    private let inner: any OAuthLoopbackListener, lock = NSLock()
    private var waiter: CheckedContinuation<[String: String], Error>?
    @objc private dynamic var pasted: [String: String]?
    @objc private dynamic var stopped = false

    init(inner: any OAuthLoopbackListener) {
        self.inner = inner
    }

    @objc dynamic var redirectURI: String {
        inner.redirectURI
    }

    func listen() async throws {
        try await inner.listen()
    }

    func waitForCallback() async throws -> [String: String] {
        try await withThrowingTaskGroup(of: [String: String].self) { group in
            group.addTask { try await self.inner.waitForCallback() }
            group.addTask { try await self.waitForPaste() }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw CancellationError() }
            return first
        }
    }

    @objc dynamic func stop() {
        inner.stop()
        lock.withLock { () -> CheckedContinuation<[String: String], Error>? in stopped = true; defer { waiter = nil }; return waiter }?.resume(throwing: CancellationError())
    }

    @objc dynamic func paste(_ text: String) throws {
        let parameters = try Self.parameters(of: text)
        let waiter = lock.withLock { () -> CheckedContinuation<[String: String], Error>? in
            if let waiter = self.waiter {
                self.waiter = nil; return waiter
            }
            pasted = parameters; return nil
        }
        waiter?.resume(returning: parameters)
    }

    @objc dynamic static func parameters(of text: String) throws -> [String: String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let items = URLComponents(string: trimmed)?.queryItems else {
            throw ApelinError(.badRequest, "This is not the address Safari showed after sign-in. Copy the full address from Safari and paste it again.")
        }
        var parameters: [String: String] = [:]
        for item in items {
            if let value = item.value {
                parameters[item.name] = value
            }
        }
        // Accept an OAuth code, Trae's `authCodeInfo`, or a provider error.
        guard ["code", "authCodeInfo", "error"].contains(where: { parameters[$0]?.isEmpty == false }) else {
            throw ApelinError(.badRequest, "This address does not contain a sign-in code. Copy the full address from Safari and paste it again.")
        }
        return parameters
    }

    private func waitForPaste() async throws -> [String: String] {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[String: String], Error>) in
                let early = lock.withLock { () -> Result<[String: String], Error>? in
                    if let pasted {
                        return .success(pasted)
                    }
                    if stopped || Task.isCancelled {
                        return .failure(CancellationError())
                    }
                    waiter = continuation; return nil
                }
                if let early {
                    continuation.resume(with: early)
                }
            }
        } onCancel: {
            lock.withLock { () -> CheckedContinuation<[String: String], Error>? in defer { waiter = nil }; return waiter }?.resume(throwing: CancellationError())
        }
    }
}

private func loopbackPage(title: String, heading: String, body: String) -> String {
    "<!doctype html>\n<html><head><meta charset=utf-8><meta name=viewport content=\"width=device-width,initial-scale=1\">\n<title>\(title)</title>\n<style>body{font:17px -apple-system,system-ui;padding:3em 1.5em;max-width:30em;margin:0 auto;color:#222}\n@media (prefers-color-scheme:dark){body{background:#000;color:#eee}}</style></head>\n<body><h1>\(heading)</h1><p>\(body)</p></body></html>"
}

extension PasteableLoopback {
    static let successPage = loopbackPage(title: "Signed In", heading: "Signed in", body: "Return to Apelin. It finishes signing in by itself.")
    static let errorPage = loopbackPage(title: "Sign-In Failed", heading: "Unable to Sign In", body: "Return to Apelin and try again.")
}
