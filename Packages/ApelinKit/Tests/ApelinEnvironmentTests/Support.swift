import ApelinCore
@testable import ApelinEnvironment
import ApelinProtocol
import ArchiveKit
import Foundation
import XCTest

/// Per-test home folder with the data folder created as postinst creates it.
struct TemporaryHome {
    let home: URL
    let layout: EnvironmentLayout

    init(_ test: XCTestCase, roothide: Bool = false) throws {
        // realpath: on macOS temp lives behind /var -> /private/var.
        let base = URL(fileURLWithPath: CanonicalPath.resolve(NSTemporaryDirectory())!, isDirectory: true)
        let root = base.appendingPathComponent("apelin-env-\(UUID().uuidString)", isDirectory: true)
        let installRoot: URL
        if roothide {
            installRoot = root.appendingPathComponent(".jbroot-1111222233334444", isDirectory: true)
            home = installRoot.appendingPathComponent("var/mobile", isDirectory: true)
        } else {
            home = root
            installRoot = root.appendingPathComponent("jbroot", isDirectory: true)
        }
        let data = DataFolder(home: home.path)
        try FileManager.default.createDirectory(at: data.root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: installRoot, withIntermediateDirectories: true)
        layout = EnvironmentLayout(data: data, installRoot: installRoot.path, home: home.path)
        test.addTeardownBlock { try? FileManager.default.removeItem(at: root) }
    }

    var inbox: URL {
        try? layout.make(layout.inbox)
        return layout.inbox
    }

    @discardableResult
    func registerSDK(canonicalName: String = "iphoneos99.0", version: String = "99.0", name: String = "iPhoneOS.sdk") async throws -> SDKRecord {
        let folder = inbox.appendingPathComponent(name, isDirectory: true)
        try SDKFixture.make(at: folder, canonicalName: canonicalName, version: version)
        let manager = SDKManager(layout: layout)
        let staging = try layout.makeStaging("sdk-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: staging) }
        return try await manager.run(manager.prepare(SDKImportRequest(source: .inbox(path: name)), descriptors: []), staging: staging, hasSwiftToolchain: false, reporter: EventLog().reporter)
    }
}

func writeFile(_ text: String, to url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
}

@discardableResult
func assertApelinError(
    _ code: ApelinError.Code,
    reason: ApelinError.Reason? = nil,
    containing needle: String? = nil,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ body: () throws -> Any,
) -> ApelinError? {
    do {
        _ = try body()
        XCTFail("expected ApelinError(\(code))", file: file, line: line)
        return nil
    } catch let error as ApelinError {
        XCTAssertEqual(error.code, code, "unexpected code: \(error)", file: file, line: line)
        if let reason {
            XCTAssertEqual(error.reason, reason, file: file, line: line)
        }
        if let needle {
            XCTAssertTrue(error.message.localizedCaseInsensitiveContains(needle), "expected \(needle) in \(error.message)", file: file, line: line)
        }
        return error
    } catch {
        XCTFail("unexpected error: \(error)", file: file, line: line)
        return nil
    }
}

@discardableResult
func assertApelinErrorAsync(
    _ code: ApelinError.Code,
    reason: ApelinError.Reason? = nil,
    containing needle: String? = nil,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ body: () async throws -> Any,
) async -> ApelinError? {
    do {
        _ = try await body()
        XCTFail("expected ApelinError(\(code))", file: file, line: line)
        return nil
    } catch let error as ApelinError {
        XCTAssertEqual(error.code, code, "unexpected code: \(error)", file: file, line: line)
        if let reason {
            XCTAssertEqual(error.reason, reason, file: file, line: line)
        }
        if let needle {
            XCTAssertTrue(error.message.localizedCaseInsensitiveContains(needle), "expected \(needle) in \(error.message)", file: file, line: line)
        }
        return error
    } catch {
        XCTFail("unexpected error: \(error)", file: file, line: line)
        return nil
    }
}

/// Minimal Mach-O headers (no load commands) for type checks without checked-in binaries.
enum MachOFixture {
    static let arm64: UInt32 = 0x0100_000C
    static let x86_64: UInt32 = 0x0100_0007
    static let dylib = thin(fileType: 6)
    static let object = thin(fileType: 1)
    static let executable = thin(fileType: 2)
    static let bundle = thin(fileType: 8)

    static func thin(fileType: UInt32, cpu: UInt32 = arm64) -> Data {
        var data = Data()
        for word: UInt32 in [0xFEED_FACF, cpu, 0, fileType, 0, 0, 0, 0] {
            withUnsafeBytes(of: word.littleEndian) { data.append(contentsOf: $0) }
        }
        return data
    }

    static func fat(_ slices: [(cpu: UInt32, data: Data)]) -> Data {
        var data = Data()
        func big(_ word: UInt32) {
            withUnsafeBytes(of: word.bigEndian) { data.append(contentsOf: $0) }
        }
        big(0xCAFE_BABE); big(UInt32(slices.count))
        var offset = 64 * ((8 + 20 * slices.count) / 64 + 1)
        var layout: [(Int, Data)] = []
        for slice in slices {
            big(slice.cpu); big(0); big(UInt32(offset)); big(UInt32(slice.data.count)); big(6)
            layout.append((offset, slice.data))
            offset += 64 * (slice.data.count / 64 + 1)
        }
        for (start, bytes) in layout {
            data.append(Data(count: start - data.count)); data.append(bytes)
        }
        return data
    }

