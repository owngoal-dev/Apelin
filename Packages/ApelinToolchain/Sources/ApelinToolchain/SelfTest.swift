import CToolchainSystem
import Darwin
import Foundation

public struct ToolchainSelfTest: Sendable {
    public init() {}

    public func run(
        toolchain: URL, sdk: URL, scratch: URL, progress: @escaping ToolchainProgressHandler = { _ in },
    ) async throws -> [ToolchainTestResult] {
        let root = try canonical(toolchain), sdk = try canonical(sdk)
        guard FileManager.default.fileExists(atPath: sdk.appendingPathComponent("SDKSettings.json").path) else {
            throw ToolchainFailure("The registered SDK is incomplete. Remove it and add it again.")
        }
        try directory(scratch)
        let manifest = try JSONDecoder().decode(ToolchainManifest.self, from: Data(contentsOf: root.appendingPathComponent("manifest.json")))
        try ToolchainSetup.verify(manifest, at: root)
        let ctx = try SelfTestContext(bin: root.appendingPathComponent("usr/bin"), sdk: sdk, scratch: canonical(scratch), minimumOS: manifest.minimumOS, progress: progress)

        let samples: [(String, String, String, [String], [String])] = [
            // __builtin_available needs libclang_rt.ios.a's __isPlatformVersionAtLeast at link time.
            ("C", "c", "#include <stdio.h>\nint main(void) { if (__builtin_available(iOS 13.0, *)) puts(\"apelin-ok\"); else puts(\"bad\"); return 0; }\n", [], []),
            ("C++", "cpp", "#include <iostream>\n#include <vector>\nint main() { std::vector<int> v{1,2,3}; std::cout << (v.size()==3 ? \"apelin-ok\" : \"bad\") << std::endl; }\n", ["-stdlib=libc++", "-std=c++17"], ["-lc++"]),
            ("ObjC", "m", "#import <Foundation/Foundation.h>\n#include <stdio.h>\nint main(void) { @autoreleasepool { NSArray *a = @[@1,@2]; puts(a.count==2 ? \"apelin-ok\" : \"bad\"); } return 0; }\n", ["-fobjc-arc"], ["-framework", "Foundation"]),
        ]
        var results: [ToolchainTestResult] = []
        for arch in ["arm64", "arm64e"] {
            for (language, suffix, source, compileExtra, linkExtra) in samples {
                let result = try await ctx.runCase(language: language, arch: arch) { work in
                    let input = try ctx.write(source, "hello." + suffix, in: work),
                        object = work.appendingPathComponent("hello.o"), executable = work.appendingPathComponent("hello")
                    let flags = ["-target", "\(arch)-apple-ios\(manifest.minimumOS)", "-isysroot", sdk.path, "-B" + ctx.bin.path, "-g"] + compileExtra
                    _ = try await ctx.tool("clang", flags + ["-c", input.path, "-o", object.path], cwd: work)
                    _ = try await ctx.tool("clang", flags + [object.path, "-o", executable.path] + linkExtra, cwd: work)
                    return try await ctx.verifyAndRun(images: [executable], executable: executable, work: work)
                }
                results.append(result)
                // Stop on first base failure rather than repeatedly crashing tools on this host.
                guard result.passed else { return results }
            }
        }
        if manifest.components.contains(.swift) {
            results += try await ctx.runSwift(cltVersion: manifest.source.version)
        }
        // Run last so a failure never blocks Swift; scheme 2 trees lack the exec'd siblings.
        if manifest.retargetSchemeVersion >= 3 {
            results += try await ctx.runBinaryTools()
        }
        return results
    }
}

private struct SelfTestContext {
    let bin, sdk, scratch: URL
    let minimumOS: String
    let progress: ToolchainProgressHandler

    func tool(_ name: String, _ arguments: [String], cwd: URL, timeout: Double = 120) async throws -> String {
        try await runProcess(bin.appendingPathComponent(name), arguments, cwd: cwd, bin: bin, timeout: timeout)
    }

    func write(_ text: String, _ name: String, in work: URL) throws -> URL {
        let url = work.appendingPathComponent(name); try Data(text.utf8).write(to: url); return url
    }

    func sign(_ url: URL, forSelfTest: Bool = false) throws {
        var image = try MachOImage(Data(contentsOf: url))
        try image.signed(identifier: url.lastPathComponent, forSelfTest: forSelfTest).write(to: url, options: .atomic)
        try setMode(0o755, at: url)
    }

    func runCase(language: String, arch: String, _ body: (URL) async throws -> String) async throws -> ToolchainTestResult {
        let work = scratch.appendingPathComponent(UUID().uuidString)
        try directory(work); defer { try? FileManager.default.removeItem(at: work) }
        return try await runCase(language: language, arch: arch, work: work, body)
    }

