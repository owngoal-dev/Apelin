import Darwin
import Foundation

/// Reads bounded newline-terminated lines from one descriptor on one thread (non-owning).
public final class LineReader {
    public enum Event: Equatable { case line(Data), oversized, endOfFile }

    private let descriptor: Int32
    private let maxLineBytes: Int
    private var buffer = Data()
    @objc private dynamic var skipping = false
    @objc private dynamic var finished = false
    private var chunk = [UInt8](repeating: 0, count: 64 * 1024)

    public init(descriptor: Int32, maxLineBytes: Int) {
        self.descriptor = descriptor
        self.maxLineBytes = maxLineBytes
    }

    public func forEach(onOversized: () -> Void, onLine: (Data) -> Void) {
        while true {
            switch next() {
            case let .line(line): onLine(line)
            case .oversized: onOversized()
            case .endOfFile: return
            }
        }
    }

    public func next() -> Event {
        while true {
            if let newline = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex ..< newline]
                buffer.removeSubrange(buffer.startIndex ... newline)
                guard !skipping else { skipping = false; continue }
                guard line.count <= maxLineBytes else { return .oversized }
                var trimmed = Data(line)
                if trimmed.last == 0x0D {
                    trimmed.removeLast()
                }
                guard !trimmed.isEmpty else { continue }
                return .line(trimmed)
            }
            if !skipping, buffer.count > maxLineBytes {
                buffer.removeAll(keepingCapacity: false)
                skipping = true
                return .oversized
            }
            if skipping {
                buffer.removeAll(keepingCapacity: true)
            }
            guard !finished else { return .endOfFile }
            let count = chunk.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
            if count > 0 {
                buffer.append(contentsOf: chunk[0 ..< count])
            } else if count == 0 {
                finished = true
                if !buffer.isEmpty, !skipping {
                    buffer.append(0x0A)
                }
            } else if errno != EINTR {
                finished = true
                return .endOfFile
            }
        }
    }
}

/// Serialises full frame writes to a descriptor (non-owning, `F_SETNOSIGPIPE`).
public final class LineWriter: @unchecked Sendable {
    private let descriptor: Int32
    private let lock = NSLock()

    public init(descriptor: Int32) {
        self.descriptor = descriptor
        _ = fcntl(descriptor, F_SETNOSIGPIPE, 1)
    }

    public func write(_ data: Data) {
        lock.withLock {
            data.withUnsafeBytes { raw in
                guard var pointer = raw.baseAddress else { return }
                var remaining = raw.count
                while remaining > 0 {
                    let written = Darwin.write(descriptor, pointer, remaining)
                    if written < 0, errno == EINTR {
                        continue
                    }
                    guard written >= 0 else { return }
                    remaining -= written
                    pointer += written
                }
            }
        }
    }
}
