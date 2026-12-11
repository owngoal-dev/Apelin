import Foundation

/// Probes `hw.optional.arm.FEAT_*` and `/usr/lib/libc++.1.dylib` symbols on iOS (always true on macOS).
public enum HostCPU {
    public static func hasLibcxxSymbol(_ name: String) -> Bool {
        #if os(iOS)
            guard !name.utf8.contains(0), let image = dlopen("/usr/lib/libc++.1.dylib", RTLD_LAZY | RTLD_LOCAL) else { return false }
            defer { dlclose(image) }
            return dlsym(image, name) != nil
        #else
            return true
        #endif
    }

    public static func has(_ feature: String) -> Bool {
        #if os(iOS)
            var value: Int32 = 0
            var size = MemoryLayout<Int32>.size
            return sysctlbyname("hw.optional.arm.\(feature)", &value, &size, nil, 0) == 0 && value != 0
        #else
            return true
        #endif
    }

    public static var runsToolchain: Bool {
        has("FEAT_LRCPC")
    }

    public static var runsSwift: Bool {
        has("FEAT_SHA3") && has("FEAT_DotProd")
    }

    public static var toolchainRefusal: String? {
        runsToolchain ? nil
            : "This device's CPU lacks instructions Apple's compilers use (FEAT_LRCPC, from the A12 on), "
            + "so the available Apple toolchains cannot run on it."
    }

    public static var swiftRefusal: String? {
        runsSwift ? nil
            : "Swift cannot run on this device: Apple's Swift compiler uses instructions its CPU lacks "
            + "(FEAT_SHA3 and FEAT_DotProd, from the A13 on). C, C++ and Objective-C without modules still work."
    }
}
