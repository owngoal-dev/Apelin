import Darwin
import Foundation

/// No-follow POSIX directory, file-verification, locking, and atomic-write primitives.
public enum SafeFile {
    public enum Failure: Error, Equatable {
        case unsafe
    }

    public static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    /// Opens `path` as a directory without following a symlink at its last component;
    /// returns `nil` on `ENOENT` when `missingIsNil` is true.
    public static func openDirectory(atPath path: String, missingIsNil: Bool = true) throws -> Int32? {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            if missingIsNil, errno == ENOENT {
                return nil
            }
            throw missingIsNil ? posixError() : Failure.unsafe
        }
        guard info.st_mode & S_IFMT == S_IFDIR, let canonical = CanonicalPath.resolve(path) else {
            throw Failure.unsafe
        }
        let fd = open(canonical, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw posixError() }
        var opened = stat()
        guard fstat(fd, &opened) == 0, opened.st_dev == info.st_dev, opened.st_ino == info.st_ino else {
            close(fd)
            throw Failure.unsafe
        }
        return fd
    }

    /// Opens `name` inside `parent` without following links; optionally creates it first.
    public static func openSubdirectory(_ name: String, in parent: Int32, making: Bool = false) throws -> Int32? {
        if making, mkdirat(parent, name, 0o755) != 0, errno != EEXIST {
            throw posixError()
        }
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT {
                return nil
            }
            throw Failure.unsafe
        }
        return fd
    }

    /// Verifies `fd` is a singly linked regular file owned by the current euid.
    public static func checkOwnedRegular(_ fd: Int32, checkMode: Bool = true, maxBytes: Int64? = nil) throws {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw posixError() }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_uid == geteuid(),
              !checkMode || info.st_mode & 0o022 == 0,
              maxBytes.map({ info.st_size <= $0 }) ?? true
        else {
            throw Failure.unsafe
        }
    }

    /// Acquires an exclusive `flock` on `lockName` inside `directory` for the duration of `operation`.
    public static func withLock<T>(
        in directory: Int32,
        named lockName: String,
        checkMode: Bool,
        openFailureIsUnsafe: Bool = false,
        _ operation: () throws -> T,
    ) throws -> T {
        let lock = openat(directory, lockName, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard lock >= 0 else { throw openFailureIsUnsafe ? Failure.unsafe : posixError() }
        defer { close(lock) }
        try checkOwnedRegular(lock, checkMode: checkMode)
        guard flock(lock, LOCK_EX) == 0 else { throw posixError() }
        defer { flock(lock, LOCK_UN) }
        return try operation()
    }

    /// Writes `data` to a temporary sibling, fsyncs, optionally runs `prepare`/`beforeRename`, and atomically renames over `name`.
    @discardableResult
    public static func writeAtomic(
        _ data: Data,
        named name: String,
        in directory: Int32,
        prefix: String,
        mode: mode_t = 0o600,
        syncDirectory: Bool = false,
        prepare: ((Int32) throws -> Void)? = nil,
        beforeRename: (() throws -> Bool)? = nil,
    ) throws -> Bool {
        let temporary = "\(prefix)\(UUID().uuidString).tmp"
        let fd = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
        guard fd >= 0 else { throw posixError() }
        defer { close(fd); unlinkat(directory, temporary, 0) }
        if let prepare {
            try prepare(fd)
        }
        try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: data)
        guard fsync(fd) == 0 else { throw posixError() }
        if let beforeRename, try !beforeRename() {
            return false
        }
        guard renameat(directory, temporary, directory, name) == 0 else { throw posixError() }
        if syncDirectory {
            guard fsync(directory) == 0 else { throw posixError() }
        }
        return true
    }

    /// Lists entry names in an opened directory descriptor, excluding `.` and `..`.
    public static func entries(in directory: Int32) throws -> [String] {
        let duplicate = dup(directory)
        guard duplicate >= 0, let stream = fdopendir(duplicate) else {
            if duplicate >= 0 {
                close(duplicate)
            }
            throw posixError()
        }
        defer { closedir(stream) }
        rewinddir(stream)
        var names: [String] = []
        while let entry = readdir(stream) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) {
                String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
            }
            if name != ".", name != ".." {
                names.append(name)
            }
        }
        return names
    }
}
