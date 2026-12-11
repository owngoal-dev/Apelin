import ApelinCore
import ApelinProtocol
import Foundation

struct SignInProgress {
    struct KeyField: Equatable {
        var field: AgentSignInField
        var required, secure: Bool
        var defaultValue, placeholder: String?
    }

    enum Step: Equatable {
        case starting
        case deviceCode(code: String, page: URL, pageHoldsCode: Bool)
        case browser(page: URL, acceptsCallbackURL: Bool)
        case keys([KeyField])
        case ended(TaskState, message: String?)
    }

    private(set) var step: Step = .starting
    var isFinished: Bool {
        if case .ended = step {
            true
        } else {
            false
        }
    }

    mutating func apply(_ event: TaskEvent) {
        guard !isFinished else { return }
        let payload = event.payload
        switch event.kind {
        case "deviceCode":
            guard let code = payload?["code"]?.stringValue, let page = payload?["verificationURL"]?.stringValue.flatMap(URL.init(string:)) else { return }
            step = .deviceCode(code: code, page: page, pageHoldsCode: payload?["pageHoldsCode"] == .bool(true))
        case "authorize":
            guard let page = payload?["url"]?.stringValue.flatMap(URL.init(string:)) else { return }
            step = .browser(page: page, acceptsCallbackURL: payload?["acceptsCallbackURL"] == .bool(true))
        case "input":
            guard case let .array(entries)? = payload?["fields"] else { return }
            step = .keys(entries.compactMap { entry in
                guard let key = entry["key"]?.stringValue, let field = AgentSignInField(rawValue: key) else { return nil }
                return KeyField(
                    field: field, required: entry["required"] == .bool(true), secure: entry["secure"] == .bool(true),
                    defaultValue: entry["defaultValue"]?.stringValue, placeholder: entry["placeholder"]?.stringValue,
                )
            })
        case TaskEvent.stateKind:
            guard let state = payload?["state"]?.stringValue.flatMap(TaskState.init(rawValue:)), state.isTerminal else { return }
            step = .ended(state, message: payload?["message"]?.stringValue)
        default: break
        }
    }

    mutating func lost(_ message: String) {
        if !isFinished {
            step = .ended(.failed, message: message)
        }
    }
}

extension SignInProgress.Step {
    /// Off-device sign-in fallback for pages iOS 16 WebKit cannot render (#49).
    enum Elsewhere: Equatable { case code, page, redirect }

    var elsewhere: Elsewhere? {
        switch self {
        case let .deviceCode(_, _, pageHoldsCode): pageHoldsCode ? .page : .code
        case let .browser(page, acceptsCallbackURL): acceptsCallbackURL ? .redirect : (Self.returnsToThisDevice(page) ? nil : .page)
        case .starting, .keys, .ended: nil
        }
    }

    static func returnsToThisDevice(_ page: URL) -> Bool {
        (URLComponents(url: page, resolvingAgainstBaseURL: false)?.queryItems ?? []).contains { item in
            item.value.flatMap(URLComponents.init(string:))?.host.map { ["localhost", "127.0.0.1", "::1", "[::1]"].contains($0.lowercased()) } == true
        }
    }
}
