import Foundation

/// `~/Documents/wiki.qaq.apelin` and the directories beneath it.
public struct DataFolder: Sendable, Equatable {
    public static let bundleIdentifier = "wiki.qaq.apelin"

    public let root: URL

    public init(home: String) {
        root = URL(fileURLWithPath: home, isDirectory: true)
            .appendingPathComponent("Documents", isDirectory: true)
            .appendingPathComponent(Self.bundleIdentifier, isDirectory: true)
    }

    public init(root: URL) {
        self.root = root
    }

    public var projects: URL {
        folder("Projects")
    }

    public var sdks: URL {
        folder("SDKs")
    }

    public var environment: URL {
        folder("Environment")
    }

    public var toolchains: URL {
        environment.appendingPathComponent("Toolchains", isDirectory: true)
    }

    public var toolchainRegistry: URL {
        toolchains.appendingPathComponent("registry.json")
    }

    public var sdkRegistry: URL {
        sdks.appendingPathComponent(".registry", isDirectory: true)
    }

    public var sessions: URL {
        folder("sessions")
    }

    public var backups: URL {
        folder("backups")
    }

    public var skills: URL {
        folder("skills")
    }

    public var exports: URL {
        folder("Exports")
    }

    public var console: URL {
        folder("console")
    }

    public var consoleInbox: URL {
        console.appendingPathComponent("inbox", isDirectory: true)
    }

    public var consoleRunning: URL {
        console.appendingPathComponent("running", isDirectory: true)
    }

    public var consoleDone: URL {
        console.appendingPathComponent("done", isDirectory: true)
    }

    public var consoleOut: URL {
        console.appendingPathComponent("out", isDirectory: true)
    }

    public func project(named name: String) -> URL? {
        ProjectName.validate(name) == nil ? projects.appendingPathComponent(name, isDirectory: true) : nil
    }

    /// Removes one real project directory without following symlinks.
    public func removeProject(named name: String) throws {
        guard let project = project(named: name),
              let rootPath = CanonicalPath.resolve(root.path),
              let projectsPath = CanonicalPath.resolve(projects.path),
              projectsPath == rootPath + "/Projects"
        else { throw CocoaError(.fileWriteInvalidFileName) }
        var metadata = stat()
        if lstat(project.path, &metadata) != 0 {
            if errno == ENOENT {
                return
            }
            throw SafeFile.posixError()
        }
        guard metadata.st_mode & S_IFMT == S_IFDIR,
              let projectPath = CanonicalPath.resolve(project.path),
              projectPath == projectsPath + "/" + name
        else { throw CocoaError(.fileWriteInvalidFileName) }
        try FileManager.default.removeItem(at: project)
    }

    /// Creates each missing level from `root` down to `url` without following symlinks.
    public func makeLevels(to url: URL) throws {
        let rootPath = root.path, target = url.path
        guard !CanonicalPath.components(target).contains(".."),
              CanonicalPath.isCanonical(target, inside: rootPath)
        else { throw CocoaError(.fileWriteInvalidFileName) }
        var current = rootPath
        for component in CanonicalPath.components(String(target.dropFirst(rootPath.count))) {
            current += "/" + component
            var metadata = stat()
            if lstat(current, &metadata) == 0 {
                guard metadata.st_mode & S_IFMT == S_IFDIR else { throw CocoaError(.fileWriteFileExists) }
                continue
            }
            guard mkdir(current, 0o755) == 0 || errno == EEXIST else { throw SafeFile.posixError() }
        }
    }

    private func folder(_ name: String) -> URL {
        root.appendingPathComponent(name, isDirectory: true)
    }
}
