import ApelinCore
import Foundation

/// Detects projects removed from `Projects/` since the app last saw that same folder (dev/ino),
/// preventing an empty or wrong data folder from wiping chats (#37).
enum DeletedProjects {
    struct Gone: Equatable {
        var projects: Set<String> = []
        var conversations: [UUID] = []
    }

    struct Seen: Codable, Equatable {
        var device: UInt64
        var inode: UInt64
        var names: [String]
    }

    static func seenFile(in folder: DataFolder) -> URL {
        folder.root.appendingPathComponent("projects-seen.json")
    }

    static func gone(from conversations: [ChatSummary], listed: [String], seen: Set<String>) -> Gone {
        let vanished = seen.subtracting(listed)
        let orphaned = conversations.filter { $0.projectName.map(vanished.contains) ?? false }
        return Gone(projects: Set(orphaned.compactMap(\.projectName)), conversations: orphaned.map(\.id))
    }

    static func gone(from conversations: [ChatSummary], in folder: DataFolder) -> Gone {
        guard let reading = reading(in: folder) else { return Gone() }
        let file = seenFile(in: folder)
        // persisted-read: an unreadable record only means nothing was seen, so nothing is taken
        let previous = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Seen.self, from: $0) }
        let seen = previous.map { $0.device == reading.device && $0.inode == reading.inode ? Set($0.names) : [] } ?? []
        let gone = gone(from: conversations, listed: reading.names, seen: seen)
        let next = Seen(device: reading.device, inode: reading.inode, names: Set(reading.names).union(gone.projects).sorted())
        if next != previous, let data = try? JSONEncoder().encode(next) {
            try? data.write(to: file, options: .atomic)
        }
        return gone
    }

    static func reading(in folder: DataFolder) -> Seen? {
        var info = stat()
        guard let root = CanonicalPath.resolve(folder.root.path),
              let projects = CanonicalPath.resolve(folder.projects.path), projects == root + "/Projects",
              stat(projects, &info) == 0,
              let names = try? FileManager.default.contentsOfDirectory(atPath: projects)
        else { return nil }
        return Seen(device: UInt64(bitPattern: Int64(info.st_dev)), inode: UInt64(info.st_ino), names: names)
    }
}