    func runCase(language: String, arch: String, work: URL, _ body: (URL) async throws -> String) async throws -> ToolchainTestResult {
        try Task.checkCancellation()
        let start = Date()
        progress(.init(stage: .validating, completedBytes: 0, totalBytes: nil, detail: "\(language) \(arch)"))
        do {
            return try await .init(language: language, architecture: arch, detail: body(work), passed: true, seconds: Date().timeIntervalSince(start))
        } catch {
            try Task.checkCancellation()
            return .init(language: language, architecture: arch, detail: String(describing: error), passed: false, seconds: Date().timeIntervalSince(start))
        }
    }

    func runAndCheck(_ executable: URL, in work: URL) async throws {
        let output = try await runProcess(executable, [], cwd: work, bin: bin)
        guard output.contains("apelin-ok") else { throw ToolchainFailure("The test program did not produce the expected output: \(output)") }
    }

    func verifyAndRun(images: [URL], executable: URL, work: URL, forSelfTest: Bool = false) async throws -> String {
        var uuids: [String] = []
        for image in images {
            let name = image.lastPathComponent, dsym = work.appendingPathComponent(name + ".dSYM")
            _ = try await tool("dsymutil", [image.path, "-o", dsym.path], cwd: work)
            var binary = try MachOImage(Data(contentsOf: image))
            let symbols = try MachOImage(Data(contentsOf: dsym.appendingPathComponent("Contents/Resources/DWARF/" + name)), allowDSYM: true)
            guard let uuid = binary.uuid, uuid == symbols.uuid else { throw ToolchainFailure("dSYM UUID differs from \(name)") }
            uuids.append(uuid)
            try binary.signed(identifier: name, forSelfTest: forSelfTest).write(to: image, options: .atomic)
            try setMode(0o755, at: image)
        }
        try await runAndCheck(executable, in: work)
        return "Compile, link, run and dSYM UUID \(uuids.joined(separator: ", ")) matched"
    }

    func runSwift(cltVersion: String) async throws -> [ToolchainTestResult] {
        let cache = scratch.appendingPathComponent("swift-module-cache"); try directory(cache)
        let module = sdk.appendingPathComponent("usr/lib/swift/Swift.swiftmodule")
        let arches = ["arm64", "arm64e"].filter { FileManager.default.fileExists(atPath: module.appendingPathComponent("\($0)-apple-ios.swiftinterface").path) }
        guard !arches.isEmpty else {
            return [.init(language: "Swift", architecture: "arm64e", detail: "The SDK has no Swift interfaces for arm64 or arm64e", passed: false, seconds: 0)]
        }
        // Swift macros and `-nonlib-dependency-scanner` (needed since libSwiftScan is omitted) require Swift 5.9+ (CLT 15+).
        let swift59OrLater = cltVersion.compare("15.0", options: .numeric) != .orderedAscending
        let cases = ["Swift", "Swift dylib", "Swift async"] + (swift59OrLater ? ["Swift macro"] : [])
        var results: [ToolchainTestResult] = []
        for arch in arches {
            for language in cases {
                let result = try await runCase(language: language, arch: arch) { work in
                    let floor = language == "Swift macro" && minimumOS.compare("17.0", options: .numeric) == .orderedAscending ? "17.0" : minimumOS
                    let flags = ["-sdk", sdk.path, "-target", "\(arch)-apple-ios\(floor)", "-module-cache-path", cache.path, "-g"]
                        + (swift59OrLater ? ["-nonlib-dependency-scanner"] : [])
                    func swift(_ args: [String]) async throws {
                        _ = try await tool("swiftc", flags + args, cwd: work, timeout: 900)
                    }
                    let executable = work.appendingPathComponent("hello")
                    var images = [executable]
                    if language == "Swift dylib" {
                        let libSrc = try write(Self.swiftLibrary, "lib.swift", in: work), mainSrc = try write(Self.swiftLibraryClient, "main.swift", in: work)
                        let libObj = work.appendingPathComponent("lib.o"), mainObj = work.appendingPathComponent("main.o"), library = work.appendingPathComponent("libApelinSelfTest.dylib")
                        try await swift(["-parse-as-library", "-module-name", "ApelinSelfTest", "-emit-module", "-emit-module-path", work.appendingPathComponent("ApelinSelfTest.swiftmodule").path, libSrc.path])
                        // Legacy driver treats -emit-module as the sole output action, so compile object separately.
                        try await swift(["-parse-as-library", "-module-name", "ApelinSelfTest", "-c", libSrc.path, "-o", libObj.path])
                        try await swift(["-emit-library", "-module-name", "ApelinSelfTest", libObj.path, "-o", library.path, "-Xlinker", "-install_name", "-Xlinker", "@rpath/libApelinSelfTest.dylib"])
                        try await swift(["-I", work.path, "-module-name", "main", "-c", mainSrc.path, "-o", mainObj.path])
                        try await swift([mainObj.path, "-L", work.path, "-lApelinSelfTest", "-Xlinker", "-rpath", "-Xlinker", "@executable_path", "-o", executable.path])
                        images.append(library)
                    } else {
                        let src = try write(["Swift": Self.swiftExecutable, "Swift async": Self.swiftAsync, "Swift macro": Self.swiftMacro][language] ?? "", "main.swift", in: work)
                        let obj = work.appendingPathComponent("main.o")
                        try await swift((language == "Swift async" ? ["-parse-as-library"] : []) + ["-module-name", "main", "-c", src.path, "-o", obj.path])
                        try await swift([obj.path, "-o", executable.path])
                    }
                    return try await verifyAndRun(images: images, executable: executable, work: work, forSelfTest: true)
                }
                results.append(result)
                guard result.passed else { return results }
            }
        }
        return results
    }

