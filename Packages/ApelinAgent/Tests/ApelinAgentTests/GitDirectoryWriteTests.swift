@testable import ApelinAgentWorker
import Foundation
import KWWKAI
import Testing

@Suite("Git directory writes")
struct GitDirectoryWriteTests {
    let home: TemporaryHome, tools: ProjectFileTools

    init() throws {
        home = try TemporaryHome()
        try home.write("Sources/Tweak.m", "int a = 1;\n")
        try home.write(".git/config", "[core]\n\tbare = false\n")
        try home.write(".git/HEAD", "ref: refs/heads/main\n")
        try FileManager.default.createDirectory(at: home.projectURL.appendingPathComponent(".git/hooks", isDirectory: true), withIntermediateDirectories: true)
        tools = try ProjectFileTools(root: ScopedRoot(home.projectURL))
    }

    private func refused(_ body: () throws -> Void) -> Bool {
        do { try body(); return false } catch PathPolicyError.gitDirectory { return true } catch { return false }
    }

    private func refusedWrite(_ path: String) -> Bool {
        do { _ = try tools.writeFile(["path": .string(path), "content": "ref: refs/heads/main\n"]); return false }
        catch PathPolicyError.gitDirectory { return true }
        catch { Issue.record("\(path): \(error)"); return false }
    }

    private func exists(_ relative: String) -> Bool {
        var info = stat(); return lstat(home.projectURL.appendingPathComponent(relative).path, &info) == 0
    }

