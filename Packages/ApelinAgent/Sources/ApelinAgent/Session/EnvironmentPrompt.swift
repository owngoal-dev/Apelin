import ApelinCore
import ApelinProtocol
import Darwin
import Foundation

/// Constant device facts (iOS version, model, arm64e, CPU features) used to match Apple toolchains.
struct DeviceFacts: Sendable, Equatable {
    var osVersion: String
    var machine: String
    var arm64e: Bool
    var cpuFeatures: [String: Bool]

    static let toolchainFeatures = ["FEAT_LRCPC", "FEAT_SHA3", "FEAT_DotProd"]

    static let current: DeviceFacts = {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        let os = v.patchVersion == 0 ? "\(v.majorVersion).\(v.minorVersion)" : "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
        var subtype: Int32 = 0
        var size = MemoryLayout<Int32>.size
        // CPU_SUBTYPE_ARM64E is not imported by Swift.
        let arm64e = sysctlbyname("hw.cpusubtype", &subtype, &size, nil, 0) == 0 && subtype == 2
        return DeviceFacts(osVersion: os, machine: machine() ?? "unknown", arm64e: arm64e, cpuFeatures: Dictionary(uniqueKeysWithValues: toolchainFeatures.map { ($0, HostCPU.has($0)) }))
    }()

    private static func machine() -> String? {
        var size = 0
        guard sysctlbyname("hw.machine", nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctlbyname("hw.machine", &buffer, &size, nil, 0) == 0 else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
    }
}

/// Deterministic `# Environment` section for the system prompt (sorted, no timestamps or durations).
enum EnvironmentPrompt {
    struct Inputs {
        var registered: RegisteredEnvironment
        var binding: ProjectManifestBinding?
        var inProject: Bool
        var device: DeviceFacts
        var installRoot: String?
        var home: String
        var commandsFound: Set<String>?
        var readOnlyRoots: ReadOnlyRoots = .none
        var toolExtensions: [OfferedToolExtension] = []
        var environment: DevelopmentEnvironment {
            DevelopmentEnvironment.resolve(registered, binding: binding)
        }
    }

    static let probedCommands = ["cmake", "dpkg-deb", "git", "ldid", "make", "ninja", "perl", "python3", "xcrun"]
    static let earlierRetargetMark = "set up by an earlier version of Apelin"

    static func commandsFound(installRoot: String) -> Set<String> {
        let directories = DevelopmentEnvironment.searchPath(installRoot: installRoot)
        return Set(probedCommands.filter { name in directories.contains { FileManager.default.isExecutableFile(atPath: $0 + "/" + name) } })
    }

    static func inputs(_ configuration: AgentSessionConfiguration, root: ScopedRoot, device: DeviceFacts, toolExtensions: [OfferedToolExtension] = []) -> Inputs {
        let inProject = !configuration.project.isTemporary
        return Inputs(
            registered: RegisteredEnvironment.read(DataFolder(root: configuration.dataRoot.url)),
            binding: inProject ? ProjectManifestBinding.read(projectDirectory: root.path) : nil,
            inProject: inProject,
            device: device,
            installRoot: configuration.installRoot,
            home: configuration.dataRoot.home.path,
            commandsFound: configuration.installRoot.map(commandsFound(installRoot:)),
            readOnlyRoots: ReadOnlyRoots(installRoot: configuration.installRoot, dataRoot: configuration.dataRoot),
            toolExtensions: toolExtensions,
        )
    }

    static func section(_ inputs: Inputs) -> String {
        let environment = inputs.environment
        var lines = ["# Environment", deviceLine(inputs.device)]
        let bootstrap = inputs.installRoot.map { BuildBootstrap.resolve(installRoot: $0, home: inputs.home) }
        if let installRoot = inputs.installRoot, let bootstrap {
            lines.append("- Bootstrap: \(bootstrap.rawValue), install root \(installRoot).")
        }
        lines += toolchainLines(inputs, environment: environment)
        lines += sdkLines(inputs, environment: environment)
        lines += bindingLines(inputs, environment: environment)
        lines.append(preparedLine(inputs, environment: environment))
        lines.append("- shell_run's environment is already set: run a command directly or with `bash -c`, never through a login shell (`bash -l`, `sh -l`), whose profile builds PATH again.")
        if bootstrap == .roothide {
            // Roothide tools chroot to jbroot while Apple compilers see the real root; jbroot also renames on reboot (#34).
            lines.append("- On roothide the bootstrap's shell and tools see the bootstrap as `/` and the real root as `/rootfs`, so `pwd -P`, `realpath` and the like print `/var/mobile/…` or `/rootfs/…` for a path the toolchain's compilers know by another name: give the compilers paths relative to the working directory, or under `$APELIN_PROJECT_ROOT`, the project's real path.")
            lines.append("- roothide can rename the install root when the device is rebooted or jailbroken again, and everything under it moves: Apelin's data folder (in the jbroot's own `var/mobile`), the project's real path, `$APELIN_PROJECT_ROOT`, `$APELIN_TOOLCHAIN_BIN`, `SDKROOT`, every toolchain and SDK path above. Never write such a path into anything that outlives this run (project files, build scripts, Makefiles, AGENTS.md or CLAUDE.md, memory, skills, package scripts, code): code finds it at run time as roothide's `jbroot()` does (the apelin-bootstrap-paths skill's `ApelinBootstrapPath()`), plists and maintainer scripts use `@PREFIX@` and `@ROOTFS@`, and a script uses the variables Apelin sets when it runs or paths relative to the project.")
        }
        if let found = inputs.commandsFound {
            lines.append(commandsLine(found))
        }
        if let line = readOnlyLine(inputs.readOnlyRoots) {
            lines.append(line)
        }
        lines += ToolExtensionOffer.environmentLines(inputs.toolExtensions)
        // Sanitize mobile-writable registry strings so nothing breaks out of its line.
        return lines.map(ProjectTree.printable).joined(separator: "\n")
    }

