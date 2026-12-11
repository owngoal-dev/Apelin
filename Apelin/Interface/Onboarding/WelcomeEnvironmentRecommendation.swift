// Copyright (c) 2026 OwnGoal Studio. MIT; see LICENSE beside this file.
import ApelinProtocol
import Foundation

struct WelcomeEnvironmentRecommendation {
    struct SDK {
        let version: String
        let installed: Bool
        let source: SDKSource?
    }

    let toolchain: ToolchainCatalogProduct
    let installedToolchain: ToolchainRecord?
    let sdk: SDK

    var includesSwift: Bool {
        toolchain.supportsSwift == true
    }

    var isInstalled: Bool {
        installedToolchain != nil && sdk.installed
    }

    static func resolve(
        catalog: [ToolchainCatalogProduct],
        status: ToolchainStatusResponse,
        sdks: SDKListResponse,
    ) -> Self? {
        var choices = sdks.sdks.map { SDK(version: $0.version, installed: true, source: nil) }
        for source in sdks.sources ?? [] where source.enabled && source.problem == nil {
            for branch in source.branches ?? [] where branch.hasPrefix(source.branchPrefix) {
                let name = String(branch.dropFirst(source.branchPrefix.count))
                guard name.lowercased().hasPrefix("iphoneos") else { continue }
                let version = String(name.dropFirst(8))
                guard isVersion(version), !choices.contains(where: { $0.version == version }) else { continue }
                choices.append(SDK(version: version, installed: false, source: .repository(url: source.url, branch: branch)))
            }
        }
        let products = catalog.filter { $0.unsupportedReason == nil && isVersion($0.version) }.sorted {
            ($0.supportsSwift == true) != ($1.supportsSwift == true)
                ? $0.supportsSwift == true
                : $0.version.compare($1.version, options: .numeric) == .orderedDescending
        }
        for product in products {
            let swift = product.supportsSwift == true
            let swiftSDKMajor = swift ? product.newestSDK.map(major) : nil
            let compatible = choices.filter {
                SDKVersionLimit.allows(sdkVersion: $0.version, newestSDK: product.newestSDK)
                    && (swiftSDKMajor == nil || major($0.version) == swiftSDKMajor)
            }.sorted { $0.version.compare($1.version, options: .numeric) == .orderedDescending }
            let preferred = swift ? product.compatibility?.recommendedSwiftSDK : product.compatibility?.recommendedSDK
            guard let sdk = compatible.first(where: { $0.version == preferred }) ?? compatible.first else { continue }
            let installed = status.toolchains.first { record in
                record.origin?.split(separator: " ").first.map(String.init) == product.productID
                    && record.components.contains { $0.kind == .c && $0.selfCheckPassed == true }
                    && (!swift || record.components.contains { $0.kind == .swift && $0.selfCheckPassed == true })
            }
            return Self(toolchain: product, installedToolchain: installed, sdk: sdk)
        }
        return nil
    }

    static func commonRefusal(in catalog: [ToolchainCatalogProduct]) -> String? {
        guard let reason = catalog.first?.unsupportedReason,
              catalog.allSatisfy({ $0.unsupportedReason == reason })
        else { return nil }
        return reason
    }

    private static func major(_ version: String) -> Substring {
        version.split(separator: ".").first ?? ""
    }

    private static func isVersion(_ value: String) -> Bool {
        !value.isEmpty && value.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isNumber) }
    }
}

/// Intro copy for Build Tools; refuses cleanly when every release is unsupported (issue #35).
enum WelcomeEnvironmentIntroduction: Equatable {
    case recommendation
    case refusal(String)

    init(catalog: [ToolchainCatalogProduct]) {
        self = WelcomeEnvironmentRecommendation.commonRefusal(in: catalog).map(Self.refusal) ?? .recommendation
    }
}