    private func link(_ relative: String, to destination: String) throws {
        let url = home.projectURL.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: url.path, withDestinationPath: destination)
    }

    @Test
    func `project .git, case variants, nested .git, atomic temps and resolveForWrite are refused while reads and siblings work`() throws {
        defer { home.remove() }
        for path in [".git/config", ".git/modules/sub/config", "Sources/../.git/config", ".GIT/config", ".git/HEAD", ".git/info/attributes"] {
            #expect(refused { _ = try tools.writeFile(["path": .string(path), "content": "x"]) }, "\(path)")
        }
        #expect(refused { _ = try tools.patchFile(["path": ".git/config", "old_text": "bare = false", "new_text": "pager = x"]) })
        #expect(refused { _ = try tools.createFile(["path": ".git/hooks/pre-commit", "content": "#!/bin/sh\n"]) })
        #expect(try home.read(".git/config") == "[core]\n\tbare = false\n" && home.read(".git/HEAD") == "ref: refs/heads/main\n")
        #expect(!exists(".git/hooks/pre-commit") && !exists(".git/modules"))
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: home.projectURL.appendingPathComponent(".git").path)) == ["config", "HEAD", "hooks"])

        try home.write("sub/.git/config", "[core]\n")
        #expect(refused { _ = try tools.writeFile(["path": "sub/.git/config", "content": "x"]) })
        #expect(refused { _ = try tools.writeFile(["path": "fresh/.git/config", "content": "x"]) })
        #expect(refused { _ = try tools.createFile(["path": "other/.git", "content": "gitdir: ../store\n"]) })
        #expect(try home.read("sub/.git/config") == "[core]\n" && !exists("fresh") && !exists("other/.git"))

        let root = try ScopedRoot(home.projectURL)
        #expect(refused { _ = try root.resolveForWrite(".git/config") } && refused { _ = try root.resolveForWrite("other/.git") })

        #expect(try tools.readFile(["path": ".git/config"]).contains("bare = false"))
        _ = try tools.writeFile(["path": "Sources/Tweak.m", "content": "int a = 2;\n"])
        _ = try tools.writeFile(["path": "gitnotes/.gitignore", "content": "build/\n"])
        _ = try tools.writeFile(["path": ".github/workflows/ci.yml", "content": "on: push\n"])
        #expect(try home.read("gitnotes/.gitignore") == "build/\n")
    }

    @Test
    func `gitdir files, .git symlinks (existing and dangling), commondir and aliases into .git are protected`() throws {
        defer { home.remove() }
        try home.write("module/.git", "gitdir: ../store/module\n")
        try home.write("store/module/config", "[core]\n")
        for path in ["module/.git", "store/module/config", "store/module/hooks/post-checkout"] {
            #expect(refused { _ = try tools.writeFile(["path": .string(path), "content": "x"]) })
        }
        #expect(try home.read("store/module/config") == "[core]\n" && home.read("module/.git") == "gitdir: ../store/module\n")
        _ = try tools.writeFile(["path": "store/notes.txt", "content": "ok\n"])

        try home.write("elsewhere/config", "[core]\n")
        try link("checkout/.git", to: "../elsewhere")
        #expect(refused { _ = try tools.writeFile(["path": "elsewhere/config", "content": "x"]) })
        #expect(refused { _ = try tools.writeFile(["path": "elsewhere/hooks/pre-commit", "content": "x"]) })
        #expect(try home.read("elsewhere/config") == "[core]\n")

        try link("dangling/.git", to: "../pending/repo.git")
        #expect(refused { _ = try tools.writeFile(["path": "pending/repo.git/config", "content": "x"]) })
        #expect(refused { _ = try tools.createFile(["path": "pending/repo.git/HEAD", "content": "x"]) })
        #expect(!exists("pending"))
        _ = try tools.writeFile(["path": "pending/notes.txt", "content": "ok\n"])

        try home.write(".git/commondir", "../shared\n")
        try home.write("shared/config", "[core]\n")
        #expect(refused { _ = try tools.writeFile(["path": "shared/config", "content": "x"]) })
        #expect(refused { _ = try tools.writeFile(["path": "shared/hooks/pre-commit", "content": "x"]) })
        #expect(try home.read("shared/config") == "[core]\n")
        _ = try tools.writeFile(["path": "sharedness/notes.txt", "content": "ok\n"])

        try link("alias", to: home.projectURL.appendingPathComponent(".git").path)
        try link("relative", to: ".git/hooks")
        for path in ["alias/config", "alias/hooks/pre-commit", "alias/info/new/exclude"] {
            #expect(refused { _ = try tools.writeFile(["path": .string(path), "content": "x"]) })
        }
        #expect(refused { _ = try tools.createFile(["path": "relative/post-merge", "content": "x"]) })
        #expect(try home.read(".git/config") == "[core]\n\tbare = false\n" && !exists(".git/hooks/pre-commit") && !exists(".git/hooks/post-merge") && !exists(".git/info"))
    }

    @Test(arguments: [
        (["HEAD", "objects/pack/x"], "objects/pack/x"), (["HEAD", "refs/heads/main"], "refs/heads/main"),
        (["objects/pack/x", "HEAD", "refs/heads/main"], "refs/heads/main"), (["refs/heads/main", "HEAD", "objects/pack/x"], "objects/pack/x"),
        (["objects/pack/x", "refs/heads/main", "HEAD"], "HEAD"), (["refs/heads/main", "objects/pack/x", "HEAD"], "HEAD"),
        (["config", "objects/x", "refs/x", "HEAD"], "HEAD"), (["config", "HEAD", "objects/x"], "objects/x"),
        (["HEAD", "commondir"], "commondir"), (["commondir", "HEAD"], "HEAD"),
        (["commondir", "config", "HEAD"], "HEAD"), (["objects/x", "refs/x", "head"], "head"),
    ])
    func `a bare repository layout is never completed in any order`(order: [String], refusedFile: String) {
        defer { home.remove() }
        for file in order.dropLast() {
            #expect(!refusedWrite("sub/\(file)"), "sub/\(file) after \(order)")
        }
        #expect(order.last == refusedFile && refusedWrite("sub/\(refusedFile)"))
        let hasStores = exists("sub/objects") && exists("sub/refs")
        #expect(!(exists("sub/HEAD") && (hasStores || exists("sub/commondir"))))
    }

    @Test
    func `root bare layout, pre-existing bare and worktree dirs are refused while ordinary files succeed`() throws {
        defer { home.remove() }
        for path in [
            "config", "Sources/config", "Resources/HEAD", "Docs/commondir", "Docs/HEAD.md",
            "Pkg/config", "Pkg/HEAD", "Pkg/HEAD.d/objects/a", "Assets/objects/a.png", "Assets/refs/b.txt",
            "Assets/config", "Assets/refs/HEAD", "Assets/objects/HEAD",
        ] {
            #expect(!refusedWrite(path), "\(path)")
        }

        #expect(!refusedWrite("objects/x") && !refusedWrite("refs/x") && refusedWrite("HEAD"))

        try home.write("store/repo.git/HEAD", "ref: refs/heads/main\n")
        try home.write("store/repo.git/objects/info/packs", "")
        try home.write("store/repo.git/refs/heads/.keep", "")
        try home.write("worktree/HEAD", "ref: refs/heads/main\n")
        try home.write("worktree/commondir", "../store/repo.git\n")
        for path in [
            "store/repo.git/config", "store/repo.git/HEAD", "store/repo.git/commondir",
            "store/repo.git/hooks/post-checkout", "store/repo.git/info/attributes",
            "store/repo.git/objects/ab/cdef", "store/repo.git/refs/heads/evil",
            "worktree/config", "worktree/HEAD", "worktree/hooks/pre-commit",
        ] {
            #expect(refusedWrite(path), "\(path)")
        }
        #expect(try home.read("store/repo.git/HEAD") == "ref: refs/heads/main\n" && !exists("store/repo.git/config"))
        #expect(!refusedWrite("store/notes.txt"))
    }
}