    /// Scheme 3 cases for exec'd siblings: `ar rcs` execs ranlib; `otool` execs otool-classic.
    func runBinaryTools() async throws -> [ToolchainTestResult] {
        let work = scratch.appendingPathComponent(UUID().uuidString)
        try directory(work); defer { try? FileManager.default.removeItem(at: work) }
        let flags = ["-target", "arm64-apple-ios\(minimumOS)", "-isysroot", sdk.path, "-B" + bin.path]
        let library = work.appendingPathComponent("answer.o"), main = work.appendingPathComponent("main.o")
        let archive = work.appendingPathComponent("libanswer.a"), executable = work.appendingPathComponent("hello")
        func compile() async throws {
            let a = try write("int apelin_answer(void) { return 42; }\n", "answer.c", in: work)
            let m = try write("#include <stdio.h>\nint apelin_answer(void);\nint main(void) { puts(apelin_answer() == 42 ? \"apelin-ok\" : \"bad\"); return 0; }\n", "main.c", in: work)
            _ = try await tool("clang", flags + ["-c", a.path, "-o", library.path], cwd: work)
            _ = try await tool("clang", flags + ["-c", m.path, "-o", main.path], cwd: work)
        }
        let arResult = try await runCase(language: "ar", arch: "arm64", work: work) { _ in
            try await compile()
            _ = try await tool("ar", ["rcs", archive.path, library.path], cwd: work)
            _ = try await tool("clang", flags + [main.path, "-L" + work.path, "-lanswer", "-o", executable.path], cwd: work)
            try sign(executable); try await runAndCheck(executable, in: work)
            return "Archived with ar rcs (ranlib), linked and run"
        }
        let otoolResult = try await runCase(language: "otool", arch: "arm64", work: work) { _ in
            if !FileManager.default.fileExists(atPath: executable.path) {
                if !FileManager.default.fileExists(atPath: main.path) {
                    try await compile()
                }
                _ = try await tool("clang", flags + [main.path, library.path, "-o", executable.path], cwd: work)
            }
            for (flag, expected) in [("-hv", ["MH_MAGIC_64", "EXECUTE"]), ("-L", ["/usr/lib/libSystem.B.dylib"]), ("-l", ["LC_MAIN", "LC_LOAD_DYLIB"])] {
                let output = try await tool("otool", [flag, executable.path], cwd: work)
                guard expected.allSatisfy(output.contains) else {
                    throw ToolchainFailure("otool \(flag) did not print \(expected.joined(separator: " and ")): \(output)")
                }
            }
            return "otool -hv, -L and -l read the program"
        }
        return [arResult, otoolResult]
    }

