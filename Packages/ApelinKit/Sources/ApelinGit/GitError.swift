internal import ApelinGitOptions
internal import GitKit
import Foundation

public struct GitError: Error, CustomStringConvertible, Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        case cancelled, notFound, invalid, conflict, notFastForward, rejected
        case remoteChanged, localChanged, headChanged, uncommitted, authenticationFailed, failed
    }

    public var kind: Kind
    public var message: String

    public init(_ kind: Kind, _ message: String) {
        self.kind = kind
        self.message = message
    }

    public var description: String {
        message
    }

    static func last(_ code: Int32, _ what: String) -> GitError {
        let detail = git_error_last()?.pointee.message.map { String(cString: $0) } ?? "libgit2 error \(code)"
        let kind: Kind = switch code {
        case GIT_EUSER.rawValue: .cancelled
        case GIT_ENOTFOUND.rawValue: .notFound
        case GIT_EEXISTS.rawValue, GIT_ECONFLICT.rawValue, GIT_EMERGECONFLICT.rawValue: .conflict
        case GIT_ENONFASTFORWARD.rawValue: .rejected
        case GIT_EAUTH.rawValue: .authenticationFailed
        case GIT_EUNBORNBRANCH.rawValue, GIT_EINVALIDSPEC.rawValue, GIT_EINVALID.rawValue: .invalid
        default: .failed
        }
        return GitError(kind, "\(what): \(detail)")
    }

    static func check(_ code: Int32, _ what: @autoclosure () -> String) throws {
        guard code >= 0 else { throw last(code, what()) }
    }
}

/// Initialised once per process and never shut down: the worker lives as long as the host keeps it.
enum GitLibrary {
    static let connectTimeout: Int32 = 30000
    /// Git's own keep-alive is every 5 s, so only a stalled server stays silent this long.
    static let serverTimeout: Int32 = 120_000

    private static let initialised: Bool = {
        git_libgit2_init()
        // By default libgit2 waits on a silent server forever, stalling the task and conversation (#59).
        _ = apelin_git_set_option(Int32(GIT_OPT_SET_SERVER_CONNECT_TIMEOUT.rawValue), connectTimeout)
        setServerTimeout(serverTimeout)
        return true
    }()

    static func setServerTimeout(_ milliseconds: Int32) {
        _ = apelin_git_set_option(Int32(GIT_OPT_SET_SERVER_TIMEOUT.rawValue), milliseconds)
    }

    static var timeouts: (connect: Int32?, server: Int32?) {
        func read(_ option: git_libgit2_opt_t) -> Int32? {
            var value: Int32 = 0
            return apelin_git_get_option(Int32(option.rawValue), &value) == 0 ? value : nil
        }
        return (read(GIT_OPT_GET_SERVER_CONNECT_TIMEOUT), read(GIT_OPT_GET_SERVER_TIMEOUT))
    }

    static func ensure() {
        _ = initialised
    }
}
