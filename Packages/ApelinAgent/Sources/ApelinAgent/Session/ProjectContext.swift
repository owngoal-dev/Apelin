import ApelinCore
import struct ApelinProtocol.GitStatusResponse
import Darwin
import Foundation

/// One-time `<project-context>` block prepended to the first user message of a project conversation
/// (never shown to the user, kept out of the system prompt to preserve prompt caching).
enum ProjectContext {
    static let openingTag = "<project-context>"
    static let closingTag = "</project-context>"
    static let maximumChangesListed = 12
    private static let maximumManifestBytes = 1 << 20
    private static let maximumFieldLength = 200
    private static let maximumListed = 20

    static func make(project: ProjectIdentity, root: ScopedRoot, repository: GitStatusResponse? = nil) -> String {
        var lines = [openingTag, "Apelin added this to the first message: the project when the conversation began. It is context, not the user's request, and files change after it."]
        let manifest = manifest(in: root)
        let displayName = text(manifest?["displayName"]).flatMap { $0.isEmpty ? nil : $0 }
        if let displayName, displayName != project.name.rawValue {
            lines.append("Project “\(displayName)” (folder \(project.name.rawValue), id \(project.id))")
        } else {
            lines.append("Project \(project.name.rawValue) (id \(project.id))")
        }
        lines += manifest.map { describe($0, buildSystem: ProjectBuildSystem.read(in: root)) }
            ?? ["- \(ProjectBuildSystem.manifestFile) is missing or does not read as JSON."]
        lines.append("- Git: " + (repository.map { gitState($0, root: root.path) } ?? gitState(root.path)))
        let tree = ProjectTree(root: root.path)
        if tree.lines.isEmpty {
            lines.append("Files: none.")
        } else {
            lines.append("Files (folders end in /, links in @, … marks what is not listed; .git, Builds and ignored paths are left out):")
            lines += tree.lines
            if tree.truncated {
                lines.append("(The listing stops at \(ProjectTree.maximumEntries) entries; list or find shows the rest.)")
            }
        }
        lines.append(closingTag)
        return lines.joined(separator: "\n") + "\n\n"
    }

    private static func describe(_ manifest: JSONValue, buildSystem: ProjectBuildSystem) -> [String] {
        var lines: [String] = []
        var kind: [String] = []
        if let value = text(manifest["kind"]) {
            kind.append(value)
        }
        if let language = text(manifest["language"]) {
            kind.append(["c": "C", "objc": "Objective-C", "swift": "Swift"][language] ?? language)
        }
        if let target = text(manifest["deploymentTarget"]) {
            kind.append("deployment target \(target)")
        }
        if case let .object(architectures)? = manifest["architectures"] {
            let list = architectures.keys.sorted().prefix(maximumListed).compactMap { bootstrap -> String? in
                guard case let .array(values)? = architectures[bootstrap] else { return nil }
                return ([ProjectTree.printable(bootstrap)] + values.prefix(maximumListed).compactMap(text)).joined(separator: " ")
            }
            if !list.isEmpty {
                kind.append("architectures " + list.joined(separator: ", "))
            }
        }
        if !kind.isEmpty {
            lines.append("- Kind: " + kind.joined(separator: "; "))
        }
        if let template = manifest["template"] {
            let parts = ["extensionID", "templateID", "version"].compactMap { text(template[$0]) }
            if !parts.isEmpty {
                lines.append("- Template: " + parts.joined(separator: " "))
            }
        }
        switch buildSystem {
        case .external:
            lines.append("- Build: external. No Apelin build description; build with the project's own tools through shell_run.")
        case .apelin:
            var build = "Apelin's build tool"
            if case let .array(steps)? = manifest.value(at: "build.steps") {
                build += ", \(steps.count) steps"
            } else {
                build += "; the build description is missing"
            }
            if case let .array(products)? = manifest["products"], !products.isEmpty {
                build += "; products " + products.prefix(maximumListed).compactMap { product -> String? in
                    guard let id = text(product["id"]) else { return nil }
                    return text(product["type"]).map { "\(id) (\($0))" } ?? id
                }.joined(separator: ", ")
            }
            lines.append("- Build: " + build)
        }
        let package = ["id", "version"].compactMap { text(manifest.value(at: "package.\($0)")) }
        if !package.isEmpty {
            lines.append("- Package: " + package.joined(separator: " "))
        }
        let (toolchain, sdk) = (text(manifest.value(at: "environment.toolchain.id")), text(manifest.value(at: "environment.sdk.id")))
        if toolchain != nil || sdk != nil {
            lines.append("- Binds toolchain \(toolchain ?? "none") and SDK \(sdk ?? "none"); # Environment says whether they are here.")
        }
        return lines
    }

