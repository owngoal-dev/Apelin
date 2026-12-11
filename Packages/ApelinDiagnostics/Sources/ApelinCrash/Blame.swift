// Ported from Xrash (XrashKit/Sources/XrashBlame/{Blame,Suspects}.swift, owngoal-dev/Xrash at 9dcfb4d).
// Copyright (c) 2026 OwnGoal Studio. MIT License: see LICENSE beside this folder's sources.

import Foundation

public struct Suspect: Hashable, Sendable, Identifiable {
    public enum Reason: String, Sendable {
        case onFaultingStack, inExceptionBacktrace, injectedTweak, thirdPartyImage
    }

    public var id: String
    public var imageName: String
    public var reasons: [Reason]
    public var score: Int
}

public enum Blame {
    private enum Origin { case apple, ownBundle, bootstrapHook, injectedTweak, thirdParty }

    // Checked before Apple prefixes: rootful tweaks live under /usr/lib/TweakInject/.
    private static let tweakDirectories = ["/MobileSubstrate/DynamicLibraries/", "/TweakInject/"]
    private static let applePrefixes = ["/System/", "/usr/lib/", "/usr/libexec/", "/private/preboot/Cryptexes/"]
    private static let bootstrapHooks: Set<String> = [
        "systemhook.dylib", "libsystemhook.dylib", "libellekit.dylib", "libsubstrate.dylib",
        "CydiaSubstrate", "libhooker.dylib", "libsubstitute.dylib", "TweakInject.dylib",
    ]
    private static let topFrameCount = 8

    public static func suspects(in crash: CrashReport) -> [Suspect] {
        let bundleDirectory = appBundleDirectory(of: crash.processPath)
        let faultingFrames = crash.faultingThread?.frames ?? []
        let onStack = Set(faultingFrames.compactMap(\.imageIndex))
        let nearTop = Set(faultingFrames.prefix(topFrameCount).compactMap(\.imageIndex))
        let inException = Set(crash.lastExceptionBacktrace.compactMap(\.imageIndex))
        let processIsThirdParty = !applePrefixes.contains { crash.processPath.hasPrefix($0) }

        var suspects: [Suspect] = []
        for (index, image) in crash.images.enumerated() {
            guard !image.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !image.path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let origin = origin(of: image, bundleDirectory: bundleDirectory)
            guard origin != .apple, origin != .ownBundle else { continue }

            var reasons: [Suspect.Reason] = []
            var score = 0
            if onStack.contains(index) {
                reasons.append(.onFaultingStack)
                score += nearTop.contains(index) ? 70 : 50
            }
            if inException.contains(index) {
                reasons.append(.inExceptionBacktrace)
                score += 40
            }
            guard origin != .bootstrapHook || !reasons.isEmpty else { continue }

            if origin == .injectedTweak {
                reasons.append(.injectedTweak)
                score += 30
            } else {
                reasons.append(.thirdPartyImage)
                score += 10
            }
            guard !processIsThirdParty || reasons != [.thirdPartyImage] else { continue }
            suspects.append(Suspect(id: image.path, imageName: image.name, reasons: reasons, score: score))
        }
        return suspects.sorted { $0.score == $1.score ? $0.imageName < $1.imageName : $0.score > $1.score }
    }

    private static func appBundleDirectory(of path: String) -> String? {
        if let app = path.range(of: ".app/") {
            return String(path[..<app.upperBound])
        }
        return path.hasSuffix(".app") ? path + "/" : nil
    }

    private static func origin(of image: BinaryImage, bundleDirectory: String?) -> Origin {
        if tweakDirectories.contains(where: image.path.contains) {
            return .injectedTweak
        }
        if image.source == "S" || applePrefixes.contains(where: image.path.hasPrefix) {
            return .apple
        }
        if let bundleDirectory, image.path.hasPrefix(bundleDirectory) {
            return .ownBundle
        }
        if image.path.hasPrefix("/cores/") || bootstrapHooks.contains((image.path as NSString).lastPathComponent) {
            return .bootstrapHook
        }
        return .thirdParty
    }
}
