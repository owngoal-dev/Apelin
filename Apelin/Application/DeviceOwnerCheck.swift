import Foundation
import LocalAuthentication

/// Verifies device owner via Face ID, Touch ID, or passcode (passes on passcode-less devices).
enum DeviceOwnerCheck {
    enum Outcome: Equatable {
        case cannotEvaluate(code: Int?, domain: String?), evaluated(Bool), threw(code: Int?, domain: String?)
    }

    static func passes(_ outcome: Outcome) -> Bool {
        switch outcome {
        case let .cannotEvaluate(code, domain): code == LAError.Code.passcodeNotSet.rawValue && domain == LAError.errorDomain
        case let .evaluated(answer): answer
        case .threw: false
        }
    }

    @MainActor
    static func confirm(reason: String) async -> Bool {
        let context = LAContext()
        var policyError: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &policyError) else {
            return passes(.cannotEvaluate(code: policyError?.code, domain: policyError?.domain))
        }
        do {
            return try await passes(.evaluated(context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)))
        } catch let error as NSError {
            return passes(.threw(code: error.code, domain: error.domain))
        }
    }
}
