// Copied from Irisin (MIT, OwnGoal Studio, see LICENSE):
// Packages/IrisinKit/Sources/IrisinAdapter/MachO/LdidEntitlements.swift.

import Foundation

/// Order-preserving XML plist and DER entitlements matching `ldid -M -S<file>`
/// (libplist keeps insertion order and raw bytes; Foundation sorts keys).
public struct LdidEntitlements: Equatable, Sendable {
    public enum Value: Equatable, Sendable {
        case boolean(Bool)
        case integer(Int64) // positive only: ldid's DER cannot encode zero or negative
        case string(String)
        case data(Data)
        case array([Value])
        case dictionary([Entry])
    }

    public struct Entry: Equatable, Sendable {
        public var key: String
        public var value: Value
    }

    public private(set) var entries: [Entry]

    public init(xml: Data) throws {
        if xml.isEmpty {
            entries = []
            return
        }
        var reader = Reader(xml)
        entries = try reader.read()
    }

    public mutating func merge(_ keys: [String]) {
        for key in keys {
            Self.set(key, .boolean(true), in: &entries)
        }
    }

    public func executableSegmentFlags(mainBinary: Bool) -> UInt64 {
        let flags: [(key: String, bit: UInt64)] = [
            ("get-task-allow", 0x10), ("run-unsigned-code", 0x10), ("com.apple.private.cs.debugger", 0x20),
            ("dynamic-codesigning", 0x40), ("com.apple.private.skip-library-validation", 0x80),
            ("com.apple.private.amfi.can-load-cdhash", 0x100), ("com.apple.private.amfi.can-execute-cdhash", 0x100),
        ]
        return flags.reduce(mainBinary ? 1 : 0) { result, flag in
            entries.first { $0.key.utf8.elementsEqual(flag.key.utf8) }?.value == .boolean(true) ? result | flag.bit : result
        }
    }

    /// Writes libplist-ordered XML, verifying every byte except key order against Foundation.
    public func xml() throws -> Data {
        let foundation = try? PropertyListSerialization.data(fromPropertyList: Self.foundation(.dictionary(entries)), format: .xml, options: 0)
        guard Self.document(.dictionary(entries), sorted: true) == foundation else { throw CodeSignFailure.unsupportedEntitlements }
        return Self.document(.dictionary(entries), sorted: false)
    }

    public var der: Data {
        Data(Self.der(.dictionary(entries)))
    }

    private static func set(_ key: String, _ value: Value, in entries: inout [Entry]) {
        // libplist compares raw UTF-8 bytes rather than Unicode-canonical String equality.
        if let index = entries.firstIndex(where: { $0.key.utf8.elementsEqual(key.utf8) }) {
            entries[index].value = value
        } else {
            entries.append(Entry(key: key, value: value))
        }
    }

    private static func document(_ value: Value, sorted: Bool) -> Data {
        var out = Array("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n<plist version=\"1.0\">\n".utf8)
        write(value, depth: 0, sorted: sorted, into: &out)
        out += "</plist>\n".utf8
        return Data(out)
    }

    private static func foundation(_ value: Value) -> Any {
        switch value {
        case let .boolean(v): NSNumber(value: v)
        case let .integer(v): NSNumber(value: v)
        case let .string(v): NSString(string: v)
        case let .data(v): NSData(data: v)
        case let .array(v): NSArray(array: v.map(foundation))
        case let .dictionary(e): NSDictionary(objects: e.map { foundation($0.value) }, forKeys: e.map { NSString(string: $0.key) })
        }
    }

