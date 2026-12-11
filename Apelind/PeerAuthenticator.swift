import ApelinCore
import Darwin
import XPC

/// Authenticates peer before decoding any request: euid (root/mobile), entitlements, and root-owned client binary.
struct PeerAuthenticator {
    private static let requiredEntitlements = [
        AppProtocol.clientEntitlement,
        "com.apple.private.security.no-sandbox",
        "platform-application",
    ]

    let installRoot: String

    func authenticate(_ connection: xpc_connection_t) -> Bool {
        var token = audit_token_t()
        daemonConnectionAuditToken(connection, &token)
        let euid = token.val.1
        let pid = Int32(bitPattern: token.val.5)
        guard pid > 1, euid == 0 || euid == SpawnIdentity.mobile.uid,
              Self.requiredEntitlements.allSatisfy({ tokenHasEntitlement($0, token: &token) }),
              let path = executablePath(pid: pid) else { return false }
        return AppProtocol.clientPaths.contains { CanonicalPath.resolve(bootstrapPath($0, installRoot: installRoot)) == path }
            && isRootOwnedExecutable(path)
    }
}