    static func archive(_ members: [(name: String, data: Data)]) -> Data {
        var data = Data("!<arch>\n".utf8)
        for member in members {
            func field(_ text: String, _ width: Int) -> Data {
                Data(text.utf8) + Data(repeating: 0x20, count: width - text.utf8.count)
            }
            data += field(member.name, 16) + field("0", 12) + field("0", 6) + field("0", 6) + field("644", 8)
            data += field(String(member.data.count), 10) + Data([0x60, 0x0A]) + member.data
            if member.data.count % 2 == 1 {
                data.append(0x0A)
            }
        }
        return data
    }
}

enum SDKFixture {
    @discardableResult
    static func make(at url: URL, canonicalName: String = "iphoneos99.0", version: String = "99.0") throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        try writeFile(#"{"CanonicalName": "\#(canonicalName)", "Version": "\#(version)", "DisplayName": "iOS \#(version)"}"#, to: url.appendingPathComponent("SDKSettings.json"))
        let foundation = url.appendingPathComponent("System/Library/Frameworks/Foundation.framework")
        try writeFile("--- !tapi-tbd\ntbd-version:     4\ntargets:         [ arm64e-ios,\n                   arm64e.x1-ios ]\ninstall-name:    '/System/Library/Frameworks/Foundation.framework/Foundation'\n...\n", to: foundation.appendingPathComponent("Foundation.tbd"))
        try writeFile("// Foundation\n", to: foundation.appendingPathComponent("Headers/Foundation.h"))
        let lib = url.appendingPathComponent("usr/lib")
        try fm.createDirectory(at: lib, withIntermediateDirectories: true)
        try MachOFixture.dylib.write(to: lib.appendingPathComponent("libfixture.dylib"))
        try MachOFixture.archive([("fixture.o", MachOFixture.object)]).write(to: lib.appendingPathComponent("libfixture.a"))
        try writeFile("// swift-interface-format-version: 1.0\n// swift-compiler-version: Apple Swift version 9.9 (fixture)\n", to: lib.appendingPathComponent("swift/Swift.swiftmodule/arm64e-apple-ios.swiftinterface"))
        try fm.createSymbolicLink(atPath: lib.appendingPathComponent("libfixture.1.dylib").path, withDestinationPath: "libfixture.dylib")
        return url
    }
}

enum ArchiveFixture {
    enum Kind { case tarXZ, tarZstd, zip }

    struct Entry {
        var name: String
        var data: Data?
        var symlink: String?
        var directory = false
        var mode: Int32 = 0o644
    }

    static func entries(of folder: URL, prefix: String) throws -> [Entry] {
        var entries: [Entry] = [Entry(name: prefix, directory: true)]
        let enumerator = FileManager.default.enumerator(atPath: folder.path)!
        while let relative = enumerator.nextObject() as? String {
            let path = folder.appendingPathComponent(relative).path
            let name = prefix + "/" + relative
            switch try FileManager.default.attributesOfItem(atPath: path)[.type] as? FileAttributeType {
            case .typeDirectory?: entries.append(Entry(name: name, directory: true))
            case .typeSymbolicLink?: try entries.append(Entry(name: name, symlink: FileManager.default.destinationOfSymbolicLink(atPath: path)))
            default: entries.append(Entry(name: name, data: FileManager.default.contents(atPath: path)))
            }
        }
        return entries
    }

    static func write(_ entries: [Entry], kind: Kind, to url: URL) throws {
        let archive = archive_write_new()!
        defer { archive_write_free(archive) }
        switch kind {
        case .tarXZ: archive_write_set_format_pax_restricted(archive); archive_write_add_filter_xz(archive)
        case .tarZstd: archive_write_set_format_pax_restricted(archive); archive_write_add_filter_zstd(archive)
        case .zip: archive_write_set_format_zip(archive)
        }
        guard archive_write_open_filename(archive, url.path) == ARCHIVE_OK else {
            throw NSError(domain: "ArchiveFixture", code: 1, userInfo: [NSLocalizedDescriptionKey: String(cString: archive_error_string(archive))])
        }
        for item in entries {
            let entry = archive_entry_new()!
            defer { archive_entry_free(entry) }
            archive_entry_set_pathname(entry, item.name)
            if item.directory {
                archive_entry_set_filetype(entry, UInt32(S_IFDIR)); archive_entry_set_perm(entry, 0o755)
            } else if let target = item.symlink {
                archive_entry_set_filetype(entry, UInt32(S_IFLNK)); archive_entry_set_symlink(entry, target); archive_entry_set_perm(entry, 0o755)
            } else {
                archive_entry_set_filetype(entry, UInt32(S_IFREG)); archive_entry_set_perm(entry, mode_t(item.mode)); archive_entry_set_size(entry, Int64(item.data?.count ?? 0))
            }
            archive_write_header(archive, entry)
            if let data = item.data, !data.isEmpty {
                _ = data.withUnsafeBytes { archive_write_data(archive, $0.baseAddress, $0.count) }
            }
        }
        archive_write_close(archive)
    }
}

final class EventLog: @unchecked Sendable {
    private let stored = Locked<[(String, JSONValue?)]>([])

    var events: [(String, JSONValue?)] {
        stored.value
    }

    var kinds: [String] {
        events.map(\.0)
    }

    func append(_ kind: String, _ payload: JSONValue?) {
        stored.withLock { $0.append((kind, payload)) }
    }

    func last(_ kind: String) -> JSONValue? {
        events.last { $0.0 == kind }?.1
    }

    var reporter: TaskReporter {
        TaskReporter { [self] kind, payload in append(kind, payload) }
    }

    func waitForTerminalState(timeout: TimeInterval = 5) async -> JSONValue? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let state = last(TaskEvent.stateKind), state["state"]?.stringValue != TaskState.running.rawValue {
                return state
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return last(TaskEvent.stateKind)
    }
}
