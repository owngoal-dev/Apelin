import ApelinProject
import struct ApelinProtocol.ProjectComponentBinding
import Foundation

/// Rewrites `environment.{toolchain,sdk}.{id,digest}` in `apelin-project.json`
/// while preserving member order and every other field via `StrictJSON` + `ProjectManifestFormat`.
enum ProjectEnvironmentEdit {
    static let fileName = "apelin-project.json"

    struct Result: Equatable {
        var data: Data
        var changed: [String]
    }

    static func rebind(_ data: Data, toolchain: ProjectComponentBinding, sdk: ProjectComponentBinding) throws -> Result {
        let parsed: JSONDocument
        do { parsed = try StrictJSON.parse(data) }
        catch { throw ToolArgumentError("\(fileName) is not valid JSON (\(error))") }
        guard var root = parsed.objectValue, var env = root["environment"]?.objectValue else {
            throw ToolArgumentError("\(fileName) has no object environment; fix its environment with file_edit first")
        }
        var changed: [String] = []
        for (name, binding) in [("toolchain", toolchain), ("sdk", sdk)] {
            guard var section = env[name]?.objectValue else {
                throw ToolArgumentError("\(fileName) has no object environment.\(name); fix its environment with file_edit first")
            }
            for (field, value) in [("id", binding.id), ("digest", binding.digest)] {
                guard let old = section[field]?.stringValue else {
                    throw ToolArgumentError("\(fileName) has no string environment.\(name).\(field); fix its environment with file_edit first")
                }
                if old != value, !changed.contains(name) {
                    changed.append(name)
                }
                section[field] = .string(value)
            }
            env[name] = .object(section)
        }
        root["environment"] = .object(env)
        return Result(data: ProjectManifestFormat.data(.object(root)), changed: changed)
    }
}
