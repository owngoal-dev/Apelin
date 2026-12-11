import Foundation

// LogText lives in ApelinCore; the standalone macOS harness compiles LogText.swift beside this file.
#if canImport(ApelinCore)
    import enum ApelinCore.LogText
#endif

/// Dog's raw level names, read back by Settings ▸ Logs.
public enum DiagnosticLevel: String, Sendable { case verbose, info, warning, error, critical }

/// Append-only Dog-format journal (`<session>.log` + `<session>.old.log`), written synchronously
/// without following symlinks or hard links so Settings ▸ Logs reads it directly.
public final class DiagnosticJournal: @unchecked Sendable {
    public static let rotationBytes = 2 * 1024 * 1024
    public static let retainedJournals = 100
    public static let fileExtension = "log"
    public static let previousSuffix = ".old.log"

    public let url, previousURL: URL
    private let rotationBytes: Int
    private let lock = NSLock()
    @objc private dynamic var descriptor: Int32 = -1
    private var identity: (device: dev_t, inode: ino_t)?
    @objc private dynamic var size = 0
    @objc private dynamic var category: String?
    private let formatter = DiagnosticJournal.formatter("yyyy-MM-dd_HH-mm-ss")

    public init(folder: URL, name: String, rotationBytes: Int = DiagnosticJournal.rotationBytes) {
        url = folder.appendingPathComponent(name + "." + Self.fileExtension)
        previousURL = folder.appendingPathComponent(name + Self.previousSuffix)
        self.rotationBytes = rotationBytes
    }

    deinit {
        if descriptor >= 0 {
            close(descriptor)
        }
    }

    @discardableResult
    public func write(_ category: String, _ message: String, level: DiagnosticLevel = .info, date: Date = Date()) -> Bool {
        lock.withLock {
            let entry = Self.entry(level: level, timestamp: formatter.string(from: date), message: message)
            guard prepare(adding: entry.utf8.count + category.utf8.count + 3) else { return false }
            let data = Array(((self.category == category ? "" : "[\(category)]\n") + entry + "\n").utf8)
            let written = data.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
            size += max(0, written)
            guard written == data.count else {
                // The category line may have been lost: emit it again next time.
                self.category = nil
                return false
            }
            self.category = category
            return true
        }
    }

    public static func entry(level: DiagnosticLevel, timestamp: String, message: String) -> String {
        "* |\(level.rawValue)| \(timestamp)| " + LogText.oneLine(message)
    }

    @objc public dynamic func contents() -> String {
        lock.withLock { [previousURL, url].compactMap { Self.read($0, limit: 2 * rotationBytes) }.joined() }
    }

    @objc public dynamic func tail(bytes: Int) -> String {
        lock.withLock {
            var text = Self.read(url, last: bytes) ?? ""
            let missing = bytes - text.utf8.count
            if missing > 0, let earlier = Self.read(previousURL, last: missing) {
                text = earlier + text
            }
            // Drop a leading partial line when the tail started mid-file.
            guard text.utf8.count >= bytes, let newline = text.firstIndex(of: "\n") else { return text }
            return String(text[text.index(after: newline)...])
        }
    }

    /// Prunes journals beyond the `keeping` most recently written (skipping symlinks and `sparing`).
    @objc public dynamic static func prune(folder: URL, keeping: Int = retainedJournals, sparing: String? = nil) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        var written: [String: (time: Double, current: Bool)] = [:]
        for name in names where name.hasSuffix("." + fileExtension) {
            var metadata = stat()
            guard lstat(folder.appendingPathComponent(name).path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG else { continue }
            let isPrevious = name.hasSuffix(previousSuffix)
            let journal = String(name.dropLast(isPrevious ? previousSuffix.count : fileExtension.count + 1))
            let modified = Double(metadata.st_mtimespec.tv_sec) + Double(metadata.st_mtimespec.tv_nsec) / 1e9
            if !isPrevious || written[journal]?.current != true {
                written[journal] = (modified, !isPrevious)
            }
        }
        let journals = written.sorted { $0.value.time != $1.value.time ? $0.value.time > $1.value.time : $0.key > $1.key }
        for (name, _) in journals.dropFirst(max(0, keeping)) where name != sparing {
            unlink(folder.appendingPathComponent(name + "." + fileExtension).path)
            unlink(folder.appendingPathComponent(name + previousSuffix).path)
        }
    }

    @objc public dynamic static func formatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = format
        return formatter
    }

    @objc private dynamic func prepare(adding bytes: Int) -> Bool {
        if descriptor >= 0, !isStillAtURL() {
            closeFile()
        }
        guard descriptor >= 0 || openFile() else { return false }
        guard size > 0, size + bytes > rotationBytes else { return true }
        closeFile()
        // Keep writing if rename fails: a line is worth more than the size bound.
        _ = rename(url.path, previousURL.path)
        return openFile()
    }

    @objc private dynamic func isStillAtURL() -> Bool {
        var metadata = stat()
        guard lstat(url.path, &metadata) == 0, let identity else { return false }
        return metadata.st_dev == identity.device && metadata.st_ino == identity.inode
    }

    @objc private dynamic func openFile() -> Bool {
        let opened = open(url.path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard opened >= 0 else { return false }
        var metadata = stat()
        guard fstat(opened, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG, metadata.st_nlink == 1, metadata.st_uid == geteuid() else {
            close(opened)
            return false
        }
        descriptor = opened
        identity = (metadata.st_dev, metadata.st_ino)
        size = Int(metadata.st_size)
        category = nil
        return true
    }

    @objc private dynamic func closeFile() {
        if descriptor >= 0 {
            close(descriptor)
        }
        descriptor = -1
        identity = nil
        size = 0
        category = nil
    }

    @objc private dynamic static func read(_ url: URL, limit: Int) -> String? {
        read(url) { (0, min($0, limit)) }
    }

    @objc private dynamic static func read(_ url: URL, last bytes: Int) -> String? {
        read(url) { (max(0, $0 - bytes), min($0, bytes)) }
    }

    private static func read(_ url: URL, span: (Int) -> (offset: Int, count: Int)) -> String? {
        let opened = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard opened >= 0 else { return nil }
        defer { close(opened) }
        var metadata = stat()
        guard fstat(opened, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG else { return nil }
        let (offset, count) = span(Int(metadata.st_size))
        var data = Data(count: count)
        let read = data.withUnsafeMutableBytes { pread(opened, $0.baseAddress, count, off_t(offset)) }
        guard read >= 0 else { return nil }
        return String(decoding: data.prefix(read), as: UTF8.self)
    }
}
