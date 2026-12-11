import ApelinCore
import ApelinProtocol
import Foundation
import LocalAuthentication
import UniformTypeIdentifiers

// MARK: - RoothideRoot

func runRoothideRootTests() {
    let parent = "/var/containers/Bundle/Application"
    // 0x01 ^ 0x23 ^ 0x45 ^ 0x67 ^ 0x89 ^ 0xAB ^ 0xCD == 0xEF
    require(RoothideRoot.containing(parent + "/.jbroot-0123456789ABCDEF/Applications/Example.app") == parent + "/.jbroot-0123456789ABCDEF")
    require(RoothideRoot.containing("/private" + parent + "/.jbroot-0123456789abcdef/usr/libexec/exampled") == "/private" + parent + "/.jbroot-0123456789abcdef")
    require([
        "/var/jb/Applications/Example.app", "/private/preboot/hash/dopamine/procursus/Applications/Example.app",
        parent + "/.jbroot-0123456789ABCDEE/Applications/Example.app", parent + "/.jbroot-test/Applications/Example.app",
        parent + "/.jbroot-+123456789ABCDEF/Applications/Example.app", "/var/jb/Applications/Example.app/.jbroot/Applications/Example.app", "",
    ].allSatisfy { RoothideRoot.containing($0) == nil })

    let saved: [(String, String?)] = ["HOME", "CFFIXED_USER_HOME"].map { ($0, getenv($0).map { String(cString: $0) }) }
    defer { saved.forEach { k, v in _ = v.map { setenv(k, $0, 1) } ?? unsetenv(k) } }
    let container = "/private/var/mobile/Containers/Data/Application/0F1E2D3C-0000-4000-8000-000000000000"
    setenv("CFFIXED_USER_HOME", container, 1)
    setenv("HOME", container, 1)
    require(NSHomeDirectory() == container)
    require(RoothideRoot.mobileHome(for: parent + "/.jbroot-0123456789ABCDEF/Applications/Apelin.app") == parent + "/.jbroot-0123456789ABCDEF/var/mobile")
    require(RoothideRoot.mobileHome(for: "/private" + parent + "/.jbroot-0123456789abcdef/usr/libexec/apelind") == "/private" + parent + "/.jbroot-0123456789abcdef/var/mobile")
    require(["/var/jb/Applications/Apelin.app", "/private/preboot/hash/dopamine/procursus/Applications/Apelin.app", "/private/preboot/hash/dopamine/procursus/usr/libexec/apelind"]
        .allSatisfy { RoothideRoot.mobileHome(for: $0) == "/var/mobile" })
    print("ok: RoothideRoot")
}

// MARK: - MessageImageLayout

