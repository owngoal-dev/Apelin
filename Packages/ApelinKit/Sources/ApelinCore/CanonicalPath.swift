import Darwin

/// Canonical path checks: reject embedded NUL, resolve with `realpath(3)`, compare components.
public enum CanonicalPath {
    public static func containsNUL(_ path: String) -> Bool {
        path.utf8.contains(0)
    }

    public static func resolve(_ path: String) -> String? {
        guard !containsNUL(path), let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    public static func components(_ path: String) -> [Substring] {
        path.split(separator: "/", omittingEmptySubsequences: true).filter { $0 != "." }
    }

    public static func isCanonical(_ path: String, inside root: String) -> Bool {
        let pathComponents = components(path), rootComponents = components(root)
        return pathComponents.count >= rootComponents.count && zip(pathComponents, rootComponents).allSatisfy(==)
    }

    public static func resolved(_ path: String, isInside root: String) -> Bool {
        guard let path = resolve(path), let root = resolve(root) else { return false }
        return isCanonical(path, inside: root)
    }

    public static func isPlainRelative(_ path: String) -> Bool {
        !path.isEmpty && !containsNUL(path) && !path.hasPrefix("/") && !components(path).contains("..")
    }
}