@Suite("Git directory walks")
struct GitDirectoryWalkTests {
    @Test
    func `write calls walk once, commit rechecks target path without re-walking, and unreadable folders refuse`() async throws {
        let walks = LockedBox(0)
        let h = try ToolHarness(onGitWalk: { walks.withValue { $0 += 1 } })
        defer { h.remove() }
        try h.home.write("Sources/Tweak.m", "int a = 1;\n")
        _ = try await h.run(.fileWrite, ["path": "Sources/Tweak.m", "content": "int a = 2;\n"])
        #expect(walks.withValue { $0 } == 1)
        _ = try await h.run(.fileEdit, ["path": "Sources/Tweak.m", "old_text": "a = 2", "new_text": "a = 3"])
        #expect(walks.withValue { $0 } == 2)
        _ = try await h.run(.fileCreate, ["path": "Sources/New.m", "content": "int b;\n"])
        #expect(try walks.withValue { $0 } == 3 && h.home.read("Sources/Tweak.m") == "int a = 3;\n")

        let home2 = try TemporaryHome()
        defer { home2.remove() }
        let walks2 = LockedBox(0)
        var root = try ScopedRoot(home2.projectURL)
        root.onGitWalk = { walks2.withValue { $0 += 1 } }
        let target = try root.resolveForWrite("repo/inner/config")
        try home2.write("repo/.git", "gitdir: inner\n")
        #expect(throws: PathPolicyError.gitDirectory("repo/inner/config")) { try target.commit(Data("x".utf8), exclusive: false) }
        #expect(walks2.withValue { $0 } == 1)

        let home3 = try TemporaryHome()
        let locked = home3.projectURL.appendingPathComponent("locked").path
        defer { chmod(locked, 0o755); home3.remove() }
        try home3.write("locked/sub/.git", "gitdir: ../../store\n")
        chmod(locked, 0)
        #expect(throws: PathPolicyError.self) { _ = try ScopedRoot(home3.projectURL).resolveForWrite("store/config") }
        #expect(!FileManager.default.fileExists(atPath: home3.projectURL.appendingPathComponent("store").path))
    }
}