func runMessageImageLayoutTests() {
    let albums: [[CGFloat]] = [
        [], [1], [16 / 9], [9 / 16], [1, 1], [2, 2], [0.6, 1.7, 1], [1.7, 0.6, 1],
        [1, 1, 1, 1], [1.7, 1, 0.7, 1.3], [0, .nan, .infinity, -1],
    ] + (5 ... 20).map { count in (0 ..< count).map { [CGFloat(0.6), 1, 1.7][$0 % 3] } }

    for width: CGFloat in [1, 60, 320, 540] {
        for ratios in albums {
            let frames = MessageImageLayout.frames(aspectRatios: ratios, width: width)
            require(frames.count == ratios.count && frames.enumerated().allSatisfy { index, frame in
                frame.width.isFinite && frame.height.isFinite && frame.width > 0 && frame.height > 0
                    && frame.minX >= 0 && frame.minY >= 0 && frame.maxX <= width + 0.0001
                    && frames.prefix(index).allSatisfy { let o = frame.intersection($0); return o.isNull || o.width < 0.0001 || o.height < 0.0001 }
            })
        }
    }

    require(MessageImageLayout.frames(aspectRatios: [1], width: 0).isEmpty)
    require(MessageImageLayout.frames(aspectRatios: [2], width: 320)[0].size == CGSize(width: 320, height: 160))
    let portrait = MessageImageLayout.frames(aspectRatios: [0.6, 1.5, 1], width: 320)
    require(portrait[0].height > portrait[1].height && portrait[1].minX == portrait[2].minX)
    require(albums.filter { !$0.isEmpty }.allSatisfy { ratios in
        let nat = MessageImageLayout.frames(aspectRatios: ratios, width: 320)
        let lim = MessageImageLayout.frames(aspectRatios: ratios, width: 320, maximumHeight: 120)
        return lim.count == ratios.count && lim.allSatisfy { $0.maxX <= 320.0001 && $0.maxY <= 120.0001 }
            && zip(nat, lim).allSatisfy { abs($0.width / $0.height - $1.width / $1.height) < 0.0001 }
    })

    let maxF = CGFloat.greatestFiniteMagnitude
    let fitted: ([CGSize?], CGFloat, CGFloat) -> [CGRect] = { naturals, width, maxH in
        MessageImageLayout.frames(aspectRatios: naturals.map { $0.map { $0.width / $0.height } ?? 1 }, naturalSizes: naturals, width: width, maximumHeight: maxH)
    }

    let singleFits: [(CGFloat, CGFloat, CGFloat, CGFloat, CGFloat)] = [
        (40, 40, maxF, 40, 40), (80, 40, maxF, 80, 40), (60, 30, maxF, 64, 32), (16, 16, maxF, 32, 32),
        (29, 29, maxF, 32, 32), (10, 100, maxF, 32, 320), (10, 100, 200, 20, 200),
    ]
    require(singleFits.allSatisfy { w, h, mh, ew, eh in
        let s = fitted([CGSize(width: w, height: h)], 320, mh)[0].size
        return abs(s.width - ew) < 0.001 && abs(s.height - eh) < 0.001
    })

    let shot = CGSize(width: 1290 / 3, height: 2796 / 3)
    require(fitted([shot], 320, 280) == MessageImageLayout.frames(aspectRatios: [shot.width / shot.height], width: 320, maximumHeight: 280))
    require(fitted([nil], 320, maxF) == MessageImageLayout.frames(aspectRatios: [1], width: 320)
        && fitted([CGSize(width: 40, height: 40), nil], 320, maxF) == MessageImageLayout.frames(aspectRatios: [1, 1], width: 320))
    require(fitted([CGSize(width: 2000, height: 1500), CGSize(width: 40, height: 40)], 320, maxF) == MessageImageLayout.frames(aspectRatios: [2000 / 1500, 1], width: 320))
    require(fitted([CGSize(width: 40, height: 40), CGSize(width: 40, height: 40)], 320, maxF)
        .allSatisfy { $0.width <= 40.001 && $0.width >= 40 - MessageImageLayout.spacing && abs($0.width - $0.height) < 0.001 })
    require((2 ... 9).allSatisfy { count in
        [CGFloat(4), 8, 16, 31].allSatisfy { side in
            fitted(Array(repeating: CGSize(width: side, height: side), count: count), 320, maxF)
                .allSatisfy { min($0.width, $0.height) >= MessageImageLayout.minimumSide - 0.001 }
        }
    })

    let naturalCases: [[CGSize?]] = [
        [CGSize(width: 12, height: 300)], [CGSize(width: 300, height: 12)], [CGSize(width: 3000, height: 20)],
        [CGSize(width: 8, height: 8), CGSize(width: 900, height: 600), CGSize(width: 20, height: 50)],
        (0 ..< 7).map { CGSize(width: 24 + CGFloat($0) * 30, height: 64) },
    ]
    require(naturalCases.allSatisfy { naturals in
        [(CGFloat(320), CGFloat(280)), (60, 40), (540, maxF)].allSatisfy { width, height in
            let full = MessageImageLayout.frames(aspectRatios: naturals.map { $0.map { $0.width / $0.height } ?? 1 }, width: width, maximumHeight: height)
            let small = fitted(naturals, width, height)
            let fullW = full.map(\.maxX).max() ?? 0, fullH = full.map(\.maxY).max() ?? 0
            return small.count == naturals.count && small.allSatisfy { $0.maxX <= fullW + 0.001 && $0.maxY <= fullH + 0.001 && $0.width > 0 && $0.height > 0 }
        }
    })
    print("ok: MessageImageLayout")
}

