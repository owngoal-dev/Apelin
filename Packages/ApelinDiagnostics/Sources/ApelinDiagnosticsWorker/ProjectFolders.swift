import ApelinCore
import ApelinProtocol
import Darwin
import Foundation

enum ProjectFolders {
    static func dsymDirectories(projectID: String, home: String) throws -> [URL] {
        let project = try find(projectID: projectID, home: home).url
        guard isSafeID(projectID, allowUnderscore: true) else { return [project] }
        let data = DataFolder(home: home).root
        let builds = data.appendingPathComponent("Builds", isDirectory: true).appendingPathComponent(projectID, isDirectory: true)
        guard let root = CanonicalPath.resolve(data.path),
              let resolved = CanonicalPath.resolve(builds.path),
              CanonicalPath.isCanonical(resolved, inside: root)
        else { return [project] }
        return [URL(fileURLWithPath: resolved, isDirectory: true), project]
    }

    static func manifest(projectID: String, home: String) throws -> JSONValue {
        try find(projectID: projectID, home: home).manifest
    }

    static func loadCheck(buildID: String, home: String) -> BuildLoadCheck? {
        guard !buildID.isEmpty, buildID.count <= 128, isSafeID(buildID, allowUnderscore: false) else { return nil }
        let path = DataFolder(home: home).root.appendingPathComponent("Builds/artifacts/\(buildID).json").path
        return read(path)?["loadCheck"].flatMap { try? $0.decode(BuildLoadCheck.self) }
    }

    private static func isSafeID(_ value: String, allowUnderscore: Bool) -> Bool {
        value.utf8.allSatisfy {
            (48 ... 57).contains($0) || (65 ... 90).contains($0) || (97 ... 122).contains($0) || $0 == 45 || (allowUnderscore && $0 == 95)
        }
    }

    private static func find(projectID: String, home: String) throws -> (url: URL, manifest: JSONValue) {
        guard !projectID.isEmpty, !CanonicalPath.containsNUL(projectID) else {
            throw ApelinError(.badRequest, "projectID must not be empty or contain NUL.")
        }
        guard let root = CanonicalPath.resolve(DataFolder(home: home).projects.path) else {
            throw ApelinError(.notFound, "There is no Projects folder yet. Create a project first.")
        }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []
        for name in names.sorted() where ProjectName.validate(name) == nil {
            guard let path = CanonicalPath.resolve(root + "/" + name),
                  CanonicalPath.isCanonical(path, inside: root),
                  CanonicalPath.components(path).count == CanonicalPath.components(root).count + 1,
                  let manifest = read(path + "/apelin-project.json"),
                  manifest["projectID"]?.stringValue == projectID
            else { continue }
            return (URL(fileURLWithPath: path, isDirectory: true), manifest)
        }
        throw ApelinError(.notFound, "No project has the ID \(projectID).")
    }

    private static func read(_ path: String) -> JSONValue? {
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG, metadata.st_size <= 1 << 20 else { return nil }
        return try? JSONCoding.decode(JSONValue.self, from: handle.readDataToEndOfFile())
    }
}

struct LoadPlan: Equatable {
    var marker: String
    var subsystem: String?
    var dylibPath: String
    var filterPlist: Data?

    private static func plistData(_ dictionary: [String: Any]) -> Data? {
        dictionary.isEmpty ? nil : try? PropertyListSerialization.data(fromPropertyList: ["Filter": dictionary], format: .xml, options: 0)
    }

    static func from(loadCheck check: BuildLoadCheck) -> LoadPlan {
        var dictionary: [String: Any] = [:]
        for (values, name) in [(check.bundles, "Bundles"), (check.executables, "Executables"), (check.classes, "Classes")] where !values.isEmpty {
            dictionary[name] = values
        }
        return LoadPlan(
            marker: check.marker,
            subsystem: check.markerSubsystem,
            dylibPath: check.dylibInstalledPath,
            filterPlist: plistData(dictionary),
        )
    }

    static func from(manifest: JSONValue, buildID: String, installRoot: String) throws -> LoadPlan {
        let package = manifest["package"]
        var plan = LoadPlan(marker: BuildLoadCheck.marker(buildID: buildID), subsystem: package?["id"]?.stringValue, dylibPath: "", filterPlist: nil)
        guard let filter = package?["tweakFilter"], let product = filter["dylib"]?.stringValue else { return plan }
        if case let .array(layout)? = package?["layout"],
           let entry = layout.first(where: { $0["product"]?.stringValue == product }),
           let logical = entry["path"]?.stringValue, logical.hasPrefix("/"), !logical.contains("\0"),
           !CanonicalPath.components(logical).contains("..")
        {
            plan.dylibPath = installRoot == "/" ? logical : installRoot + logical
        }
        var dictionary: [String: Any] = [:]
        for (key, name) in [("bundles", "Bundles"), ("executables", "Executables"), ("classes", "Classes")] {
            if case let .array(values)? = filter[key] {
                dictionary[name] = values.compactMap(\.stringValue)
            }
        }
        plan.filterPlist = plistData(dictionary)
        return plan
    }
}