    private static let swiftExecutable = """
    protocol Shape { var area: Double { get } }
    struct Square: Shape { let side: Double; var area: Double { side * side } }
    final class Box<T: Shape> { let item: T; init(_ item: T) { self.item = item } }
    enum Failure: Error { case odd(Int) }
    func check(_ v: Int) throws -> Int { if v % 2 == 1 { throw Failure.odd(v) }; return v }
    let w = ["swift", "on", "ios"].sorted(), t = Dictionary(grouping: 1...6, by: { $0 % 3 })
    print(w == ["ios", "on", "swift"] && t[0] == [3, 6] && (try? check(3)) == nil && (try? check(4)) == 4 && Box(Square(side: 3)).item.area == 9 && "\\(w.joined(separator: "-"))" == "ios-on-swift" ? "apelin-ok" : "bad")
    """
    private static let swiftLibrary = """
    public struct Greeter { public let name: String; public init(name: String) { self.name = name }; public func greeting() -> String { "apelin-" + name } }
    open class Counter { public private(set) var value = 0; public init() {}; open func step() { value += 1 } }
    """
    private static let swiftLibraryClient = """
    import ApelinSelfTest
    final class Twice: Counter { override func step() { super.step(); super.step() } }
    let c = Twice(); c.step(); print(Greeter(name: "ok").greeting() == "apelin-ok" && c.value == 2 ? "apelin-ok" : "bad")
    """
    private static let swiftMacro = """
    import Observation
    @Observable final class Model { var count = 0 }
    let m = Model(); var changed = false; withObservationTracking { _ = m.count } onChange: { changed = true }
    m.count += 1; print(changed && m.count == 1 ? "apelin-ok" : "bad")
    """
    private static let swiftAsync = """
    actor Ledger { private var total = 0; func add(_ n: Int) { total += n }; var sum: Int { total } }
    func square(_ n: Int) async -> Int { await Task.yield(); return n * n }
    @main struct Main {
        static func main() async {
            let l = Ledger()
            await withTaskGroup(of: Int.self) { g in for n in 1...10 { g.addTask { await square(n) } }; for await r in g { await l.add(r) } }
            async let first = square(11); let sq = await first
            var st = 0; for await n in AsyncStream<Int> { c in for n in 1...3 { c.yield(n) }; c.finish() } { st += n }
            let res = await withCheckedContinuation { c in Task.detached { c.resume(returning: 7) } }
            print(await l.sum == 385 && sq == 121 && st == 6 && res == 7 ? "apelin-ok" : "bad")
        }
    }
    """
}

/// No shell, explicit argv, bounded runtime, disk-backed output, cancellation reaps the child.
func runProcess(_ executable: URL, _ arguments: [String], cwd: URL, bin: URL, timeout: Double = 120) async throws -> String {
    let log = cwd.appendingPathComponent("process.log")
    let fd = open(log.path, O_CREAT | O_TRUNC | O_WRONLY | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { throw ToolchainFailure("Unable to start the self-test. Try again.") }
    defer { close(fd) }
    var actions: posix_spawn_file_actions_t?
    guard posix_spawn_file_actions_init(&actions) == 0 else { throw ToolchainFailure("Unable to start the self-test. Try again.") }
    defer { posix_spawn_file_actions_destroy(&actions) }
    posix_spawn_file_actions_adddup2(&actions, fd, STDOUT_FILENO)
    posix_spawn_file_actions_adddup2(&actions, fd, STDERR_FILENO)
    posix_spawn_file_actions_addclose(&actions, fd)
    let argv = ([executable.path] + arguments).map { $0.withCString { strdup($0) } } + [nil]
    let env = ["PATH=\(bin.path):/usr/bin:/bin", "HOME=\(cwd.path)", "TMPDIR=\(cwd.path)", "LC_ALL=C"].map { $0.withCString { strdup($0) } } + [nil]
    defer { argv.forEach { free($0) }; env.forEach { free($0) } }
    var pid: pid_t = 0
    let status = argv.withUnsafeBufferPointer { a in env.withUnsafeBufferPointer { e in
        posix_spawn(&pid, executable.path, &actions, nil, UnsafeMutablePointer(mutating: a.baseAddress!), UnsafeMutablePointer(mutating: e.baseAddress!))
    } }
    guard status == 0 else { throw ToolchainFailure("Cannot launch \(executable.lastPathComponent): \(String(cString: strerror(status)))") }
    let deadline = Date().addingTimeInterval(timeout)
    var result: Int32 = 0
    do {
        while true {
            let waited = waitpid(pid, &result, WNOHANG)
            guard waited != pid else { break }
            if waited < 0 {
                guard errno == EINTR else { throw ToolchainFailure("Unable to read the self-test result. Run the self-test again.") }
                continue
            }
            try Task.checkCancellation()
            guard Date() <= deadline else { throw ToolchainFailure("The self-test did not finish within \(Int(timeout)) seconds.") }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    } catch {
        kill(pid, SIGKILL)
        while waitpid(pid, &result, 0) < 0, errno == EINTR {}
        throw error
    }
    let handle = try FileHandle(forReadingFrom: log); defer { try? handle.close() }
    let output = try String(decoding: handle.read(upToCount: 64 * 1024) ?? Data(), as: UTF8.self)
    guard result == 0 else { throw ToolchainFailure("\(executable.lastPathComponent) exited with wait status \(result): \(output)") }
    return output
}