// MARK: - TokenClimb

func runTokenClimbTests() {
    var climb = TokenClimb(at: 0)
    require(climb.figure(at: 0) == 0 && climb.hasArrived(at: 0))
    climb.aim(at: 1000, within: TokenClimb.running, at: 10)
    require(climb.figure(at: 10) == 0 && climb.figure(at: 12.5) == 500 && !climb.hasArrived(at: 14.9) && climb.figure(at: 15) == 1000 && climb.hasArrived(at: 15) && climb.figure(at: 99) == 1000)
    climb.aim(at: 1000, within: TokenClimb.running, at: 12.5)
    require(climb.figure(at: 15) == 1000)

    var rising = TokenClimb(at: 0)
    rising.aim(at: 1000, within: TokenClimb.running, at: 0)
    rising.aim(at: 2000, within: TokenClimb.running, at: 2.5)
    let samples = (0 ... 100).map { rising.figure(at: 2.5 + Double($0) * 0.05) }
    require(rising.figure(at: 2.5) == 500 && rising.figure(at: 7.5) == 2000 && zip(samples, samples.dropFirst()).allSatisfy { $0 <= $1 })

    var settling = TokenClimb(at: 0)
    settling.aim(at: 800, within: TokenClimb.running, at: 0)
    settling.aim(at: 800, within: TokenClimb.settling, at: 1)
    require(settling.figure(at: 1) == 160 && settling.figure(at: 1.5) == 800 && settling.hasArrived(at: 1.5))
    settling.aim(at: 900, within: TokenClimb.settling, at: 2)
    require(settling.figure(at: 2.25) == 850 && settling.figure(at: 2.5) == 900)

    var lower = TokenClimb(at: 0)
    lower.aim(at: 500, within: TokenClimb.running, at: 0)
    lower.aim(at: 50, within: TokenClimb.running, at: 1)
    require(lower.figure(at: 1) == 50 && lower.hasArrived(at: 1))
    print("ok: TokenClimb")
}

// MARK: - ComposerDrop

func runComposerDropTests() async throws {
    let provider: ([UTType]) -> NSItemProvider = { types in
        let item = NSItemProvider()
        types.forEach { item.registerDataRepresentation(forTypeIdentifier: $0.identifier, visibility: .all) { $0(Data(), nil); return nil } }
        return item
    }
    let pdf = provider([.pdf]), image = provider([.png, .jpeg]), text = provider([.utf8PlainText]), link = provider([.url]), folder = provider([.folder])
    require([[pdf], [image, text, link], []].allSatisfy { ComposerDropPolicy.accepts($0, fromThisApp: false, inputCovered: false) })
    require([[folder], [pdf, folder], [NSItemProvider()]].allSatisfy { !ComposerDropPolicy.accepts($0, fromThisApp: false, inputCovered: false) })
    require(!ComposerDropPolicy.accepts([pdf], fromThisApp: true, inputCovered: false) && !ComposerDropPolicy.accepts([pdf], fromThisApp: false, inputCovered: true))

    try await withScratch("apelin-composer-drop") { scratch in
        try scratch.write("notes.txt", "notes")
        require(NSItemProvider(contentsOf: scratch.url("notes.txt")).map { ComposerDropPolicy.accepts([$0], fromThisApp: false, inputCovered: false) } == true)
    }
    print("ok: ComposerDrop")
}

// MARK: - DeviceOwnerCheck

