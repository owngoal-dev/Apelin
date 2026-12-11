import ApelinCore
import ApelinProtocol
import Darwin
import Foundation

public enum Workspace {
    public static func isWorkspace(_ manifest: JSONDocument) -> Bool {
        manifest["kind"]?.stringValue == "workspace" || manifest["buildSystem"]?.stringValue == "external"
    }

    public static func manifest(at root: URL) -> JSONDocument? {
        guard let data = try? ProjectFiles.read(ProjectStore.projectFileName, in: root),
              let document = try? StrictJSON.parse(data), isWorkspace(document) else { return nil }
        return document
    }
}

public struct ExternalBuildDeclaration: Sendable, Equatable {
    public var script: String
    public var interpreter: ProjectDocument.ScriptInterpreter
    public var arguments: [String]

    public static let member = "external"
    static let maximumArguments = 32
    static let maximumArgumentLength = 1024

    public init(script: String, interpreter: ProjectDocument.ScriptInterpreter = .sh, arguments: [String] = []) {
        self.script = script; self.interpreter = interpreter; self.arguments = arguments
    }

    public static func read(_ manifest: JSONDocument, root: URL) throws -> ExternalBuildDeclaration? {
        guard let value = manifest[member] else { return nil }
        guard let object = value.objectValue else { throw invalid("/external", "must be an object") }
        for key in object.keys where !["script", "interpreter", "arguments"].contains(key) {
            throw invalid("/external/\(key)", "is not a member; external takes script, interpreter and arguments")
        }
        guard let script = value["script"]?.stringValue else {
            throw invalid("/external/script", "is required: the project file that builds the package")
        }
        guard isPlainRelative(script) else {
            throw invalid("/external/script", "must be a path inside the project, such as scripts/build.sh")
        }
        do {
            let path = try ProjectFiles.resolve(script, in: root)
            var info = stat()
            guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
                throw ProjectFiles.Refused(description: "\(script) is not a regular file")
            }
        } catch {
            throw invalid("/external/script", "\(error)")
        }
        var interpreter = ProjectDocument.ScriptInterpreter.sh
        if let name = value["interpreter"] {
            guard let parsed = name.stringValue.flatMap(ProjectDocument.ScriptInterpreter.init(rawValue:)) else {
                throw invalid("/external/interpreter", "must be sh, bash, zsh, python3 or perl")
            }
            interpreter = parsed
        }
        var arguments: [String] = []
        if let list = value["arguments"] {
            guard let items = list.arrayValue, items.count <= maximumArguments else {
                throw invalid("/external/arguments", "must be a list of at most \(maximumArguments) strings")
            }
            for (index, item) in items.enumerated() {
                guard let argument = item.stringValue, argument.utf8.count <= maximumArgumentLength,
                      !CanonicalPath.containsNUL(argument), !argument.contains("\n")
                else { throw invalid("/external/arguments/\(index)", "must be one line of at most \(maximumArgumentLength) bytes") }
                arguments.append(argument)
            }
        }
        return ExternalBuildDeclaration(script: script, interpreter: interpreter, arguments: arguments)
    }

    private static func isPlainRelative(_ path: String) -> Bool {
        !path.isEmpty && !path.hasPrefix("/") && !CanonicalPath.containsNUL(path)
            && path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && !$0.hasPrefix(".") }
    }

    private static func invalid(_ field: String, _ problem: String) -> ApelinError {
        ApelinError(.badRequest, "apelin-project.json: \(field) \(problem)")
    }
}
