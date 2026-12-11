import ApelinProtocol
import Foundation

struct KeybagStatus: Equatable, Sendable {
    var lockState: Int
    var failedAttempts: Int?
    var backoffSeconds = 0
    var permanentlyBlocked = false
    var recoveryCountdown = 0
    var ledgerFailures = 0

    var hasNoPasscode: Bool {
        lockState == 3
    }

    var keybagUnlocked: Bool {
        lockState == 0 || lockState == 3
    }

    var refusal: String? {
        guard let failedAttempts else {
            return "icli could not read how many failed passcode attempts the device has on record"
        }
        if failedAttempts > 0 {
            let count = failedAttempts == 1 ? "one failed passcode attempt" : "\(failedAttempts) failed passcode attempts"
            return "the device has \(count) on record; a person unlocks it with its passcode, which clears the count"
        }
        if backoffSeconds > 0 {
            return "the device is delaying passcode entry for \(backoffSeconds) s"
        }
        if permanentlyBlocked {
            return "the device has blocked passcode entry"
        }
        if recoveryCountdown > 0 {
            return "the device is counting down to recovery"
        }
        return nil
    }

    init(
        lockState: Int,
        failedAttempts: Int?,
        backoffSeconds: Int = 0,
        permanentlyBlocked: Bool = false,
        recoveryCountdown: Int = 0,
        ledgerFailures: Int = 0,
    ) {
        self.lockState = lockState
        self.failedAttempts = failedAttempts
        self.backoffSeconds = backoffSeconds
        self.permanentlyBlocked = permanentlyBlocked
        self.recoveryCountdown = recoveryCountdown
        self.ledgerFailures = ledgerFailures
    }

    init?(json: [String: Any]) {
        guard let lockState = Self.integer(json["lock_state"]) else { return nil }
        self.init(
            lockState: lockState,
            failedAttempts: Self.integer(json["failed_attempts"]),
            backoffSeconds: Self.integer(json["backoff_seconds"]) ?? 0,
            permanentlyBlocked: json["permanently_blocked"] as? Bool ?? false,
            recoveryCountdown: Self.integer(json["recovery_countdown"]) ?? 0,
            ledgerFailures: Self.integer(json["ledger_failures"]) ?? 0,
        )
    }

    static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number.intValue
    }
}

struct UnlockAnswer: Equatable, Sendable {
    enum Outcome: Equatable, Sendable {
        case unlocked(attempted: Bool), rejected, rejectedBefore, refused, unknown
    }

    var outcome: Outcome
    var detail: String

    /// Both exit status and JSON payload must agree; any mismatch or missing promise becomes `.unknown`.
    static func reading(status: Int32?, answer: [String: Any]?) -> UnlockAnswer {
        let hint = answer?["hint"] as? String ?? answer?["message"] as? String ?? ""
        let attempted = answer?["attempted"] as? Bool
        let result = answer?["result"] as? String
        func unknown(_ why: String) -> UnlockAnswer {
            UnlockAnswer(outcome: .unknown, detail: hint.isEmpty ? why : "\(why): \(hint)")
        }
        guard let status, answer != nil else { return unknown("icli did not answer") }
        switch (status, result, attempted) {
        case let (0, "unlocked", attempted?): return UnlockAnswer(outcome: .unlocked(attempted: attempted), detail: hint)
        case (3, "rejected", true): return UnlockAnswer(outcome: .rejected, detail: hint)
        case (4, "rejected_cached", false): return UnlockAnswer(outcome: .rejectedBefore, detail: hint)
        case (5, "refused", false): return UnlockAnswer(outcome: .refused, detail: hint)
        default: return unknown("icli ended with status \(status) and result \(result ?? "none")")
        }
    }
}

enum KeybagFailure: Error, Equatable {
    case outdated
    case failed(String)

    var detail: String {
        switch self {
        case .outdated: "icli has no device passcode command; it needs icli 0.11.0 or later"
        case let .failed(message): message
        }
    }
}

protocol PasscodeKeybag: Sendable {
    func status() throws -> KeybagStatus
    func unlock(passcode: String) -> UnlockAnswer
    func forgetRejected() throws
}
