internal import GitKit
import Foundation

public struct GitCredential: Sendable, Equatable {
    public var username: String
    public var token: String

    public init(username: String, token: String) {
        self.username = username
        self.token = token
    }
}

/// Answers the credential to offer an `https://` URL (after any redirect), or nil.
public typealias GitCredentialLookup = @Sendable (String) -> GitCredential?

public enum GitCredentialHost {
    /// Lowercased host (with `:port` when present) of a credential-free `https://` URL; nil otherwise.
    /// Exact match only: `example.com` is neither `example.com:443` nor `www.example.com`.
    public static func key(of url: String) -> String? {
        guard let components = URLComponents(string: url), components.scheme?.lowercased() == "https",
              components.user == nil, components.password == nil,
              let host = components.host?.lowercased(), !host.isEmpty, !host.contains(":")
        else { return nil }
        return components.port.map { "\(host):\($0)" } ?? host
    }
}

/// libgit2 remote callbacks for one fetch or push. A credential is offered at most once per operation:
/// libgit2 asks again when refused, so the second call returns an error mapped to `authenticationFailed`.
final class RemoteCallbacks {
    struct LeaseRefusal { var found: String? }

    private let credentials: GitCredentialLookup?
    var fetchProgress: ((GitCloneProgress) -> Bool)?
    var pushProgress: ((GitPushProgress) -> Bool)?
    var lease: (ref: String, expectedCommit: String)?
    @objc dynamic var remoteCommit: ((String, String?) -> Void)?
    private(set) var updates: [GitRefUpdate] = []
    private(set) var rejections: [(ref: String, status: String)] = []
    private(set) var negotiated: [(ref: String, from: String?)] = []
    private(set) var leaseRefusal: LeaseRefusal?

    @objc private dynamic var offered = false
    @objc private dynamic var refusedBy: String?
    @objc private dynamic var unanswered: String?

    init(credentials: GitCredentialLookup?) {
        self.credentials = credentials
    }

    /// Points `callbacks` at `self`; caller must keep `self` alive with `withExtendedLifetime`.
    func install(_ callbacks: inout git_remote_callbacks) {
        callbacks.payload = Unmanaged.passUnretained(self).toOpaque()
        // Keep the C call in the closure so `out`'s type is inferred: macOS and iOS slices
        // of the framework import `git_credential` differently (struct vs opaque).
        callbacks.credentials = { out, url, _, allowed, payload in
            guard let out, let url, let payload,
                  let credential = RemoteCallbacks.from(payload).offer(url: String(cString: url), allowed: allowed)
            else { return GIT_EAUTH.rawValue }
            return git_credential_userpass_plaintext_new(out, credential.username, credential.token)
        }
        callbacks.transfer_progress = { stats, payload in
            guard let stats, let payload else { return 0 }
            let s = stats.pointee
            let keepGoing = RemoteCallbacks.from(payload).fetchProgress?(GitCloneProgress(
                receivedObjects: Int(s.received_objects), indexedObjects: Int(s.indexed_objects), totalObjects: Int(s.total_objects), receivedBytes: Int(s.received_bytes),
            )) ?? true
            return keepGoing ? 0 : GIT_EUSER.rawValue
        }
        callbacks.push_transfer_progress = { current, total, bytes, payload in
            guard let payload else { return 0 }
            let keepGoing = RemoteCallbacks.from(payload).pushProgress?(GitPushProgress(current: Int(current), total: Int(total), bytes: Int(bytes))) ?? true
            return keepGoing ? 0 : GIT_EUSER.rawValue
        }
        callbacks.update_refs = { name, old, new, _, payload in
            guard let name, let new, let payload else { return 0 }
            let from = old.flatMap { git_oid_is_zero($0) != 0 ? nil : GitRepository.hex($0) }
            RemoteCallbacks.from(payload).updates.append(GitRefUpdate(ref: String(cString: name), from: from, to: GitRepository.hex(new)))
            return 0
        }
        callbacks.push_update_reference = { name, status, payload in
            guard let name, let status, let payload else { return 0 }
            RemoteCallbacks.from(payload).rejections.append((String(cString: name), String(cString: status)))
            return 0
        }
        // Runs once the remote answered on the push connection, before anything is sent:
        // each update's `src` is the remote commit libgit2 will send as the old value.
        callbacks.push_negotiation = { updates, count, payload in
            guard let payload else { return 0 }
            let negotiated: [(ref: String, from: String?)] = (0 ..< count).compactMap { index in
                guard let update = updates?[index], let name = update.pointee.dst_refname else { return nil }
                var old = update.pointee.src
                return (String(cString: name), git_oid_is_zero(&old) != 0 ? nil : GitRepository.hex(&old))
            }
            return RemoteCallbacks.from(payload).negotiate(negotiated) ? 0 : GIT_EUSER.rawValue
        }
    }

    private func negotiate(_ updates: [(ref: String, from: String?)]) -> Bool {
        negotiated = updates
        for update in updates {
            remoteCommit?(update.ref, update.from)
        }
        guard let lease else { return true }
        let found = updates.first { $0.ref == lease.ref }?.from
        guard found == lease.expectedCommit else {
            leaseRefusal = LeaseRefusal(found: found)
            return false
        }
        return true
    }

    func failure(_ code: Int32, _ what: String) -> GitError {
        guard code != GIT_EUSER.rawValue else { return GitError(.cancelled, "\(what) was stopped") }
        if let refusedBy {
            return GitError(.authenticationFailed, "\(what): authentication failed: \(refusedBy) refused the saved credential")
        }
        if let unanswered {
            return GitError(.authenticationFailed, "\(what): authentication failed: \(unanswered) asks for a sign-in, and no credential is saved for it")
        }
        return GitError.last(code, what)
    }

    private func offer(url: String, allowed: UInt32) -> GitCredential? {
        let host = GitCredentialHost.key(of: url) ?? URLComponents(string: url)?.host ?? "the remote"
        guard !offered else {
            refusedBy = host
            return nil
        }
        guard allowed & GIT_CREDENTIAL_USERPASS_PLAINTEXT.rawValue != 0,
              GitCredentialHost.key(of: url) != nil,
              let credential = credentials?(url),
              !credential.username.utf8.contains(0), !credential.token.utf8.contains(0)
        else {
            unanswered = host
            return nil
        }
        offered = true
        return credential
    }

    private static func from(_ payload: UnsafeMutableRawPointer) -> RemoteCallbacks {
        Unmanaged<RemoteCallbacks>.fromOpaque(payload).takeUnretainedValue()
    }
}