    private static func write(_ value: Value, depth: Int, sorted: Bool, into out: inout [UInt8]) {
        let indent = [UInt8](repeating: 0x09, count: depth)
        out += indent
        func text(_ tag: String, _ content: String) {
            out += "<\(tag)>".utf8
            for byte in content.utf8 {
                switch byte {
                case UInt8(ascii: "<"): out += "&lt;".utf8
                case UInt8(ascii: ">"): out += "&gt;".utf8
                case UInt8(ascii: "&"): out += "&amp;".utf8
                default: out.append(byte)
                }
            }
            out += "</\(tag)>\n".utf8
        }
        switch value {
        case let .boolean(v): out += (v ? "<true/>\n" : "<false/>\n").utf8
        case let .integer(v): out += "<integer>\(v)</integer>\n".utf8
        case let .string(v): text("string", v)
        case let .data(v):
            out += "<data>\n".utf8
            let lineIndent = [UInt8](repeating: 0x09, count: min(depth, 8))
            let perLine = (76 - lineIndent.count * 8) / 4 * 3
            for start in stride(from: 0, to: v.count, by: perLine) {
                out += lineIndent + Data(v.dropFirst(start).prefix(perLine)).base64EncodedString().utf8 + [0x0A]
            }
            out += indent + "</data>\n".utf8
        case let .array(values):
            guard !values.isEmpty else { out += "<array/>\n".utf8; return }
            out += "<array>\n".utf8
            for item in values {
                write(item, depth: depth + 1, sorted: sorted, into: &out)
            }
            out += indent + "</array>\n".utf8
        case let .dictionary(entries):
            guard !entries.isEmpty else { out += "<dict/>\n".utf8; return }
            out += "<dict>\n".utf8
            for entry in sorted ? entries.sorted(by: { $0.key.utf16.lexicographicallyPrecedes($1.key.utf16) }) : entries {
                out += indent + [0x09]
                text("key", entry.key)
                write(entry.value, depth: depth + 1, sorted: sorted, into: &out)
            }
            out += indent + "</dict>\n".utf8
        }
    }

    private static func der(_ value: Value) -> [UInt8] {
        switch value {
        case let .boolean(v): [0x01, 0x01, v ? 1 : 0]
        case let .integer(v): tagged(0x02, bigEndian(UInt64(v)))
        case let .string(v): tagged(0x0C, Array(v.utf8))
        case let .data(v): tagged(0x04, Array(v))
        case let .array(v): tagged(0x30, v.flatMap(der))
        case let .dictionary(e):
            tagged(0x31, e.map { tagged(0x30, tagged(0x0C, Array($0.key.utf8)) + der($0.value)) }.sorted { $0.lexicographicallyPrecedes($1) }.flatMap(\.self))
        }
    }

    private static func tagged(_ tag: UInt8, _ content: [UInt8]) -> [UInt8] {
        guard content.count >= 0x80 else { return [tag, UInt8(content.count)] + content }
        let length = bigEndian(UInt64(content.count))
        return [tag, 0x80 | UInt8(length.count)] + length + content
    }

    private static func bigEndian(_ value: UInt64) -> [UInt8] {
        Array(withUnsafeBytes(of: value.bigEndian, Array.init).drop { $0 == 0 })
    }
}

private extension LdidEntitlements {
    struct Reader {
        private struct Frame {
            let isDictionary: Bool
            var key: String?
            var entries: [LdidEntitlements.Entry] = []
            var index: [[UInt8]: Int] = [:]
            var values: [LdidEntitlements.Value] = []

            mutating func set(_ key: String, _ value: LdidEntitlements.Value) {
                if let at = index[Array(key.utf8)] {
                    entries[at].value = value
                } else {
                    index[Array(key.utf8)] = entries.count
                    entries.append(LdidEntitlements.Entry(key: key, value: value))
                }
            }
        }

        private static let depth = 64
        private static let bad = CodeSignFailure.unsupportedEntitlements
        private let bytes: [UInt8]
        private var at = 0
        private var stack: [Frame] = []
        private var root: [LdidEntitlements.Entry]?

        init(_ data: Data) {
            bytes = Array(data)
        }

        mutating func read() throws -> [LdidEntitlements.Entry] {
            let entries = try document()
            // libplist turns a lone CF$UID dict into a UID, which ldid refuses.
            if entries.count == 1, entries[0].key.utf8.elementsEqual("CF$UID".utf8), case .integer = entries[0].value {
                throw Self.bad
            }
            return entries
        }

