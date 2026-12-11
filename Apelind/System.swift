import ApelinCore
import ApelinProtocol
import CryptoKit
import Darwin
import Dispatch
import Foundation
import XPC

// Private or Mac-only in iOS SDK headers, public in libSystem on every supported iOS.

@_silgen_name("xpc_connection_create_mach_service")
func daemonCreateMachServiceListener(_ name: UnsafePointer<CChar>, _ queue: DispatchQueue?, _ flags: UInt64) -> xpc_connection_t?

@_silgen_name("xpc_connection_get_audit_token")
func daemonConnectionAuditToken(_ connection: xpc_connection_t, _ token: UnsafeMutablePointer<audit_token_t>)

@_silgen_name("xpc_copy_entitlement_for_token")
func daemonCopyEntitlement(_ name: UnsafePointer<CChar>, _ token: UnsafeMutablePointer<audit_token_t>) -> xpc_object_t?

@_silgen_name("proc_pidpath")
func daemonProcPIDPath(_ pid: Int32, _ buffer: UnsafeMutableRawPointer, _ size: UInt32) -> Int32

let machServiceListener: UInt64 = 1 // XPC_CONNECTION_MACH_SERVICE_LISTENER

func executablePath(pid: Int32) -> String? {
    var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
    let length = buffer.withUnsafeMutableBytes { daemonProcPIDPath(pid, $0.baseAddress!, UInt32($0.count)) }
    return length > 0 ? CanonicalPath.resolve(String(cString: buffer)) : nil
}

func canonicalPath(_ path: String) -> String? {
    CanonicalPath.resolve(path)
}

func bootstrapPath(_ relative: String, installRoot: String) -> String {
    (installRoot == "/" ? "" : installRoot) + relative
}

func tokenHasEntitlement(_ name: String, token: inout audit_token_t) -> Bool {
    guard let value = name.withCString({ daemonCopyEntitlement($0, &token) }) else { return false }
    return xpc_get_type(value) == AppXPC.typeBool && xpc_bool_get_value(value)
}

func normalizeSHA256Hex(_ digest: String, caseInsensitive: Bool = true) -> String? {
    let raw = digest.hasPrefix("sha256:") ? String(digest.dropFirst(7)) : digest
    let hex = caseInsensitive ? raw.lowercased() : raw
    guard hex.count == 64, hex.utf8.allSatisfy({ (48 ... 57).contains($0) || (97 ... 102).contains($0) }) else { return nil }
    return hex
}

extension SHA256Digest {
    var hex: String {
        map { String(format: "%02x", $0) }.joined()
    }
}

func writeAll(to descriptor: Int32, bytes: UnsafeRawBufferPointer, step: String, code: ApelinError.Code = .internal) throws {
    var written = 0
    while written < bytes.count {
        let n = Darwin.write(descriptor, bytes.baseAddress!.advanced(by: written), bytes.count - written)
        if n < 0, errno == EINTR {
            continue
        }
        guard n > 0 else { throw ApelinError(code, "\(step): \(String(cString: strerror(errno)))") }
        written += n
    }
}

func sha256Hex(descriptor: Int32) throws -> String {
    var hash = SHA256()
    var offset: off_t = 0
    var buffer = [UInt8](repeating: 0, count: 1 << 16)
    while true {
        let n = buffer.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress, $0.count, offset) }
        if n < 0, errno == EINTR {
            continue
        }
        guard n >= 0 else { throw ApelinError(.internal, String(cString: strerror(errno))) }
        if n == 0 {
            break
        }
        hash.update(data: buffer[0 ..< n])
        offset += off_t(n)
    }
    return hash.finalize().hex
}

func readBounded(
    descriptor: Int32,
    maxBytes: Int,
    positional: Bool = true,
    error: String,
    limitError: String,
    code: ApelinError.Code = .badRequest,
) throws -> Data {
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 1 << 16)
    var offset: off_t = 0
    while true {
        let n = buffer.withUnsafeMutableBytes { bytes in
            positional ? pread(descriptor, bytes.baseAddress, bytes.count, offset) : read(descriptor, bytes.baseAddress, bytes.count)
        }
        if n < 0, errno == EINTR {
            continue
        }
        guard n >= 0 else { throw ApelinError(code, "\(error): \(String(cString: strerror(errno)))") }
        if n == 0 {
            break
        }
        guard data.count + n <= maxBytes else { throw ApelinError(code, limitError) }
        data.append(contentsOf: buffer[0 ..< n])
        offset += off_t(n)
    }
    return data
}

func copyAndHash(
    from source: Int32,
    to destination: Int32,
    maxBytes: Int64,
    bufferSize: Int = 256 * 1024,
    readError: String,
    writeError: String,
    limitError: String,
    readCode: ApelinError.Code = .internal,
    writeCode: ApelinError.Code = .internal,
) throws -> (byteCount: Int64, sha256Hex: String) {
    var hash = SHA256()
    let buffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 16)
    defer { buffer.deallocate() }
    var offset: Int64 = 0
    while true {
        let n = pread(source, buffer, bufferSize, off_t(offset))
        if n < 0, errno == EINTR {
            continue
        }
        guard n >= 0 else { throw ApelinError(readCode, "\(readError): \(String(cString: strerror(errno)))") }
        if n == 0 {
            break
        }
        guard offset + Int64(n) <= maxBytes else { throw ApelinError(.badRequest, limitError) }
        let chunk = UnsafeRawBufferPointer(start: buffer, count: n)
        hash.update(bufferPointer: chunk)
        try writeAll(to: destination, bytes: chunk, step: writeError, code: writeCode)
        offset += Int64(n)
    }
    return (offset, hash.finalize().hex)
}

func writePrivateJSON<T: Encodable>(_ value: T, to file: URL, encode: (T) throws -> Data = JSONCoding.encode) throws {
    try FileManager.default.createDirectory(
        at: file.deletingLastPathComponent(),
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700],
    )
    try encode(value).write(to: file, options: .atomic)
}