    private static func text(_ value: JSONValue?) -> String? {
        guard let string = value?.stringValue else { return nil }
        let line = ProjectTree.printable(string)
        return line.count > maximumFieldLength ? String(line.prefix(maximumFieldLength)) + "…" : line
    }

    static func gitState(_ status: GitStatusResponse, root: String) -> String {
        var line = switch (status.branch, status.head) {
        case let (branch?, head?): "on branch \(ProjectTree.printable(branch)) at \(head.prefix(7))"
        case let (branch?, nil): "on branch \(ProjectTree.printable(branch)), no commits yet"
        case let (nil, head?): "detached at \(head.prefix(7))"
        case (nil, nil): "a repository"
        }
        if status.entries.isEmpty {
            line += "; nothing to commit"
        } else {
            let listed = status.entries.prefix(maximumChangesListed).map { entry in
                "\(entry.index.isEmpty ? " " : entry.index)\(entry.worktree.isEmpty ? " " : entry.worktree) \(ProjectTree.printable(entry.path))"
            }
            let more = status.entries.count - listed.count
            line += "; \(status.entries.count) changed: " + listed.joined(separator: ", ") + (more > 0 ? ", and \(more) more" : "")
        }
        if let origin = originURL(root) {
            line += "; origin \(origin)"
        }
        return line + "."
    }

    /// Reads `remote.origin.url` from `.git/config`, stripping any embedded credentials.
    static func originURL(_ root: String) -> String? {
        guard let config = read(root + "/.git/config", limit: 64 << 10) else { return nil }
        var inOrigin = false
        for raw in config.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                inOrigin = line.replacingOccurrences(of: " ", with: "") == "[remote\"origin\"]"; continue
            }
            guard inOrigin, line.hasPrefix("url") else { continue }
            let parts = line.split(separator: "=", maxSplits: 1)
            guard parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces) == "url" else { continue }
            let url = parts[1].trimmingCharacters(in: .whitespaces)
            guard var components = URLComponents(string: url), components.host != nil else { return ProjectTree.printable(String(url.prefix(200))) }
            components.user = nil
            components.password = nil
            return components.string.map { ProjectTree.printable(String($0.prefix(200))) }
        }
        return nil
    }

    /// Fallback git summary read directly from `.git` when the host's `gitStatus` did not answer in time.
    static func gitState(_ root: String) -> String {
        var metadata = stat()
        guard lstat(root + "/.git", &metadata) == 0 else { return "none; the project is not a repository (git_init makes one)." }
        guard metadata.st_mode & S_IFMT == S_IFDIR else { return "a linked checkout (.git is not a folder); git_status has its state." }
        guard let head = read(root + "/.git/HEAD", limit: 4096)?.trimmingCharacters(in: .whitespacesAndNewlines), !head.isEmpty else {
            return "a repository whose HEAD does not read; git_status has its state."
        }
        if head.hasPrefix("ref: refs/heads/") {
            let branch = String(head.dropFirst("ref: refs/heads/".count))
            var reference = stat()
            let committed = lstat(root + "/.git/refs/heads/" + branch, &reference) == 0
                || (read(root + "/.git/packed-refs", limit: 4 << 20)?.contains(" refs/heads/\(branch)\n") ?? false)
            return "on branch \(ProjectTree.printable(branch))" + (committed ? "; git_status has the changes." : ", no commits yet.")
        }
        return head.count >= 7 && head.allSatisfy(\.isHexDigit)
            ? "detached at \(head.prefix(7)); git_status has the changes."
            : "a repository; git_status has its state."
    }

    /// What `.git/HEAD` names, for `PromptState`; nil when the project is not a repository.
    static func checkedOut(_ root: String) -> String? {
        var metadata = stat()
        guard lstat(root + "/.git", &metadata) == 0, metadata.st_mode & S_IFMT == S_IFDIR,
              let head = read(root + "/.git/HEAD", limit: 4096)?.trimmingCharacters(in: .whitespacesAndNewlines), !head.isEmpty
        else { return nil }
        let prefix = "ref: refs/heads/"
        return head.hasPrefix(prefix) ? "on branch \(ProjectTree.printable(String(head.dropFirst(prefix.count))))" : "on a detached HEAD"
    }

    private static func manifest(in root: ScopedRoot) -> JSONValue? {
        (try? root.resolveExisting(ProjectBuildSystem.manifestFile)).flatMap { HostClient.boundedJSON(URL(fileURLWithPath: $0), limit: maximumManifestBytes) }
    }

    private static func read(_ path: String, limit: Int) -> String? {
        HostClient.readRegularFile(URL(fileURLWithPath: path), limit: limit).map { String(decoding: $0, as: UTF8.self) }
    }
}