    private static func deviceLine(_ device: DeviceFacts) -> String {
        let present = device.cpuFeatures.filter(\.value).keys.sorted()
        let missing = device.cpuFeatures.filter { !$0.value }.keys.sorted()
        let has = present.isEmpty ? "none" : present.joined(separator: ", ")
        let lacks = missing.isEmpty ? "none missing" : "missing " + missing.joined(separator: ", ")
        return "- Device: \(device.machine)\(device.arm64e ? " (arm64e)" : ""), iOS \(device.osVersion); CPU features: \(has); \(lacks)."
    }

    private static func toolchainLines(_ inputs: Inputs, environment: DevelopmentEnvironment) -> [String] {
        let toolchains = inputs.registered.toolchains.sorted { $0.id < $1.id }
        guard !toolchains.isEmpty else { return ["- Toolchains: none installed. Building needs one: the user sets it up in Settings ▸ Toolchains."] }
        var lines = ["- Toolchains (each registered only after its installed tools passed the self-test; the user removes one in Settings ▸ Toolchains):"]
        for record in toolchains {
            var facts = ["Command Line Tools \(record.version)", languages(record)]
            if let host = record.compatibility?.minimumHost {
                let swiftSuffix = record.swiftRequirements.flatMap { swiftPassed(record) && $0.minimumHost != host ? " (Swift on \($0.minimumHost)+)" : nil } ?? ""
                facts.append("runs on iOS \(host)+\(swiftSuffix)")
            }
            facts.append("reads SDKs up to \(record.newestSDK ?? "any version")")
            if let selfTest = selfTestSummary(record) {
                facts.append(selfTest)
            }
            var marks: [String] = []
            if record.id == inputs.registered.defaultToolchainID {
                marks.append("default")
            }
            if inputs.inProject, record.id == inputs.binding?.toolchainID {
                marks.append("this project's")
            }
            if record.id == environment.toolchain?.record.id {
                marks.append("prepared")
            }
            if record.predatesCurrentRetarget {
                marks.append(earlierRetargetMark)
            }
            let markText = marks.isEmpty ? "" : " " + sentence(marks) + "."
            let toolsText = record.path.flatMap(ToolchainLayout.binDirectory(installedAt:)).map { " Tools: \($0)" }
                ?? " Its folder is missing: reinstall it in Settings ▸ Toolchains."
            lines.append("  - \(record.id): " + facts.joined(separator: "; ") + "." + markText + toolsText)
        }
        if toolchains.contains(where: \.predatesCurrentRetarget) {
            lines.append("  - A toolchain marked \(earlierRetargetMark): " + InstalledToolchain.earlierRetargetFacts)
        }
        return lines
    }

    private static func sdkLines(_ inputs: Inputs, environment: DevelopmentEnvironment) -> [String] {
        let sdks = inputs.registered.sdks
        guard !sdks.isEmpty else { return ["- SDKs: none registered. Building needs one: the user imports it in Settings ▸ SDKs."] }
        let prepared = environment.toolchain?.record
        return ["- iPhoneOS SDKs (registered; the user removes one in Settings ▸ SDKs):"] + sdks.map { record in
            var marks: [String] = []
            if inputs.inProject, record.id == inputs.binding?.sdkID {
                marks.append("this project's")
            }
            if record.id == environment.sdk?.record.id {
                marks.append("prepared")
            }
            if let prepared, !SDKVersionLimit.allows(sdkVersion: record.version, newestSDK: prepared.newestSDK) {
                marks.append("too new for the prepared toolchain")
            }
            return "  - \(record.id): iOS \(record.version) at \(record.path)." + (marks.isEmpty ? "" : " " + sentence(marks) + ".")
        }
    }