        private mutating func document() throws -> [LdidEntitlements.Entry] {
            var inPlist = false
            while true {
                skipSpace()
                guard at < bytes.count else { break }
                try expect("<")
                if try skipMarkup() {
                    continue
                }
                let (name, empty) = try tag()
                switch name {
                case "plist":
                    guard !empty, !inPlist, stack.isEmpty, root == nil else { throw Self.bad }
                    inPlist = true
                case "/plist":
                    guard !empty, inPlist, root != nil else { throw Self.bad }
                    inPlist = false
                case _ where root != nil:
                    throw Self.bad
                case "dict", "array":
                    if empty {
                        try add(name == "dict" ? .dictionary([]) : .array([]))
                    } else {
                        try open(dictionary: name == "dict")
                    }
                case "/dict", "/array":
                    guard !empty, let frame = stack.popLast(), frame.isDictionary == (name == "/dict"), frame.key == nil else { throw Self.bad }
                    guard !stack.isEmpty else { return frame.entries }
                    try add(frame.isDictionary ? .dictionary(frame.entries) : .array(frame.values))
                case "key":
                    guard !empty, let top = stack.indices.last, stack[top].isDictionary, stack[top].key == nil else { throw Self.bad }
                    stack[top].key = try Self.string(text(closing: name, skippingSpace: false))
                case "string":
                    try add(.string(empty ? "" : Self.string(text(closing: name, skippingSpace: false))))
                case "integer":
                    guard !empty else { throw Self.bad }
                    let raw = try text(closing: name, skippingSpace: true)
                    let digits = raw.prefix { (0x30 ... 0x39).contains($0) }
                    guard digits.first.map({ $0 != 0x30 }) == true, raw.dropFirst(digits.count).allSatisfy(Self.isSpace),
                          let value = Int64(String(decoding: digits, as: UTF8.self))
                    else { throw Self.bad }
                    try add(.integer(value))
                case "data":
                    let encoded = try empty ? "" : String(decoding: text(closing: name, skippingSpace: true).filter { !Self.isSpace($0) }, as: UTF8.self)
                    guard let value = Data(base64Encoded: encoded), value.base64EncodedString() == encoded else { throw Self.bad }
                    try add(.data(value))
                case "true", "false":
                    guard try empty || text(closing: name, skippingSpace: true).isEmpty else { throw Self.bad }
                    try add(.boolean(name == "true"))
                default:
                    throw Self.bad
                }
            }
            guard stack.isEmpty, !inPlist, let root else { throw Self.bad }
            return root
        }

        private mutating func open(dictionary: Bool) throws {
            guard stack.count < Self.depth, stack.last.map({ !$0.isDictionary || $0.key != nil }) ?? dictionary else { throw Self.bad }
            stack.append(Frame(isDictionary: dictionary))
        }

        private mutating func add(_ value: LdidEntitlements.Value) throws {
            guard let top = stack.indices.last else {
                guard value == .dictionary([]) else { throw Self.bad }
                root = []
                return
            }
            if stack[top].isDictionary {
                guard let key = stack[top].key else { throw Self.bad }
                stack[top].key = nil
                stack[top].set(key, value)
            } else {
                stack[top].values.append(value)
            }
        }

        private mutating func tag() throws -> (name: String, empty: Bool) {
            let start = at
            while at < bytes.count, !" \t\r\n<>".utf8.contains(bytes[at]) {
                at += 1
            }
            var name = bytes[start ..< at]
            if at < bytes.count, bytes[at] != UInt8(ascii: ">") {
                guard name.elementsEqual("plist".utf8) else { throw Self.bad }
                while at < bytes.count, bytes[at] != UInt8(ascii: "<"), bytes[at] != UInt8(ascii: ">") {
                    if bytes[at] == UInt8(ascii: "\"") {
                        at = try closingQuote()
                    }
                    at += 1
                }
            }
            try expect(">")
            let empty = bytes[at - 2] == UInt8(ascii: "/")
            if empty, name.last == UInt8(ascii: "/") {
                name = name.dropLast()
            }
            return (String(decoding: name, as: UTF8.self), empty)
        }

