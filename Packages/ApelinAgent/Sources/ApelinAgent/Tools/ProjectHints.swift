import Foundation

/// Reads `apelin-project.json` safely (`O_NOFOLLOW`, bounded) to detect build
/// system, app bundle ID relaunch hints, and `local.apelin.` placeholder IDs.
enum ProjectBuildSystem: Equatable {
    case apelin
    case external

    static let manifestFile = "apelin-project.json"
    static let maxManifestBytes = 1 << 20
    static let externalBuildRefusal = "This workspace declares no build yet. Write a script in the project that builds the package with the repository's own tools and writes one .deb into $APELIN_PACKAGE_DIR, then declare it in apelin-project.json as \"external\": {\"script\": \"<its path>\"}; read the apelin-external-build skill first."

    static func read(in root: ScopedRoot) -> ProjectBuildSystem {
        guard let manifest = manifest(in: root) else { return .apelin }
        return (manifest["kind"] as? String == "workspace" || manifest["buildSystem"] as? String == "external") ? .external : .apelin
    }

    static func externalScript(in root: ScopedRoot) -> String? {
        guard let external = manifest(in: root)?["external"] as? [String: Any],
              let script = external["script"] as? String, !script.isEmpty else { return nil }
        return script
    }

    static func manifest(in root: ScopedRoot) -> [String: Any]? {
        guard let path = try? root.resolveExisting(manifestFile),
              let data = HostClient.readRegularFile(URL(fileURLWithPath: path), limit: maxManifestBytes)
        else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
}

enum AppRelaunch {
    private static let maximumInfoPlistBytes = 1 << 20
    private static let bundleIDCharacters = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-.")

    static func hint(in root: ScopedRoot) -> String? {
        guard let manifest = ProjectBuildSystem.manifest(in: root), manifest["kind"] as? String == "app" else { return nil }
        guard let bundleID = bundleID(manifest, in: root) else {
            return "If the app is running, it still runs the previous build. To run this one, restart it through shell_run as mobile: icli app kill --force <bundle id>, then icli app launch <bundle id>, with the CFBundleIdentifier of the app's Info.plist (icli app list names it too)."
        }
        return "If \(bundleID) is running, it still runs the previous build. To run this one, restart it through shell_run as mobile: icli app kill --force \(bundleID), then icli app launch \(bundleID)."
    }

    static func bundleID(_ manifest: [String: Any], in root: ScopedRoot) -> String? {
        let products = manifest["products"] as? [[String: Any]] ?? []
        guard let infoPlist = products.first(where: { $0["type"] as? String == "app" })?["infoPlist"] as? String,
              let path = try? root.resolveExisting(infoPlist),
              let data = HostClient.readRegularFile(URL(fileURLWithPath: path), limit: maximumInfoPlistBytes),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let id = plist["CFBundleIdentifier"] as? String,
              (1 ... 255).contains(id.count), id.allSatisfy(bundleIDCharacters.contains)
        else { return nil }
        return id
    }
}

enum PlaceholderIdentifiers {
    static let prefix = "local.apelin."
    private static let packageIDCharacters = Set("abcdefghijklmnopqrstuvwxyz0123456789+-.")

    static func createHint(in root: ScopedRoot) -> String? {
        guard let n = named(in: root) else { return nil }
        return "Its \(n.subject) Apelin made up. Before its first install the user should choose \(n.permanent), kept the same for debug and release builds: ask here and pass \(n.them) on in the prompt of the conversation you open for it, or tell that conversation to ask."
    }

    static func renameHint(in root: ScopedRoot) -> String? {
        guard let n = named(in: root) else { return nil }
        return "This project's \(n.subject) Apelin made up: ask the user for \(n.permanent) before the first install and keep \(n.them) the same for debug and release builds (file_grep for local.apelin. finds every file that spells one). Once a package of this project is installed, a new identifier makes another package: agree a migration with the user first, as the apelin-packaging-and-install skill says."
    }

    static func buildHint(in root: ScopedRoot) -> String? {
        guard let n = named(in: root) else { return nil }
        return "This project's \(n.subject) Apelin made up, and nothing it built is installed now. Before installing, ask the user for \(n.permanent) or whether to keep \(n.them), the same for debug and release builds: changed after an install, an identifier makes another package (apelin-packaging-and-install skill)."
    }

    static func found(in root: ScopedRoot) -> [String] {
        guard let manifest = ProjectBuildSystem.manifest(in: root) else { return [] }
        var found: [String] = []
        if let packageID = (manifest["package"] as? [String: Any])?["id"] as? String, packageID.hasPrefix(prefix),
           packageID.count <= 255, packageID.allSatisfy(packageIDCharacters.contains)
        {
            found.append("package ID \(packageID)")
        }
        if let bundleID = AppRelaunch.bundleID(manifest, in: root), bundleID.hasPrefix(prefix) {
            found.append("app bundle ID \(bundleID)")
        }
        return found
    }

    private static func named(in root: ScopedRoot) -> (subject: String, permanent: String, them: String)? {
        let found = found(in: root)
        guard !found.isEmpty else { return nil }
        let single = found.count == 1
        return (
            subject: "\(found.joined(separator: " and ")) \(single ? "is a placeholder" : "are placeholders")",
            permanent: single ? "a permanent one" : "permanent ones",
            them: single ? "it" : "them",
        )
    }
}
