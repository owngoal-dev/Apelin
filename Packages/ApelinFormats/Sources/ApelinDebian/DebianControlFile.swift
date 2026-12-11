// DebianControl copied from Irisin (MIT, OwnGoal Studio):
// Packages/IrisinKit/Sources/IrisinProtocol/Debian/DebianControl.swift.

import Foundation

/// RFC822-style Debian control paragraphs; rejects malformed or duplicate fields.
public enum DebianControl {
    public static func fieldNames(_ paragraph: String) -> [String] {
        paragraph.utf8.split(separator: 0x0A).compactMap { line in
            guard let first = line.first, first != 0x20, first != 0x09, first != UInt8(ascii: "#"),
                  let separator = line.firstIndex(of: UInt8(ascii: ":"))
            else { return nil }
            return String(decoding: line[..<separator], as: UTF8.self)
        }
    }

    public static func parse(_ paragraph: String, preservingLinesFor: Set<String> = []) throws -> [String: String] {
        var fields: [String: String] = [:]
        var previous: String?
        // Split on LF and strip trailing CR so CRLF cannot smuggle an extra line.
        let lines = paragraph.utf8.split(separator: 0x0A, omittingEmptySubsequences: false).map {
            String(decoding: $0.last == 0x0D ? $0.dropLast() : $0, as: UTF8.self)
        }
        for line in lines {
            if line.isEmpty || line.utf8.first == UInt8(ascii: "#") {
                continue
            }
            guard !line.utf8.contains(0) else { throw CocoaError(.fileReadCorruptFile) }
            if line.utf8.first == 0x20 || line.utf8.first == 0x09 {
                guard let previous else { throw CocoaError(.fileReadCorruptFile) }
                let preserve = preservingLinesFor.contains(previous)
                let continuation = preserve
                    ? String(decoding: line.utf8.dropFirst(), as: UTF8.self)
                    : line.trimmingCharacters(in: .whitespaces)
                fields[previous, default: ""] += (preserve ? "\n" : " ") + continuation
                continue
            }
            guard let separator = line.utf8.firstIndex(of: UInt8(ascii: ":")) else { throw CocoaError(.fileReadCorruptFile) }
            let key = String(decoding: line.utf8[..<separator], as: UTF8.self).lowercased()
            guard !key.isEmpty, key.utf8.allSatisfy({ (33 ... 126).contains($0) && $0 != 58 }), fields[key] == nil else {
                throw CocoaError(.fileReadCorruptFile)
            }
            fields[key] = String(decoding: line.utf8[line.utf8.index(after: separator)...], as: UTF8.self).trimmingCharacters(in: .whitespaces)
            previous = key
        }
        guard !fields.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        return fields
    }
}

public struct DebianControlFile: Sendable, Hashable {
    public struct Field: Sendable, Hashable {
        public var name, value: String
    }

    public private(set) var fields: [Field] = []

    public init(package: String, version: String, architecture: String, description: String) {
        self["Package"] = package
        self["Version"] = version
        self["Architecture"] = architecture
        self["Description"] = description
    }

    public init(parsing text: String) throws {
        let names = DebianControl.fieldNames(text)
        let parsed = try DebianControl.parse(text, preservingLinesFor: Set(names.map { $0.lowercased() }))
        for name in names {
            guard let value = parsed[name.lowercased()] else { continue }
            let lines = value.split(separator: "\n", omittingEmptySubsequences: false).enumerated().map {
                $0 > 0 && $1 == "." ? "" : String($1)
            }
            fields.append(Field(name: name, value: lines.joined(separator: "\n")))
        }
    }

    public subscript(name: String) -> String? {
        get { fields.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value }
        set {
            let index = fields.firstIndex { $0.name.caseInsensitiveCompare(name) == .orderedSame }
            switch (index, newValue) {
            case let (index?, value?): fields[index].value = value
            case let (index?, nil): fields.remove(at: index)
            case let (nil, value?): fields.append(Field(name: name, value: value))
            case (nil, nil): break
            }
        }
    }

    public var package: String? {
        self["Package"]
    }

    public var version: String? {
        self["Version"]
    }

    public var architecture: String? {
        self["Architecture"]
    }

    public func rendered() throws -> String {
        guard let package, package.utf8.count >= 2,
              package.utf8.allSatisfy({ (0x61 ... 0x7A).contains($0) || (0x30 ... 0x39).contains($0) || $0 == 0x2B || $0 == 0x2E || $0 == 0x2D }),
              let first = package.utf8.first, (0x61 ... 0x7A).contains(first) || (0x30 ... 0x39).contains(first)
        else { throw PackageFormatError.invalidControl("Package must match [a-z0-9][a-z0-9+.-]+") }
        guard let version, DebianVersion.isValid(version), version == version.trimmingCharacters(in: .whitespaces) else {
            throw PackageFormatError.invalidControl("Version is not a Debian version")
        }
        guard let architecture, !architecture.isEmpty, !architecture.contains(where: \.isWhitespace) else {
            throw PackageFormatError.invalidControl("Architecture is missing")
        }
        guard let description = self["Description"],
              !description.prefix(while: { $0 != "\n" }).trimmingCharacters(in: .whitespaces).isEmpty
        else { throw PackageFormatError.invalidControl("Description needs a synopsis") }

        var seen = Set<String>()
        var text = ""
        for field in fields {
            guard !field.name.isEmpty, field.name.utf8.first != UInt8(ascii: "#"), field.name.utf8.first != UInt8(ascii: "-"),
                  field.name.utf8.allSatisfy({ (33 ... 126).contains($0) && $0 != 58 }),
                  seen.insert(field.name.lowercased()).inserted
            else { throw PackageFormatError.invalidControl("field name \(field.name.debugDescription)") }
            guard !field.value.utf8.contains(0), !field.value.utf8.contains(0x0D) else {
                throw PackageFormatError.invalidControl("\(field.name) holds a NUL or carriage return")
            }
            let lines = field.value.split(separator: "\n", omittingEmptySubsequences: false)
            let head = lines[0].trimmingCharacters(in: .whitespaces)
            guard lines.count > 1 || !head.isEmpty else { throw PackageFormatError.invalidControl("\(field.name) is empty") }
            text += head.isEmpty ? "\(field.name):\n" : "\(field.name): \(head)\n"
            for line in lines.dropFirst() {
                text += line.trimmingCharacters(in: .whitespaces).isEmpty ? " .\n" : " \(line)\n"
            }
        }
        return text
    }
}