        private mutating func text(closing name: String, skippingSpace: Bool) throws -> ArraySlice<UInt8> {
            if skippingSpace {
                skipSpace()
            }
            guard let end = bytes[at...].firstIndex(of: UInt8(ascii: "<")) else { throw Self.bad }
            let raw = bytes[at ..< end]
            at = end + 1
            try expect("/" + name)
            skipSpace()
            try expect(">")
            return raw
        }

        private mutating func skipMarkup() throws -> Bool {
            if bytes[at...].starts(with: "?".utf8) {
                try skip(past: "?>", quotes: true)
            } else if bytes[at...].starts(with: "!--".utf8) {
                at += 3
                try skip(past: "-->", quotes: false)
            } else if bytes[at...].starts(with: "!DOCTYPE".utf8) {
                at += 8
                while true {
                    guard at < bytes.count, bytes[at] != UInt8(ascii: "[") else { throw Self.bad }
                    if bytes[at] == UInt8(ascii: "\"") {
                        at = try closingQuote()
                    } else if bytes[at] == UInt8(ascii: ">") {
                        at += 1; break
                    }
                    at += 1
                }
            } else if bytes[at...].starts(with: "!".utf8) {
                throw Self.bad
            } else {
                return false
            }
            return true
        }

        private mutating func skip(past terminator: String, quotes: Bool) throws {
            while at < bytes.count {
                if bytes[at...].starts(with: terminator.utf8) {
                    at += terminator.utf8.count; return
                }
                if quotes, bytes[at] == UInt8(ascii: "\"") {
                    at = try closingQuote()
                }
                at += 1
            }
            throw Self.bad
        }

        private func closingQuote() throws -> Int {
            guard let close = bytes[(at + 1)...].firstIndex(of: UInt8(ascii: "\"")) else { throw Self.bad }
            return close
        }

        private mutating func expect(_ literal: String) throws {
            guard bytes[at...].starts(with: literal.utf8) else { throw Self.bad }
            at += literal.utf8.count
        }

        private mutating func skipSpace() {
            while at < bytes.count, Self.isSpace(bytes[at]) {
                at += 1
            }
        }

        private static func isSpace(_ byte: UInt8) -> Bool {
            [0x20, 0x09, 0x0A, 0x0D].contains(byte)
        }

        private static func string(_ text: ArraySlice<UInt8>) throws -> String {
            var out: [UInt8] = []
            var at = text.startIndex
            while at < text.endIndex {
                guard text[at] == UInt8(ascii: "&") else { out.append(text[at]); at += 1; continue }
                guard let end = text[at...].firstIndex(of: UInt8(ascii: ";")) else { throw Self.bad }
                let name = text[(at + 1) ..< end]
                switch String(decoding: name, as: UTF8.self) {
                case "amp": out.append(UInt8(ascii: "&"))
                case "lt": out.append(UInt8(ascii: "<"))
                case "gt": out.append(UInt8(ascii: ">"))
                case "quot": out.append(UInt8(ascii: "\""))
                case "apos": out.append(UInt8(ascii: "'"))
                default:
                    let hex = name.dropFirst().first.map { $0 | 0x20 == UInt8(ascii: "x") } == true
                    let digits = name.dropFirst(hex ? 2 : 1)
                    guard name.first == UInt8(ascii: "#"), name.count <= 8, !digits.isEmpty,
                          digits.allSatisfy({ (0x30 ... 0x39).contains($0) || hex && (0x61 ... 0x66).contains($0 | 0x20) }),
                          let value = UInt32(String(decoding: digits, as: UTF8.self), radix: hex ? 16 : 10), value != 0,
                          let scalar = Unicode.Scalar(value)
                    else { throw Self.bad }
                    out += Array(String(scalar).utf8)
                }
                at = end + 1
            }
            let decoded = String(decoding: out, as: UTF8.self)
            guard !out.contains(0), decoded.utf8.elementsEqual(out) else { throw Self.bad }
            return decoded
        }
    }
}
