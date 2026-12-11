import Foundation

public enum Bootstrap: String, Codable, Sendable, CaseIterable, Comparable {
    case rootless, roothide
    public static func < (lhs: Bootstrap, rhs: Bootstrap) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public enum ProjectKind: String, Codable, Sendable { case app, tweak, cli, preferences }
public enum ProjectLanguage: String, Codable, Sendable { case c, objc, swift }
public enum ProductType: String, Codable, Sendable { case app, dylib, bundle, executable }
public enum Architecture: String, Codable, Sendable, CaseIterable { case arm64, arm64e }

public struct ProjectDocument: Codable, Sendable, Equatable {
    public typealias ArchitectureMap = ExtensionManifest.PerBootstrap<[Architecture]>
    public typealias DependsByBootstrap = ExtensionManifest.PerBootstrap<[String]>

    public var schemaVersion: Int
    public var projectID: String
    public var displayName: String?
    public var autoName: Bool?
    public var kind: ProjectKind
    public var template: TemplateSource
    public var environment: EnvironmentBinding
    public var language: ProjectLanguage
    public var deploymentTarget: String
    public var architectures: ArchitectureMap
    public var configurations: Configurations
    public var products: [Product]
    public var build: Build
    public var package: Package

    public struct TemplateSource: Codable, Sendable, Equatable {
        public var extensionID, templateID, version, digest: String
    }

    public struct Binding: Codable, Sendable, Equatable {
        public var id, digest: String
    }

    public struct EnvironmentBinding: Codable, Sendable, Equatable {
        public var toolchain, sdk: Binding
    }

    public struct Configuration: Codable, Sendable, Equatable {
        public var optimization: String
        public var debugInfo: Bool
        public var defines: [String: String]?
        public var cFlags, swiftFlags, linkFlags: [String]?
    }

    public struct Configurations: Codable, Sendable, Equatable {
        public var Debug, Release: Configuration
    }

    public struct ExtensionSupport: Codable, Sendable, Equatable {
        public var `extension`, component: String
    }

    public struct Product: Codable, Sendable, Equatable {
        public var id: String
        public var type: ProductType
        public var name: String
        public var sources: [String]
        public var headerSearchPaths, resources: [String]?
        public var infoPlist, entitlements, installName: String?
        public var objcARC: Bool?
        public var frameworks, weakFrameworks, libraries, frameworkSearchPaths, librarySearchPaths: [String]?
        public var extensionSupport: [ExtensionSupport]?
        public var effectiveInstallName: String {
            installName ?? "@rpath/\(name).dylib"
        }
    }

    public enum StripStyle: String, Codable, Sendable { case debug, nonGlobal = "non-global" }
    public enum ScriptInterpreter: String, Codable, Sendable { case sh, bash, zsh, python3, perl }

    public enum Step: Codable, Sendable, Equatable {
        case compile(product: String, flags: [String])
        case link(product: String, flags: [String])
        case bundleResources(product: String)
        case lipo(product: String)
        case dsym(product: String)
        case strip(product: String, style: StripStyle)
        case sign(product: String)
        case script(id: String, interpreter: ScriptInterpreter, file: String, arguments: [String], inputs: [String], outputs: [String])

        public var typeName: String {
            switch self {
            case .compile: "compile"
            case .link: "link"
            case .bundleResources: "bundle-resources"
            case .lipo: "lipo"
            case .dsym: "dsym"
            case .strip: "strip"
            case .sign: "sign"
            case .script: "script"
            }
        }

        public var product: String? {
            switch self {
            case let .compile(p, _), let .link(p, _), let .bundleResources(p), let .lipo(p), let .dsym(p), let .strip(p, _), let .sign(p): p
            case .script: nil
            }
        }