    private static func bindingLines(_ inputs: Inputs, environment: DevelopmentEnvironment) -> [String] {
        guard inputs.inProject, let binding = inputs.binding else { return [] }
        var lines: [String] = []
        if let id = binding.toolchainID.map({ String($0.prefix(200)) }), environment.toolchain?.source != .project {
            lines.append("- This project binds toolchain \(id), which is not installed here: its builds fail until it is set up or the project is bound to an installed one.")
        }
        if let id = binding.sdkID.map({ String($0.prefix(200)) }), environment.sdk?.source != .project {
            lines.append("- This project binds SDK \(id), which is not registered here: its builds fail until it is imported or the project is bound to a registered one.")
        }
        return lines
    }

    private static func commandsLine(_ found: Set<String>) -> String {
        let missing = probedCommands.filter { !found.contains($0) }
        let listed = found.isEmpty ? "none of " + probedCommands.joined(separator: ", ") : found.sorted().joined(separator: ", ")
        var line = "- Also on shell_run's PATH: \(listed)."
        if !found.isEmpty, !missing.isEmpty {
            line += " Not installed: " + missing.joined(separator: ", ") + "."
        }
        if found.contains("dpkg-deb") {
            line += " dpkg-deb builds a package only inside a workspace's declared build script, which apelin_project_build runs; never build one with it yourself."
        }
        return line + " The bootstrap's other commands are not macOS's (GNU sed, a different plutil): read a Mac build script's commands before running it, and say what is missing rather than looking for it."
    }

    private static func readOnlyLine(_ roots: ReadOnlyRoots) -> String? {
        guard let described = roots.described else { return nil }
        let suffix = roots.developmentExtensions != nil
            ? " The headers a template's support component adds, such as the Preferences framework's, are in `<extension id>/support/include` there."
            : ""
        return "- file_read, file_list, file_grep and file_find also read, never write, an absolute path inside \(described)." + suffix
    }

    private static func preparedLine(_ inputs: Inputs, environment: DevelopmentEnvironment) -> String {
        guard let toolchain = environment.toolchain else {
            return "- shell_run has no Apelin compiler until a toolchain is installed. Do not search the device for one; ask the user to set one up."
        }
        guard environment.sdk != nil else {
            return "- shell_run has the prepared toolchain's tools first on PATH, but no SDK it reads is registered. Do not search for one; ask the user to import one."
        }
        let target = environment.deploymentTarget
        let whose = inputs.binding?.deploymentTarget == target ? "this project's deployment target"
            : inputs.inProject ? "Apelin's default" : "Apelin's default; this chat has no project"
        let swift = swiftPassed(toolchain.record) ? "; swiftc takes the SDK too but needs -target arm64-apple-ios\(target). " : ". "
        let retarget = inputs.registered.toolchains.contains(where: \.predatesCurrentRetarget)
            ? ", but for a toolchain an earlier version of Apelin set up when the tools it lacks are needed. "
            : ". "
        return "- shell_run and the user's terminal already have the toolchain and SDK marked prepared: "
            + "the toolchain's tools first on PATH, SDKROOT set to the SDK, IPHONEOS_DEPLOYMENT_TARGET=\(target) (\(whose)). "
            + "clang, clang++, ld, lipo and the other tools are found by name and build for iOS against that SDK "
            + "without -isysroot or -target (pass -arch arm64 or arm64e)\(swift)"
            + "So do not look for compilers, SDKs or paths, and never set up or import again a toolchain or SDK listed here\(retarget)"
            + "A project with an Apelin build description builds with apelin_project_build."
    }

    private static func languages(_ record: ToolchainRecord) -> String {
        let names = record.components.sorted { $0.kind.rawValue < $1.kind.rawValue }.compactMap { component -> String? in
            switch component.kind {
            case .c: return component.selfCheckPassed == true ? "C, C++, Objective-C" : "C (failed its self-check)"
            case .swift:
                let version = record.swiftRequirements.map { " \($0.version)" } ?? ""
                return component.selfCheckPassed == true ? "Swift\(version)" : "Swift\(version) (failed its self-check)"
            case .auxiliary: return nil
            }
        }
        return names.isEmpty ? "no components" : names.joined(separator: ", ")
    }

    private static func swiftPassed(_ record: ToolchainRecord) -> Bool {
        record.components.contains { $0.kind == .swift && $0.selfCheckPassed == true }
    }

    private static func selfTestSummary(_ record: ToolchainRecord) -> String? {
        guard let results = record.selfTests, !results.isEmpty else { return nil }
        var summary = "self-test \(results.filter(\.passed).count)/\(results.count) passed"
        if let sdk = record.selfTestSDK {
            summary += " against SDK \(sdk)"
        }
        let failed = results.filter { !$0.passed }.map { "\($0.language) \($0.architecture)" }
        if !failed.isEmpty {
            summary += " (failed: " + failed.prefix(3).joined(separator: ", ") + (failed.count > 3 ? ", …" : "") + ")"
        }
        return summary
    }

    private static func sentence(_ marks: [String]) -> String {
        let text = marks.joined(separator: ", ")
        return text.prefix(1).uppercased() + text.dropFirst()
    }
}