func runDeviceOwnerCheckTests() {
    let la = LAError.errorDomain
    require(DeviceOwnerCheck.passes(.cannotEvaluate(code: LAError.Code.passcodeNotSet.rawValue, domain: la))
        && DeviceOwnerCheck.passes(.evaluated(true)) && !DeviceOwnerCheck.passes(.evaluated(false)))
    let refused: [DeviceOwnerCheck.Outcome] = [
        .cannotEvaluate(code: LAError.Code.passcodeNotSet.rawValue, domain: "com.example"),
        .cannotEvaluate(code: nil, domain: nil), .threw(code: -1000, domain: la), .threw(code: nil, domain: nil),
    ] + [LAError.Code.biometryNotAvailable, .biometryNotEnrolled, .biometryLockout].map { .cannotEvaluate(code: $0.rawValue, domain: la) }
        + [LAError.Code.userCancel, .appCancel, .systemCancel, .authenticationFailed, .userFallback,
           .biometryLockout, .biometryNotAvailable, .biometryNotEnrolled, .notInteractive, .invalidContext, .passcodeNotSet].map { .threw(code: $0.rawValue, domain: la) }
    require(refused.allSatisfy { !DeviceOwnerCheck.passes($0) })
    print("ok: DeviceOwnerCheck")
}

// MARK: - Onboarding & ProjectBuildMethod

