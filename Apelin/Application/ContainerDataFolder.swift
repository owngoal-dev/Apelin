import ApelinCore
import Foundation

/// Migrates `<container>/Documents/wiki.qaq.apelin` from 0.3.5 and earlier into mobile's data folder on rootless (#37).
enum ContainerDataFolder {
    struct Recovery: Equatable {
        var moved: [String] = [], replaced: [String] = [], kept: [String] = [], left: [String] = []
        var memories = 0, memoriesLeft = 0
        var setAside: String?
    }

    private static let stays: Set = ["memories.json", "memories.lock", "console/running"]

    static func recover(from stray: DataFolder, into folder: DataFolder, now: Date = Date()) -> Recovery? {
        guard isDirectory(stray.root.path), isDirectory(folder.root.path),
              let strayPath = CanonicalPath.resolve(stray.root.path), let folderPath = CanonicalPath.resolve(folder.root.path),
              !CanonicalPath.isCanonical(strayPath, inside: folderPath), !CanonicalPath.isCanonical(folderPath, inside: strayPath)
        else { return nil }
        var recovery = Recovery()
        merge("", from: stray.root.path, to: folder.root.path, into: &recovery)
        mergeMemories(from: stray, into: folder, into: &recovery)
        let parent = stray.root.deletingLastPathComponent(), base = stray.root.lastPathComponent + ".migrated"
        for name in [base, base + "-" + stamp(now)] {
            if renamex_np(stray.root.path, parent.appendingPathComponent(name).path, UInt32(RENAME_EXCL)) == 0 {
                recovery.setAside = name
                break
            }
        }
        return recovery
    }

    private static func merge(
        _ relative: String, from source: String, to target: String,
        made makeParent: () -> Bool = { true }, into recovery: inout Recovery,
    ) {
        var exists = isDirectory(target)
        func made() -> Bool {
            if !exists {
                exists = makeParent() && (mkdir(target, 0o755) == 0 || isDirectory(target))
            }
            return exists
        }
        for entry in ((try? FileManager.default.contentsOfDirectory(atPath: source)) ?? []).sorted() {
            let path = relative.isEmpty ? entry : relative + "/" + entry
            let from = source + "/" + entry, to = target + "/" + entry
            var info = stat(), there = stat()
            guard lstat(from, &info) == 0 else { continue }
            if stays.contains(path) {
                if path == "console/running" {
                    recovery.left.append(path)
                }
                continue
            }
            let found = exists && lstat(to, &there) == 0
            let kind = info.st_mode & S_IFMT, thereKind = there.st_mode & S_IFMT
            if kind == S_IFDIR, !found || thereKind == S_IFDIR {
                merge(path, from: from, to: to, made: made, into: &recovery)
            } else if kind != S_IFREG || found && thereKind != S_IFREG {
                recovery.left.append(path)
            } else if !found, made(), renamex_np(from, to, UInt32(RENAME_EXCL)) == 0 {
                recovery.moved.append(path)
            } else if found, (info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec) <= (there.st_mtimespec.tv_sec, there.st_mtimespec.tv_nsec) {
                recovery.kept.append(path)
            } else if found, renamex_np(from, to, UInt32(RENAME_SWAP)) == 0 {
                recovery.replaced.append(path)
            } else {
                recovery.left.append(path)
            }
        }
    }

    private static func mergeMemories(from stray: DataFolder, into folder: DataFolder, into recovery: inout Recovery) {
        var info = stat()
        guard lstat(stray.root.appendingPathComponent("memories.json").path, &info) == 0 else { return }
        let store = MemoryStore(root: folder.root)
        guard let records = try? MemoryStore(root: stray.root).read().records, var snapshot = try? store.read() else {
            recovery.left.append("memories.json")
            return
        }
        for record in records where !snapshot.records.contains(where: { $0.id == record.id }) {
            guard let saved = try? store.save(record, revision: snapshot.revision) else { continue }
            snapshot = saved
            recovery.memories += 1
        }
        recovery.memoriesLeft = records.filter { !snapshot.records.contains($0) }.count
    }

    /// Directory itself, never following symlinks.
    private static func isDirectory(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
    }

    private static func stamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: date)
    }
}
