import ApelinCore
import Foundation

struct GitHubSkillPlace: Equatable, Sendable {
    let owner, repository, ref, commit, path: String
    let single: Bool

    var fullName: String {
        owner + "/" + repository
    }

    var refIsCommit: Bool {
        ref.count >= 7 && ref.allSatisfy(\.isHexDigit) && commit.hasPrefix(ref.lowercased())
    }

    var folderName: String {
        path.split(separator: "/").last.map(String.init) ?? repository
    }
}

struct GitHubTreeEntry: Equatable, Sendable {
    enum Kind: Equatable, Sendable { case file, link, folder, submodule }
    let path: String
    let kind: Kind
    let sha: String
    let size: Int
}

struct GitHubSkillCandidate: Equatable, Sendable {
    struct File: Equatable, Sendable {
        let path, sha: String
        let size: Int
    }

    enum Problem: Equatable, Sendable {
        case notText, tooLarge, invalidName, noDescription, longDescription, userInvokedOnly, builtIn
    }

    static let maximumInstructionsBytes = 1 << 20
    let folder, name, description, instructions: String
    let files: [File]
    let folders, leftBehind: [String]
    let problem: Problem?
}

struct GitHubSkillLayout: Equatable, Sendable {
    let folder, folderName: String
    let instructions: GitHubTreeEntry
    let files: [GitHubSkillCandidate.File]
    let folders, leftBehind: [String]

    static let maximumCandidates = 200

    static func layouts(of entries: [GitHubTreeEntry], topName: String, single: Bool) -> (layouts: [GitHubSkillLayout], omitted: Int) {
        let sorted = entries.sorted { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }
        let found = sorted.filter { entry in
            (entry.kind == .file || entry.kind == .link)
                && (single ? entry.path == GitHubSkillLink.skillFileName : entry.path.split(separator: "/").last.map(String.init) == GitHubSkillLink.skillFileName)
        }
        let layouts = found.prefix(maximumCandidates).map { instructions in
            layout(of: String(instructions.path.dropLast(GitHubSkillLink.skillFileName.count + 1)), instructions: instructions, in: sorted, topName: topName)
        }
        return (Array(layouts), found.count - layouts.count)
    }

    private static func layout(of folder: String, instructions: GitHubTreeEntry, in sorted: [GitHubTreeEntry], topName: String) -> GitHubSkillLayout {
        let prefix = Array((folder.isEmpty ? "" : folder + "/").utf8)
        let start = sorted.firstIndex { !$0.path.utf8.lexicographicallyPrecedes(prefix) } ?? sorted.endIndex
        var files: [GitHubSkillCandidate.File] = []
        var folders: [String] = []
        var leftBehind: [String] = []
        var hiddenSeen: Set<String> = []
        for entry in sorted[start...] {
            guard entry.path.utf8.starts(with: prefix) else { break }
            let relative = String(decoding: entry.path.utf8.dropFirst(prefix.count), as: UTF8.self)
            let words = relative.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            if let hidden = words.firstIndex(where: { $0.hasPrefix(".") }) {
                let place = words[...hidden].joined(separator: "/")
                if hiddenSeen.insert(place).inserted {
                    leftBehind.append(place)
                }
                continue
            }
            switch entry.kind {
            case .file: files.append(.init(path: relative, sha: entry.sha, size: entry.size))
            case .folder: folders.append(relative)
            case .link, .submodule: leftBehind.append(relative)
            }
        }
        return GitHubSkillLayout(
            folder: folder, folderName: folder.split(separator: "/").last.map(String.init) ?? topName,
            instructions: instructions, files: files, folders: folders, leftBehind: leftBehind,
        )
    }

    func candidate(text: String?, builtInNames: Set<String>) -> GitHubSkillCandidate {
        let manifest = text.map(SkillManifest.init)
        let name = manifest?.name(inFolderNamed: folderName) ?? folderName
        let description = manifest?.description ?? ""
        let problem: GitHubSkillCandidate.Problem? = if manifest == nil || instructions.kind != .file {
            instructions.size > GitHubSkillCandidate.maximumInstructionsBytes ? .tooLarge : .notText
        } else if files.count + folders.count > SkillFolder.maximumEntries || files.reduce(0, { $0 + $1.size }) > SkillFolder.maximumBytes {
            .tooLarge
        } else if SkillManifest.nameProblem(name) != nil {
            .invalidName
        } else if manifest?.description == nil || manifest?.describesInBlock == true {
            .noDescription
        } else if description.count > SkillManifest.maximumDescriptionLength {
            .longDescription
        } else if manifest?.disablesModelInvocation == true {
            .userInvokedOnly
        } else if builtInNames.contains(name) {
            .builtIn
        } else {
            nil
        }
        return GitHubSkillCandidate(
            folder: folder, name: name, description: description, instructions: text ?? "",
            files: files, folders: folders, leftBehind: leftBehind, problem: problem,
        )
    }
}

enum GitHubSkillImportPlan {
    struct Existing: Equatable, Sendable { let name, location: String }
    struct Replacement: Equatable, Sendable {
        let elsewhere: [String]
        let atPlace: Bool
    }

    static func replacements(of names: [String], existing: [Existing], occupied: (String) -> Bool) -> [String: Replacement] {
        var plan: [String: Replacement] = [:]
        for name in names {
            let elsewhere = Set(existing.filter { $0.name == name && $0.location != name }.map(\.location)).sorted()
            let atPlace = occupied(name) || existing.contains { $0.location == name }
            if atPlace || !elsewhere.isEmpty {
                plan[name] = Replacement(elsewhere: elsewhere, atPlace: atPlace)
            }
        }
        return plan
    }

    static func toggling(_ folder: String, in selection: Set<String>, candidates: [GitHubSkillCandidate]) -> Set<String> {
        guard let candidate = candidates.first(where: { $0.folder == folder }), candidate.problem == nil else { return selection }
        var selection = selection
        if selection.remove(folder) == nil {
            for other in candidates where other.name == candidate.name {
                selection.remove(other.folder)
            }
            selection.insert(folder)
        }
        return selection
    }

    static func initialSelection(of candidates: [GitHubSkillCandidate]) -> Set<String> {
        let importable = candidates.filter { $0.problem == nil }
        return importable.count == 1 ? [importable[0].folder] : []
    }

    static func all(of candidates: [GitHubSkillCandidate]) -> Set<String> {
        var names: Set<String> = []
        return Set(candidates.filter { $0.problem == nil && names.insert($0.name).inserted }.map(\.folder))
    }
}
