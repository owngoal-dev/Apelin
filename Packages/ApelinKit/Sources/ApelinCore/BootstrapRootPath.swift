import Foundation

/// Rebases recorded roothide `.jbroot-<16hex>` paths onto the current bootstrap root.
public enum BootstrapRootPath {
    public static func rebased(_ path: String, onto reference: String) -> String {
        guard let recorded = rootRange(path), let current = rootRange(reference) else { return path }
        let name = current.components[current.index]
        guard recorded.components[recorded.index] != name else { return path }
        var components = recorded.components
        components[recorded.index] = name
        return "/" + components.joined(separator: "/")
    }

    public static func belowRoot(_ path: String) -> String? {
        guard let range = rootRange(path) else { return nil }
        return range.components[(range.index + 1)...].joined(separator: "/")
    }

    private static func rootRange(_ path: String) -> (components: [Substring], index: Int)? {
        let components = CanonicalPath.components(path)
        guard let index = components.firstIndex(where: isRootName) else { return nil }
        return (components, index)
    }

    /// libroothide's `is_jbroot_name`: 16 hex digits where the last byte is the xor of the prior seven.
    static func isRootName(_ name: Substring) -> Bool {
        let prefix = ".jbroot-"
        let digits = name.dropFirst(prefix.count)
        guard name.hasPrefix(prefix), digits.count == 16, digits.allSatisfy(\.isHexDigit),
              let value = UInt64(digits, radix: 16)
        else { return false }
        let check = (1 ... 7).reduce(UInt8(0)) { $0 ^ UInt8(truncatingIfNeeded: value >> ($1 * 8)) }
        return check == UInt8(truncatingIfNeeded: value)
    }
}
