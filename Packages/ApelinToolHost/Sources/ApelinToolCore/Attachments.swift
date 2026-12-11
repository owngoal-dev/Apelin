import Darwin
import Foundation

/// Owned duplicate of a descriptor ready to send; closed on release.
public final class ToolOutgoingAttachment: @unchecked Sendable {
    public let descriptor: Int32
    public let mimeType, name, argument: String?

    public init(duplicating descriptor: Int32, argument: String? = nil, mimeType: String? = nil, name: String? = nil) throws {
        let copy = fcntl(descriptor, F_DUPFD_CLOEXEC, 0)
        guard copy >= 0 else { throw ToolAttachmentError.system("dup", errno) }
        self.descriptor = copy
        self.argument = argument
        self.mimeType = mimeType
        self.name = name
    }

    public init(path: String, argument: String? = nil, mimeType: String? = nil, name: String? = nil) throws {
        guard !path.utf8.contains(0) else { throw ToolAttachmentError.rejected("path contains NUL") }
        let opened = open(path, O_RDONLY | O_CLOEXEC)
        guard opened >= 0 else { throw ToolAttachmentError.system("open", errno) }
        descriptor = opened
        self.argument = argument
        self.mimeType = mimeType
        self.name = name ?? (path as NSString).lastPathComponent
    }

    deinit { close(descriptor) }
}

/// Owned descriptor received from the peer; closed on release.
public final class ToolReceivedAttachment: @unchecked Sendable {
    public let id: String
    public let descriptor: Int32
    public let byteCount: Int
    public let mimeType, name: String?

    init(id: String, descriptor: Int32, byteCount: Int, mimeType: String?, name: String?) {
        self.id = id
        self.descriptor = descriptor
        self.byteCount = byteCount
        self.mimeType = mimeType
        self.name = name
    }

    public func readAll(limit: Int = .max) throws -> Data {
        guard byteCount <= limit else { throw ToolAttachmentError.rejected("attachment is \(byteCount) bytes, over \(limit)") }
        var data = Data(count: byteCount)
        var offset = 0
        try data.withUnsafeMutableBytes { raw in
            while offset < byteCount {
                let count = pread(descriptor, raw.baseAddress! + offset, byteCount - offset, off_t(offset))
                guard count >= 0 || errno != EINTR else { continue }
                guard count >= 0 else { throw ToolAttachmentError.system("pread", errno) }
                guard count > 0 else { break }
                offset += count
            }
        }
        return data.prefix(offset)
    }

    deinit { close(descriptor) }
}

public enum ToolAttachmentError: Error, Equatable, CustomStringConvertible {
    case system(String, Int32), rejected(String), missing(String)

    public var description: String {
        switch self {
        case let .system(call, code): "\(call): \(String(cString: strerror(code)))"
        case let .rejected(reason): reason
        case let .missing(id): "attachment \(id) never arrived"
        }
    }
}

/// One end of an `AF_UNIX` `SOCK_DGRAM` pair carrying one `SCM_RIGHTS` descriptor per attachment ID.
public final class ToolAttachmentChannel: @unchecked Sendable {
    private static let headerSpace = (MemoryLayout<cmsghdr>.size + 3) & ~3

    private let socket: Int32
    private let maxBytes, maxPending: Int
    private let maxAge: TimeInterval = 60
    private let condition = NSCondition()
    private var pending: [String: (descriptor: Int32, size: Int, received: Date)] = [:]
    @objc private dynamic var rejected: [String: String] = [:]
    @objc private dynamic var stopped = false
    /// Owned by the receive loop while running; `stop()` closes the fds only if the loop already ended.
    @objc private dynamic var receiving = false
    @objc private dynamic var wakeRead: Int32 = -1
    @objc private dynamic var wakeWrite: Int32 = -1

    public init(socket: Int32, maxAttachmentBytes: Int, maxPending: Int) {
        self.socket = socket
        maxBytes = maxAttachmentBytes
        self.maxPending = maxPending
        var one: Int32 = 1
        _ = setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(socket, F_SETFD, FD_CLOEXEC)
    }

    public static func makePair() throws -> (Int32, Int32) {
        try makeFDs("socketpair") { socketpair(AF_UNIX, SOCK_DGRAM, 0, $0) }
    }

    public static func makePipe() throws -> (read: Int32, write: Int32) {
        try makeFDs("pipe") { pipe($0) }
    }

    public static func startThread(named name: String, _ body: @escaping () -> Void) {
        let thread = Thread(block: body)
        thread.name = name
        thread.start()
    }

    private static func makeFDs(_ call: String, _ create: (UnsafeMutablePointer<Int32>) -> Int32) throws -> (Int32, Int32) {
        var fds: [Int32] = [-1, -1]
        guard create(&fds) == 0 else { throw ToolAttachmentError.system(call, errno) }
        fds.forEach { _ = fcntl($0, F_SETFD, FD_CLOEXEC) }
        return (fds[0], fds[1])
    }