func runOnboardingTests() {
    let source = SDKSourceStatus(name: "Test", url: "https://example.com/sdks", enabled: true, branches: ["sdk/iPhoneOS27.1", "sdk/iPhoneOS18.5", "sdk/iPhoneOS17.4", "sdk/iPhoneOS27.0", "sdk/iPhoneOSfoo"])
    let sdks = SDKListResponse(sources: [source])
    let c = ToolchainCatalogProduct(productID: "c", version: "28.0", size: 1, newestSDK: "27", supportsSwift: false)
    let swift = ToolchainCatalogProduct(productID: "swift", version: "27.0", size: 1, newestSDK: "27", supportsSwift: true, compatibility: .init(recommendedSDK: "27.0", recommendedSwiftSDK: "27.0"))
    let refused = ToolchainCatalogProduct(productID: "refused", version: "99.0", size: 1, unsupportedReason: "No host support", newestSDK: "27", supportsSwift: true)
    let unknown = ToolchainCatalogProduct(productID: "unknown", version: "unknown", size: 1, supportsSwift: true)

    let resolved = WelcomeEnvironmentRecommendation.resolve(catalog: [refused, c, swift, unknown], status: .init(), sdks: sdks)
    require(resolved?.toolchain.productID == "swift" && resolved?.sdk.version == "27.0" && resolved?.sdk.installed == false
        && WelcomeEnvironmentRecommendation.resolve(catalog: [refused], status: .init(), sdks: sdks) == nil)

    let bootstrap = [refused, c, swift].map { var p = $0; p.unsupportedReason = HostSigning.bootstrapRefusal; return p }
    require(WelcomeEnvironmentRecommendation.resolve(catalog: bootstrap, status: .init(), sdks: sdks) == nil
        && WelcomeEnvironmentRecommendation.commonRefusal(in: bootstrap) == HostSigning.bootstrapRefusal
        && WelcomeEnvironmentRecommendation.commonRefusal(in: [refused, c]) == nil
        && WelcomeEnvironmentRecommendation.commonRefusal(in: [refused, bootstrap[1]]) == nil
        && WelcomeEnvironmentRecommendation.commonRefusal(in: []) == nil)
    require(WelcomeEnvironmentIntroduction(catalog: bootstrap) == .refusal(HostSigning.bootstrapRefusal)
        && WelcomeEnvironmentIntroduction(catalog: [refused]) == .refusal("No host support")
        && WelcomeEnvironmentIntroduction(catalog: [refused, c, swift]) == .recommendation
        && WelcomeEnvironmentIntroduction(catalog: []) == .recommendation)

    let catalogue = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Apelin/Resources/Localizable.xcstrings")
    let strings = (try? JSONSerialization.jsonObject(with: Data(contentsOf: catalogue)) as? [String: Any])?["strings"] as? [String: Any]
    require(strings?[HostSigning.bootstrapRefusal] != nil, "catalogue keys roothide Bootstrap refusal")

    require(WelcomeEnvironmentRecommendation.resolve(catalog: [swift], status: .init(), sdks: .init(sources: [.init(name: "Old", url: "https://example.com", enabled: true, branches: ["sdk/iPhoneOS18.5"])])) == nil)
    let old = ToolchainCatalogProduct(productID: "old", version: "15.3", size: 1, newestSDK: "17.4", supportsSwift: false)
    require(WelcomeEnvironmentRecommendation.resolve(catalog: [old], status: .init(), sdks: sdks)?.sdk.version == "17.4")

    let healthy = ToolchainRecord(id: "installed", version: "27.0", components: [.init(kind: .c, selfCheckPassed: true), .init(kind: .swift, selfCheckPassed: true)], origin: "swift https://example.com")
    let installedSDK = SDKRecord(id: "sdk", canonicalName: "iPhoneOS27.0", version: "27.0", path: "/fixture")
    var failed = healthy; failed.components = [.init(kind: .c, selfCheckPassed: false), .init(kind: .swift, selfCheckPassed: true)]
    require(WelcomeEnvironmentRecommendation.resolve(catalog: [swift], status: .init(toolchains: [healthy]), sdks: .init(sdks: [installedSDK], sources: [source]))?.isInstalled == true
        && WelcomeEnvironmentRecommendation.resolve(catalog: [swift], status: .init(toolchains: [failed]), sdks: .init(sdks: [installedSDK]))?.isInstalled == false)

    require((0 ..< 100).allSatisfy { _ in let d = ProjectCreationDraft(); return d.isValid && ProjectName.validate(d.name) == nil && d.automaticallyName })
    var draft = ProjectCreationDraft(); let original = draft.name
    draft.avoidExisting([original.lowercased()]); require(draft.name.caseInsensitiveCompare(original) != .orderedSame)
    draft.edit("My Project"); draft.avoidExisting(["My Project"]); require(draft.name == "My Project" && !draft.automaticallyName)
    draft.edit(original); require(!draft.automaticallyName)
    draft.edit("../unsafe"); require(!draft.isValid)
    draft.edit("  Good Name  "); require(draft.isValid && draft.trimmedName == "Good Name")

    let build: JSONValue = .object(["steps": .array([.object(["type": .string("compile")])])])
    let script: JSONValue = .object(["script": .string("apelin/build.sh")])
    require(["tweak", "app", "cli", "preferences"].allSatisfy { ProjectBuildMethod(manifest: .object(["projectID": .string("p"), "kind": .string($0), "build": build])) == .description })
    require([
        .object(["kind": .string("workspace"), "buildSystem": .string("external"), "external": script]),
        .object(["kind": .string("workspace"), "external": script]),
    ].allSatisfy { ProjectBuildMethod(manifest: $0) == .script })
    require([
        .object(["projectID": .string("w"), "kind": .string("workspace"), "buildSystem": .string("external")]),
        .object(["kind": .string("workspace")]), .object(["kind": .string("workspace"), "build": build]),
        .object(["kind": .string("tweak"), "buildSystem": .string("external"), "build": build]),
        .object(["kind": .string("workspace"), "external": .object(["script": .string("")])]),
    ].allSatisfy { ProjectBuildMethod(manifest: $0) == .missingScript })
    require([.object(["kind": .string("tweak")]), .object(["kind": .string("tweak"), "build": .null]), .object(["build": build]), .array([])]
        .allSatisfy { ProjectBuildMethod(manifest: $0) == .missingDescription })
    require(ProjectBuildMethod.script.canBuild && ProjectBuildMethod.description.blocker == nil && !ProjectBuildMethod.missingScript.canBuild && ProjectBuildMethod.missingScript.shortBlocker != nil)
    print("ok: Onboarding")
}
