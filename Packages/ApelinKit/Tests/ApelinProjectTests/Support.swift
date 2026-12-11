import ApelinCore
@testable import ApelinProject
import Foundation
import XCTest

enum Repository {
    static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    static let schemas = root.appendingPathComponent("Documents/Schemas")
    static let fixtures = schemas.appendingPathComponent("Fixtures")
    static let extensions = root.appendingPathComponent("Extensions/Development")
    static let referenceTool = schemas.appendingPathComponent("Tools")
}

func scratchDirectory(_ label: String = "apelin-i3-test") throws -> URL {
    let url = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
        .appendingPathComponent("\(label).\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return URL(fileURLWithPath: CanonicalPath.resolve(url.path)!, isDirectory: true)
}

func withScratch<T>(_ body: (URL) throws -> T) throws -> T {
    let dir = try scratchDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    return try body(dir)
}

func withStore<T>(_ body: (URL, DataFolder, ProjectStore) throws -> T) throws -> T {
    try withScratch { home in
        let folder = DataFolder(home: home.path)
        try FileManager.default.createDirectory(at: folder.root, withIntermediateDirectories: true)
        return try body(home, folder, ProjectStore(dataFolder: folder))
    }
}

func runReference(_ script: String, arguments: [String] = []) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["python3", "-I", "-B", "-c", "import sys; sys.path.insert(0, sys.argv[1]); " + script, Repository.referenceTool.path] + arguments
    let (output, errors) = (Pipe(), Pipe())
    process.standardOutput = output; process.standardError = errors
    try process.run()
    let (data, failure) = (output.fileHandleForReading.readDataToEndOfFile(), errors.fileHandleForReading.readDataToEndOfFile())
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw NSError(domain: "reference", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: String(decoding: failure, as: UTF8.self)])
    }
    return String(decoding: data, as: UTF8.self)
}

func sampleRegistry() -> StaticEnvironmentRegistry {
    StaticEnvironmentRegistry(
        toolchains: [RegisteredToolchain(id: "clt-27.0-sample", digest: "sha256:" + String(repeating: "1", count: 64), version: "27.0", path: "/nonexistent", components: ["c-family"])],
        sdks: [RegisteredSDK(id: "iPhoneOS27.0-00000000", digest: "sha256:" + String(repeating: "2", count: 64), version: "27.0", path: "/nonexistent")],
    )
}