        private enum Keys: String, CodingKey {
            case type, product, flags, style, identity, id, interpreter, file, arguments, inputs, outputs, requiresApproval
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            let type = try c.decode(String.self, forKey: .type)
            func product() throws -> String {
                try c.decode(String.self, forKey: .product)
            }
            switch type {
            case "compile": self = try .compile(product: product(), flags: c.decodeIfPresent([String].self, forKey: .flags) ?? [])
            case "link": self = try .link(product: product(), flags: c.decodeIfPresent([String].self, forKey: .flags) ?? [])
            case "bundle-resources": self = try .bundleResources(product: product())
            case "lipo": self = try .lipo(product: product())
            case "dsym": self = try .dsym(product: product())
            case "strip": self = try .strip(product: product(), style: c.decodeIfPresent(StripStyle.self, forKey: .style) ?? .nonGlobal)
            case "sign": self = try .sign(product: product())
            case "script":
                self = try .script(
                    id: c.decode(String.self, forKey: .id), interpreter: c.decode(ScriptInterpreter.self, forKey: .interpreter),
                    file: c.decode(String.self, forKey: .file), arguments: c.decodeIfPresent([String].self, forKey: .arguments) ?? [],
                    inputs: c.decodeIfPresent([String].self, forKey: .inputs) ?? [], outputs: c.decodeIfPresent([String].self, forKey: .outputs) ?? [],
                )
            default: throw DecodingError.dataCorruptedError(forKey: .type, in: c, debugDescription: "unknown step \(type)")
            }
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: Keys.self)
            try c.encode(typeName, forKey: .type)
            switch self {
            case let .compile(p, flags), let .link(p, flags):
                try c.encode(p, forKey: .product)
                if !flags.isEmpty {
                    try c.encode(flags, forKey: .flags)
                }
            case let .bundleResources(p), let .lipo(p), let .dsym(p): try c.encode(p, forKey: .product)
            case let .strip(p, style): try c.encode(p, forKey: .product); try c.encode(style, forKey: .style)
            case let .sign(p): try c.encode(p, forKey: .product); try c.encode("adhoc", forKey: .identity)
            case let .script(id, interpreter, file, arguments, inputs, outputs):
                try c.encode(id, forKey: .id); try c.encode(interpreter, forKey: .interpreter); try c.encode(file, forKey: .file)
                try c.encode(arguments, forKey: .arguments); try c.encode(inputs, forKey: .inputs)
                try c.encode(outputs, forKey: .outputs); try c.encode(true, forKey: .requiresApproval)
            }
        }
    }

    public struct Build: Codable, Sendable, Equatable { public var steps: [Step] }

    public struct LayoutEntry: Codable, Sendable, Equatable {
        public var path: String
        public var product, file, mode: String?
        public var substitutePrefix: Bool?
    }

    public struct TweakFilter: Codable, Sendable, Equatable {
        public var dylib: String
        public var bundles, executables, classes: [String]?
    }

    public struct MaintainerScripts: Codable, Sendable, Equatable {
        public var preinst, postinst, prerm, postrm: String?
        public var all: [(name: String, path: String)] {
            [("preinst", preinst), ("postinst", postinst), ("prerm", prerm), ("postrm", postrm)].compactMap { n, p in p.map { (n, $0) } }
        }
    }

    public struct Package: Codable, Sendable, Equatable {
        public var id, name, version, description: String
        public var longDescription: [String]?
        public var icon, depiction, sileoDepiction: String?
        public var author: String
        public var maintainer: String?
        public var section: String
        public var depends: [String]?
        public var dependsByBootstrap: DependsByBootstrap?
        public var recommends, suggests, conflicts, breaks, replaces, provides: [String]?
        public var layout: [LayoutEntry]
        public var maintainerScripts: MaintainerScripts?
        public var tweakFilter: TweakFilter?
    }

    public func configuration(_ name: ConfigurationName) -> Configuration {
        switch name {
        case .debug: configurations.Debug
        case .release: configurations.Release
        }
    }

    public func product(_ id: String) -> Product? {
        products.first { $0.id == id }
    }

    public init(document: JSONDocument) throws {
        self = try JSONDecoder().decode(ProjectDocument.self, from: JSONWriter.compact(document))
    }
}

public enum ConfigurationName: String, Codable, Sendable {
    case debug = "Debug"
    case release = "Release"
}
