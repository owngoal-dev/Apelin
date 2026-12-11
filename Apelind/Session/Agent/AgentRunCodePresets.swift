import ApelinCore
import ApelinProtocol
import Darwin
import Foundation

/// Host-verified read-only presets allowed without approval under Confirm.
extension AgentRunCode {
    struct Preset: Equatable, Sendable {
        var argv: [String]
        var environment: [String]
    }

    static let gitOverrides = [
        "--no-pager", "--no-optional-locks",
        "-c", "submodule.recurse=false", "-c", "core.fsmonitor=false", "-c", "core.pager=cat",
        "-c", "diff.external=", "-c", "core.hooksPath=/dev/null", "-c", "core.attributesFile=/dev/null",
        "-c", "safe.bareRepository=explicit",
        // Block signature verification programs on signed commits.
        "-c", "gpg.program=/nonexistent/gpg", "-c", "gpg.openpgp.program=/nonexistent/gpg",
        "-c", "gpg.x509.program=/nonexistent/gpgsm", "-c", "gpg.ssh.program=/nonexistent/ssh-keygen",
        "-c", "log.showSignature=false",
    ]

    private static let gitConfigIsolation = ["GIT_CONFIG_NOSYSTEM=1", "GIT_CONFIG_GLOBAL=/dev/null"]

    private static func gitEnvironment(project: String) -> [String] {
        gitConfigIsolation + [
            "GIT_ATTR_NOSYSTEM=1", "GIT_OPTIONAL_LOCKS=0", "GIT_PAGER=cat",
            "GIT_CEILING_DIRECTORIES=\((project as NSString).deletingLastPathComponent)",
        ]
    }

    static func preset(_ spec: RunCodeSpec, directory: String, project: String, installRoot: String) async -> Preset? {
        guard case let .argv(argv) = spec, let executable = argv.first,
              let paths = RunCodePresetRule.pathArguments(of: argv),
              paths.allSatisfy({ staysInside($0, directory: directory, project: project) })
        else { return nil }
        guard executable == "git" else { return Preset(argv: argv, environment: []) }
        guard await repositoryConfigIsInert(from: directory, project: project, installRoot: installRoot) else { return nil }
        let subcommand = argv[1]
        let noPrograms = subcommand == "status" ? [] : ["--no-ext-diff", "--no-textconv"]
        let noSubmodules = subcommand == "log" ? [] : ["--ignore-submodules=all"]
        return Preset(
            argv: ["git"] + gitOverrides + [subcommand] + noPrograms + noSubmodules + Array(argv.dropFirst(2)),
            environment: gitEnvironment(project: project),
        )
    }

    private static func staysInside(_ argument: String, directory: String, project: String) -> Bool {
        guard !argument.isEmpty, !CanonicalPath.containsNUL(argument) else { return false }
        let joined = argument.hasPrefix("/") ? argument : directory + "/" + argument
        let parts = CanonicalPath.components(joined).map(String.init)
        for count in stride(from: parts.count, through: 0, by: -1) {
            let prefix = "/" + parts.prefix(count).joined(separator: "/")
            guard let real = CanonicalPath.resolve(prefix) else {
                var metadata = stat()
                if lstat(prefix, &metadata) == 0 {
                    return false
                } // Dangling symlink.
                continue
            }
            return !parts.dropFirst(count).contains("..") && CanonicalPath.isCanonical(real, inside: project)
        }
        return false
    }

    private static let inertConfigKeys: [String: Set<String>] = [
        "core": ["repositoryformatversion", "filemode", "bare", "logallrefupdates", "ignorecase", "precomposeunicode", "symlinks"],
        "user": ["name", "email"],
        "apelin": ["clonetask"],
    ]

    private static let inertSubsectionKeys: [String: Set<String>] = [
        "remote": ["url", "fetch", "pushurl"],
        "branch": ["remote", "merge"],
    ]

    /// Verifies git resolves to a plain non-bare, non-worktree, submodule-free `.git` inside `project` with inert config.
    private static func repositoryConfigIsInert(from directory: String, project: String, installRoot: String) async -> Bool {
        guard let git = findExecutable("git", in: DevelopmentEnvironment.searchPath(installRoot: installRoot)),
              let found = await capture(
                  [git] + gitOverrides + ["rev-parse", "--absolute-git-dir", "--git-common-dir", "--show-toplevel"],
                  environment: gitEnvironment(project: project) + ["HOME=/var/empty"],
                  directory: directory,
                  timeoutSeconds: 10,
              ),
              found.exitCode == 0, !found.truncated
        else { return false }
        let lines = found.stdout.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard lines.count == 4, lines[3].isEmpty, lines.prefix(3).allSatisfy({ !$0.isEmpty }) else { return false }
        let common = lines[1].hasPrefix("/") ? lines[1] : directory + "/" + lines[1]
        guard let gitDir = CanonicalPath.resolve(lines[0]),
              CanonicalPath.resolve(common) == gitDir,
              let topLevel = CanonicalPath.resolve(lines[2]),
              gitDir == topLevel + "/.git",
              CanonicalPath.isCanonical(gitDir, inside: project)
        else { return false }
        var metadata = stat()
        guard lstat(gitDir, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFDIR,
              lstat(gitDir + "/commondir", &metadata) != 0,
              lstat(gitDir + "/modules", &metadata) != 0,
              lstat(topLevel + "/.gitmodules", &metadata) != 0
        else { return false }
        return await configIsInert(at: gitDir + "/config", git: git)
    }

    private static func configIsInert(at path: String, git: String) async -> Bool {
        var metadata = stat()
        if lstat(path, &metadata) != 0 {
            return errno == ENOENT
        }
        guard metadata.st_mode & S_IFMT == S_IFREG, metadata.st_size <= 64 * 1024,
              let listed = await capture(
                  [git, "config", "--file", path, "--list", "--name-only", "--null"],
                  environment: gitConfigIsolation + ["HOME=/var/empty"],
                  timeoutSeconds: 10,
              ),
              listed.exitCode == 0, !listed.truncated
        else { return false }
        return listed.stdout.split(separator: "\0").map(String.init).allSatisfy(isInertConfigName)
    }

    private static func isInertConfigName(_ name: String) -> Bool {
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2, let section = parts.first.map(String.init), let key = parts.last.map(String.init) else { return false }
        return (parts.count == 2 ? inertConfigKeys : inertSubsectionKeys)[section]?.contains(key) == true
    }
}
