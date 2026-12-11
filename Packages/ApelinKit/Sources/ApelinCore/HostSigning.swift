import Darwin

/// Detects TrollStore's roothide Bootstrap, which rejects ad-hoc signed binaries.
public enum HostSigning {
    static let bootstrapMarks = [".thebootstrapped", ".bootstrapped"]

    /// Matched against the app's string catalog; change both together.
    public static let bootstrapRefusal = "Apelin cannot build on roothide Bootstrap. Bootstrap runs only programs it signs itself, and it does not sign Apelin’s build tools or the programs they build."

    public static func isRoothideBootstrap(installRoot: String) -> Bool {
        guard let root = CanonicalPath.resolve(installRoot),
              let name = CanonicalPath.components(root).last,
              BootstrapRootPath.isRootName(name)
        else { return false }
        return bootstrapMarks.contains { mark in
            var metadata = stat()
            return lstat(root + "/" + mark, &metadata) == 0 && metadata.st_mode & S_IFMT == S_IFREG
        }
    }

    public static func toolchainRefusal(installRoot: String) -> String? {
        isRoothideBootstrap(installRoot: installRoot) ? bootstrapRefusal : nil
    }
}
