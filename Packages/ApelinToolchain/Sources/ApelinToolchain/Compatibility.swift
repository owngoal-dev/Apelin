import Darwin
import Foundation

/// Installation catalog metadata saved with each prepared toolchain; never restricts SDK import.
public struct ReleaseCompatibility: Codable, Sendable, Equatable {
    public var revision: Int
    public var sourceProductIDs, cpuFeatures, verifiedSDKs, verifiedSwiftSDKs, swiftVerifiedHosts, staticInstructionFeatures, notes: [String]
    public var sourceSHA256s: [String: String]?
    public var hostArchitecture, minimumHost, recommendedSDK: String
    public var requiredLibcxxSymbols: [String]?
    public var recommendedSwiftSDK, swiftMinimumHostBasis, systemSymbolSDK: String?
    public var systemSymbolCount: Int?

    public func refusal(hostVersion: String, hasFeature: (String) -> Bool, hasLibcxxSymbol: (String) -> Bool = { _ in false }) -> String? {
        guard hostVersion.compare(minimumHost, options: .numeric) != .orderedAscending else {
            return "This toolchain requires iOS \(minimumHost) or later."
        }
        let missing = cpuFeatures.filter { !hasFeature($0) }
        guard missing.isEmpty else { return "This toolchain requires CPU features this device lacks: \(missing.joined(separator: ", "))." }
        let absent = (requiredLibcxxSymbols ?? []).filter { !hasLibcxxSymbol($0) }
        return absent.isEmpty ? nil : "This toolchain requires a newer C++ runtime than this system provides. Choose an older toolchain."
    }

    public var hostRefusal: String? {
        #if os(iOS)
            return refusal(hostVersion: hostOSVersion, hasFeature: hostHasCPUFeature) { name in
                guard !name.utf8.contains(0), let image = dlopen("/usr/lib/libc++.1.dylib", RTLD_LAZY | RTLD_LOCAL) else { return false }
                defer { dlclose(image) }
                return dlsym(image, name) != nil
            }
        #else
            return nil
        #endif
    }
}

#if os(iOS)
    var hostOSVersion: String {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
    }

    func hostHasCPUFeature(_ feature: String) -> Bool {
        var value: Int32 = 0, size = MemoryLayout<Int32>.size
        return sysctlbyname("hw.optional.arm." + feature, &value, &size, nil, 0) == 0 && value != 0
    }
#endif

public extension CommandLineToolsRelease {
    var compatibility: ReleaseCompatibility {
        ReleaseCompatibility(
            revision: 1, sourceProductIDs: sourceProductIDs, cpuFeatures: ["FEAT_LRCPC"],
            verifiedSDKs: verifiedSDKs, verifiedSwiftSDKs: verifiedSwiftSDKs,
            swiftVerifiedHosts: swiftSupport?.verifiedHosts ?? [], staticInstructionFeatures: staticInstructionFeatures,
            notes: [
                "SDK versions describe build inputs, not the device's OS or the output's deployment target.",
                "The base component supports C, C++ and Objective-C without clang modules on an LRCPC CPU.",
                "Clang modules and Swift have separate CPU requirements; the complete image may contain guarded instructions.",
                "Unreviewed Swift components are not offered even when their instructions fit the CPU.",
            ],
            sourceSHA256s: sources, hostArchitecture: "arm64", minimumHost: ToolchainSetup.defaultMinimumOS,
            recommendedSDK: recommendedSDK, requiredLibcxxSymbols: requiredLibcxxSymbols,
            recommendedSwiftSDK: swift ? recommendedSDK : nil, swiftMinimumHostBasis: swiftSupport?.minimumHostBasis,
            systemSymbolSDK: systemSymbolSDK, systemSymbolCount: systemSymbolCount,
        )
    }
}