    /// Validates outgoing attachments (count, regular file, size) and assigns IDs for both host and extension.
    public static func prepareOutgoing(
        _ attachments: [ToolOutgoingAttachment],
        limits: ToolProtocolLimits,
        includeArgument: Bool = true,
        nextID: () -> String,
    ) throws -> (references: [ToolAttachmentReference], files: [(id: String, file: ToolOutgoingAttachment)]) {
        guard attachments.count <= limits.maxAttachmentsPerFrame else {
            throw ToolError("more than \(limits.maxAttachmentsPerFrame) attachments", code: .attachmentRejected)
        }
        let pairs: [(ToolAttachmentReference, (String, ToolOutgoingAttachment))] = try attachments.map { file in
            var info = stat()
            guard fstat(file.descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= off_t(limits.maxAttachmentBytes) else {
                throw ToolError("an attachment is not a regular file under \(limits.maxAttachmentBytes) bytes", code: .attachmentRejected)
            }
            let id = nextID()
            return (ToolAttachmentReference(id: id, argument: includeArgument ? file.argument : nil, mimeType: file.mimeType, name: file.name, byteCount: Int(info.st_size)), (id, file))
        }
        return (pairs.map(\.0), pairs.map(\.1))
    }

    public static func sendAll(_ files: [(id: String, file: ToolOutgoingAttachment)], over channel: ToolAttachmentChannel?) throws {
        guard !files.isEmpty else { return }
        guard let channel else { throw ToolError("this process has no attachment socket", code: .attachmentRejected) }
        for (id, file) in files {
            do { try channel.send(id: id, descriptor: file.descriptor) }
            catch { throw ToolError("\(error)", code: .attachmentRejected) }
        }
    }

    @objc public dynamic func start() {
        guard let pipeFDs = try? Self.makePipe() else { return }
        wakeRead = pipeFDs.read
        wakeWrite = pipeFDs.write
        receiving = true
        Self.startThread(named: "ApelinTool.attachments") { [self] in receiveLoop() }
    }

    @objc public dynamic func stop() {
        condition.withLock {
            guard !stopped else { return }
            stopped = true
            pending.values.forEach { close($0.descriptor) }
            pending.removeAll()
            condition.broadcast()
            // Under the lock so the loop cannot close `wakeWrite` before the wake byte is written.
            guard receiving else { closeDescriptors(); return }
            var byte: UInt8 = 1
            _ = write(wakeWrite, &byte, 1)
        }
    }

    @objc public dynamic func send(id: String, descriptor: Int32) throws {
        guard ToolFrame.isValidRequestID(id) else { throw ToolAttachmentError.rejected("invalid attachment id") }
        var payload = Array(id.utf8)
        var control = [UInt8](repeating: 0, count: Self.headerSpace + Self.align(MemoryLayout<Int32>.size))
        control.withUnsafeMutableBytes { raw in
            let header = raw.baseAddress!.assumingMemoryBound(to: cmsghdr.self)
            header.pointee.cmsg_len = socklen_t(Self.headerSpace + MemoryLayout<Int32>.size)
            header.pointee.cmsg_level = SOL_SOCKET
            header.pointee.cmsg_type = SCM_RIGHTS
            var value = descriptor
            memcpy(raw.baseAddress! + Self.headerSpace, &value, MemoryLayout<Int32>.size)
        }
        var attempts = 0
        while true {
            guard Self.withMessage(&payload, &control, { sendmsg(socket, &$0, 0) }) < 0 else { return }
            // Full datagram queue reports ENOBUFS until the receiver drains it.
            guard errno == EINTR || ((errno == ENOBUFS || errno == EAGAIN) && attempts < 200) else {
                throw ToolAttachmentError.system("sendmsg", errno)
            }
            attempts += 1
            usleep(5000)
        }
    }

    public func claim(_ reference: ToolAttachmentReference, timeout: TimeInterval) -> Result<ToolReceivedAttachment, ToolAttachmentError> {
        let deadline = Date().addingTimeInterval(timeout)
        return condition.withLock {
            func takePending() -> ToolReceivedAttachment? {
                pending.removeValue(forKey: reference.id).map {
                    ToolReceivedAttachment(id: reference.id, descriptor: $0.descriptor, byteCount: $0.size, mimeType: reference.mimeType, name: reference.name)
                }
            }
            while true {
                if let file = takePending() {
                    return .success(file)
                }
                if let reason = rejected.removeValue(forKey: reference.id) {
                    return .failure(.rejected(reason))
                }
                guard !stopped, condition.wait(until: deadline) else {
                    return takePending().map(Result.success) ?? .failure(.missing(reference.id))
                }
            }
        }
    }

    @objc public dynamic func discard(ids: [String]) {
        condition.withLock {
            for id in ids {
                pending.removeValue(forKey: id).map { _ = close($0.descriptor) }
                rejected.removeValue(forKey: id)
            }
        }
    }

    @objc private dynamic func receiveLoop() {
        defer { condition.withLock { receiving = false; guard stopped else { return }; closeDescriptors() } }
        var payload = [UInt8](repeating: 0, count: ToolProtocol.maxRequestIDBytes + 1)
        var control = [UInt8](repeating: 0, count: Self.headerSpace + Self.align(8 * MemoryLayout<Int32>.size))
        while true {
            var polls = [pollfd(fd: socket, events: Int16(POLLIN), revents: 0), pollfd(fd: wakeRead, events: Int16(POLLIN), revents: 0)]
            let ready = poll(&polls, 2, -1)
            guard ready >= 0 || errno == EINTR else { return }
            guard ready > 0 else { continue }
            guard polls[1].revents == 0 else { return }
            guard polls[0].revents & Int16(POLLIN) != 0 else { guard polls[0].revents == 0 else { return }; continue }
            var flags: Int32 = 0
            let count = Self.withMessage(&payload, &control) { message in
                let received = recvmsg(socket, &message, 0)
                flags = message.msg_flags
                return received
            }
            guard count > 0 else { guard count < 0, errno == EINTR || errno == EAGAIN else { return }; continue }
            let descriptors = Self.descriptors(in: control)
            control.withUnsafeMutableBytes { _ = memset($0.baseAddress, 0, $0.count) }
            guard let first = descriptors.first else { continue }
            descriptors.dropFirst().forEach { close($0) }
            _ = fcntl(first, F_SETFD, FD_CLOEXEC)
            let id = String(decoding: payload[0 ..< min(count, ToolProtocol.maxRequestIDBytes)], as: UTF8.self)
            guard count <= ToolProtocol.maxRequestIDBytes, flags & (MSG_TRUNC | MSG_CTRUNC) == 0,
                  descriptors.count == 1, ToolFrame.isValidRequestID(id)
            else { close(first); continue }
            accept(id: id, descriptor: first)
        }
    }

    @objc private dynamic func closeDescriptors() {
        [socket, wakeRead, wakeWrite].filter { $0 >= 0 }.forEach { close($0) }
    }

    @objc private dynamic func accept(id: String, descriptor: Int32) {
        var info = stat()
        let statReason: String? = fstat(descriptor, &info) != 0 ? "fstat failed"
            : info.st_mode & S_IFMT != S_IFREG ? "attachment \(id) is not a regular file"
            : info.st_size > off_t(maxBytes) ? "attachment \(id) is \(info.st_size) bytes, over the \(maxBytes)-byte limit"
            : nil
        condition.withLock {
            defer { condition.broadcast() }
            let now = Date()
            pending = pending.filter { _, entry in
                guard now.timeIntervalSince(entry.received) <= maxAge else { close(entry.descriptor); return false }
                return true
            }
            if rejected.count > maxPending {
                rejected.removeAll()
            }
            guard !stopped else { close(descriptor); return }
            let reason = statReason
                ?? (pending[id] != nil ? "attachment \(id) was sent twice" : nil)
                ?? (pending.count >= maxPending ? "too many unclaimed attachments" : nil)
            guard let reason else { pending[id] = (descriptor, Int(info.st_size), now); return }
            close(descriptor)
            rejected[id] = reason
        }
    }

    private static func withMessage(_ payload: inout [UInt8], _ control: inout [UInt8], _ body: (inout msghdr) -> Int) -> Int {
        payload.withUnsafeMutableBytes { payloadRaw in
            control.withUnsafeMutableBytes { controlRaw in
                var vector = iovec(iov_base: payloadRaw.baseAddress, iov_len: payloadRaw.count)
                return withUnsafeMutablePointer(to: &vector) { vectorPointer in
                    var message = msghdr()
                    message.msg_iov = vectorPointer
                    message.msg_iovlen = 1
                    message.msg_control = controlRaw.baseAddress
                    message.msg_controllen = socklen_t(controlRaw.count)
                    return body(&message)
                }
            }
        }
    }

    /// Darwin aligns `CMSG_*` control data to 32 bits (`__DARWIN_ALIGN32`).
    @objc private dynamic static func align(_ length: Int) -> Int {
        (length + 3) & ~3
    }

    @objc private dynamic static func descriptors(in control: [UInt8]) -> [Int32] {
        var result: [Int32] = []
        control.withUnsafeBytes { raw in
            var offset = 0
            while offset + MemoryLayout<cmsghdr>.size <= raw.count {
                let header = raw.loadUnaligned(fromByteOffset: offset, as: cmsghdr.self)
                let length = Int(header.cmsg_len)
                guard length >= headerSpace, offset + length <= raw.count else { break }
                if header.cmsg_level == SOL_SOCKET, header.cmsg_type == SCM_RIGHTS {
                    for index in 0 ..< (length - headerSpace) / MemoryLayout<Int32>.size {
                        result.append(raw.loadUnaligned(fromByteOffset: offset + headerSpace + index * 4, as: Int32.self))
                    }
                }
                offset += align(length)
            }
        }
        return result
    }
}
