import Darwin
import Foundation

/// Decodes an array element-by-element, preserving undecodable entries verbatim for write-back.
public struct PreservedList<Element: Codable>: Codable {
    public var items: [Element]
    public private(set) var unreadable: [JSONValue]

    public init(_ items: [Element] = [], unreadable: [JSONValue] = []) {
        self.items = items
        self.unreadable = unreadable
    }

    public init(from decoder: Decoder) throws {
        items = []
        unreadable = []
        for slot in try [Slot](from: decoder) {
            switch slot {
            case let .item(item): items.append(item)
            case let .raw(raw): unreadable.append(raw)
            }
        }
    }

    private enum Slot: Decodable {
        case item(Element), raw(JSONValue)

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let item = try? container.decode(Element.self) {
                self = .item(item)
            } else {
                self = try .raw(container.decode(JSONValue.self))
            }
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.unkeyedContainer()
        for item in items {
            try container.encode(item)
        }
        for raw in unreadable {
            try container.encode(raw)
        }
    }
}

/// Renames unreadable persisted files aside as `<name>.unreadable-<timestamp>` rather than overwriting them.
public enum UnreadableFile {
    @discardableResult
    public static func setAside(_ url: URL, now: Date = Date()) -> URL? {
        let stamp = Int(now.timeIntervalSince1970)
        let parent = url.deletingLastPathComponent(), name = url.lastPathComponent
        var destination = parent.appendingPathComponent("\(name).unreadable-\(stamp)")
        var attempt = 1
        while FileManager.default.fileExists(atPath: destination.path) {
            attempt += 1
            destination = parent.appendingPathComponent("\(name).unreadable-\(stamp)-\(attempt)")
        }
        return rename(url.path, destination.path) == 0 ? destination : nil
    }

    @discardableResult
    public static func setAside(_ name: String, in directory: Int32, now: Date = Date()) -> String? {
        let stamp = Int(now.timeIntervalSince1970)
        for attempt in 1 ... 100 {
            let candidate = attempt == 1 ? "\(name).unreadable-\(stamp)" : "\(name).unreadable-\(stamp)-\(attempt)"
            if renameatx_np(directory, name, directory, candidate, UInt32(RENAME_EXCL)) == 0 {
                return candidate
            }
            guard errno == EEXIST else { return nil }
        }
        return nil
    }
}
