import ApelinProtocol
import Foundation

extension Error {
    var readableMessage: String {
        if let error = self as? ApelinError {
            return error.code == .backendUnavailable || error.message.isEmpty ? error.code.readableMessage : error.message
        }
        return localizedDescription
    }
}

extension ApelinError.Code {
    var endsTaskFollowing: Bool {
        [.notFound, .denied, .badRequest, .backendUnavailable].contains(self)
    }

    var readableMessage: String {
        switch self {
        case .unimplemented: String(localized: "This feature is not available in this version.")
        case .badRequest: String(localized: "Check the information you entered and try again.")
        case .unknownOperation, .unsupportedVersion: String(localized: "Apelin and its background service are different versions. Reinstall Apelin with your preferred package manager, then try again.")
        case .denied: String(localized: "Apelin does not have permission to complete this action.")
        case .notFound: String(localized: "The item could not be found. It may have been removed.")
        case .conflict: String(localized: "An item with the same name or identifier already exists.")
        case .cancelled: String(localized: "The operation was cancelled.")
        case .timeout: String(localized: "The request timed out. Try again.")
        case .backendUnavailable: String(localized: "This needs Apelin’s background service, which is not running on this device. Reinstall Apelin with your preferred package manager to set it up again.")
        case .unavailable: String(localized: "Apelin’s background service could not be reached. Try again in a moment.")
        case .internal: String(localized: "Something went wrong. Try again.")
        }
    }
}
