import ApelinCore
import ApelinProtocol
import CryptoKit
import Darwin
import Foundation

/// Copies relayed tool-call attachments into unlinked read-only files in a private 0700 directory.
struct AttachmentCopies: Sendable {
    struct Copy {
        let descriptor: OwnedDescriptor
        let byteCount: Int
        let sha256: String
    }

    let directory: URL

    func sweep() {
        let path = directory.path
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: path) else { return }
        for name in names where name.hasPrefix("attachment.") {
            unlink(path + "/" + name)
        }
    }

    func copy(_ source: Int32, maximumBytes: Int) throws -> Copy {
        var info = stat()
        guard fstat(source, &info) == 0 else { throw ApelinError(.badRequest, "an attachment's descriptor is not open") }
        guard info.st_mode & S_IFMT == S_IFREG else { throw ApelinError(.badRequest, "an attachment is not a regular file") }
        guard info.st_size <= off_t(maximumBytes) else {
            throw ApelinError(.badRequest, "an attachment is \(info.st_size) bytes, over the \(maximumBytes)-byte limit")
        }
        let (writer, reader) = try create()
        defer { close(writer) }
        do {
            let (count, hex) = try copyAndHash(
                from: source, to: writer, maxBytes: Int64(maximumBytes),
                readError: "an attachment cannot be read",
                writeError: "the attachment copy cannot be written",
                limitError: "an attachment grew past the \(maximumBytes)-byte limit while it was read",
                readCode: .badRequest, writeCode: .unavailable,
            )
            return Copy(descriptor: reader, byteCount: Int(count), sha256: "sha256:" + hex)
        } catch {
            reader.close()
            throw error
        }
    }

    private func create() throws -> (Int32, OwnedDescriptor) {
        try prepareDirectory()
        var template = Array((directory.path + "/attachment.XXXXXX").utf8CString)
        let writer = template.withUnsafeMutableBufferPointer { mkstemp($0.baseAddress!) }
        guard writer >= 0 else { throw ApelinError(.unavailable, "no attachment copy can be made: \(String(cString: strerror(errno)))") }
        let path = String(cString: template)
        let reader = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        let failure = errno
        unlink(path)
        guard reader >= 0 else {
            close(writer)
            throw ApelinError(.unavailable, "no attachment copy can be made: \(String(cString: strerror(failure)))")
        }
        _ = fcntl(writer, F_SETFD, FD_CLOEXEC)
        _ = fchmod(writer, 0o400)
        return (writer, OwnedDescriptor(adopting: reader))
    }

    private func prepareDirectory() throws {
        let path = directory.path
        if mkdir(path, 0o700) != 0, errno != EEXIST {
            throw ApelinError(.unavailable, "\(path) cannot be made: \(String(cString: strerror(errno)))")
        }
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
            throw ApelinError(.unavailable, "\(path) is not a private directory of this process's user")
        }
    }
}
