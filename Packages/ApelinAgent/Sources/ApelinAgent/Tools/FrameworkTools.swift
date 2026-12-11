import Foundation
import KWWKAI

/// `apelin_sdk_analyze_framework` and `apelin_sdk_read_header`: reads a registered SDK's `.tbd` stubs
/// and headers inside `sdk`. Checks both `Frameworks` and `PrivateFrameworks` (`private` sets order).
struct FrameworkTools: Sendable {
    let sdk: ScopedRoot
    static let maxHeaderBytes = 2 * 1024 * 1024, maxScannedHeaders = 2000, maxSimilarFrameworks = 20, maxListedDeclarations = 40

    func analyze(_ arguments: JSONValue) throws -> String {
        let name = try frameworkName(arguments), filter = arguments.argString("symbol_filter")
        let framework = try locate(name, privateFirst: arguments.argBool("private"))
        let stub = try TBDStub.parse(readSDKText(sdk.resolveExisting("\(framework.path)/\(name).tbd"), limit: 32 * 1024 * 1024))
        var lines = [framework.title]
        if let installName = stub.installName {
            lines.append("install name: \(installName)")
        }
        if !stub.targets.isEmpty {
            lines.append("targets: \(stub.targets.joined(separator: ", "))")
        }
        if let version = stub.currentVersion {
            lines.append("current version: \(version)")
        }
        if !stub.reexports.isEmpty {
            lines.append("re-exports: \(stub.reexports.joined(separator: ", "))")
        }
        func appendSymbols(_ label: String, _ all: [String], moreHint: String = "") {
            let matching = filter.map { f in all.filter { $0.localizedCaseInsensitiveContains(f) } } ?? all
            lines.append("\(label): \(all.count)\(filter.map { ", \(matching.count) matching '\($0)'" } ?? "")")
            lines += matching.prefix(300).map { "  \($0)" }
            if matching.count > 300 {
                lines.append("  … \(matching.count - 300) more\(moreHint)")
            }
        }
        appendSymbols("exported symbols", stub.symbols, moreHint: "; narrow with symbol_filter")
        appendSymbols("Objective-C classes", stub.objcClasses)
        let headers = headerNames(framework.path)
        lines.append("headers: \(headers.count)")
        lines += headers.prefix(200).map { "  \($0)" }
        return lines.joined(separator: "\n")
    }

    func header(_ arguments: JSONValue) throws -> String {
        let name = try frameworkName(arguments)
        let header = arguments.argString("header"), symbol = arguments.argString("symbol")
        guard header == nil || symbol == nil else { throw ToolArgumentError("pass header or symbol, not both") }
        if let symbol, !Self.isIdentifier(symbol) {
            throw ToolArgumentError("symbol must be a C or Objective-C name, like VNFaceObservation")
        }
        let framework = try locate(name, privateFirst: arguments.argBool("private"))
        if let symbol {
            let headers = headerNames(framework.path)
            let body = headers.isEmpty ? noHeaders(framework) : (
                declarations(of: symbol, in: framework, headers: headers)
                    ?? "\(symbol) is not declared in the headers of \(framework.name).framework; apelin_sdk_analyze_framework with symbol_filter shows whether its .tbd exports it"
            )
            return framework.title + "\n" + body
        }
        guard let header else {
            let headers = headerNames(framework.path)
            return framework.title + "\n" + (headers.isEmpty ? noHeaders(framework) : headers.joined(separator: "\n"))
        }
        guard !header.contains("/"), !header.contains("\0"), !header.hasPrefix(".") else {
            throw ToolArgumentError("header must be a file name")
        }
        do {
            return try framework.title + "\n" + readSDKText(sdk.resolveExisting("\(framework.path)/Headers/\(header)"), limit: Self.maxHeaderBytes)
        } catch PathPolicyError.notFound {
            let headers = headerNames(framework.path)
            guard !headers.isEmpty else { return framework.title + "\n" + noHeaders(framework) }
            let stem = header.hasSuffix(".h") ? String(header.dropLast(2)) : header
            let notHere = "\(header) is not a header of \(framework.name).framework"
            if Self.isIdentifier(stem), let found = declarations(of: stem, in: framework, headers: headers) {
                return "\(framework.title)\n\(notHere); \(found)"
            }
            return "\(framework.title)\n\(notHere); its headers are:\n" + headers.joined(separator: "\n")
        }
    }

    struct Location {
        let name: String
        let path: String
        let isPrivate: Bool
        let missedFolder: String?
        var title: String {
            "\(name).framework (\(FrameworkTools.folder(isPrivate))\(missedFolder.map { "; not in \($0)" } ?? ""))"
        }
    }

    static func folder(_ isPrivate: Bool) -> String {
        isPrivate ? "PrivateFrameworks" : "Frameworks"
    }

    static func isIdentifier(_ text: String) -> Bool {
        text.range(of: #"^[A-Za-z_][A-Za-z0-9_]{0,255}$"#, options: .regularExpression) != nil
    }

    private func locate(_ name: String, privateFirst: Bool?) throws -> Location {
        for isPrivate in privateFirst == true ? [true, false] : [false, true] {
            do {
                let real = try sdk.resolveExisting("System/Library/\(Self.folder(isPrivate))/\(name).framework")
                return Location(name: name, path: sdk.relative(real), isPrivate: isPrivate, missedFolder: privateFirst.flatMap { $0 == isPrivate ? nil : Self.folder($0) })
            } catch PathPolicyError.notFound { continue }
        }
        let similar = similarFrameworks(name)
        var message = "No framework named \(name) in Frameworks or PrivateFrameworks of this SDK; "
            + (similar.isEmpty ? "none there has a similar name" : "similar: \(similar.joined(separator: ", "))")
        if (try? sdk.resolveExisting("System/Library/PrivateFrameworks")) == nil {
            message += ". This SDK has no PrivateFrameworks folder"
        }
        throw ToolArgumentError(message)
    }

    private func similarFrameworks(_ name: String) -> [String] {
        var names: Set<String> = []
        for isPrivate in [false, true] {
            guard let folder = try? sdk.resolveExisting("System/Library/\(Self.folder(isPrivate))"),
                  let entries = try? FileManager.default.contentsOfDirectory(atPath: folder) else { continue }
            for entry in entries where entry.hasSuffix(".framework") {
                let candidate = String(entry.dropLast(".framework".count))
                if candidate.localizedCaseInsensitiveContains(name) || (candidate.count >= 3 && name.localizedCaseInsensitiveContains(candidate)) {
                    names.insert(candidate)
                }
            }
        }
        let sameName = names.filter { $0.caseInsensitiveCompare(name) == .orderedSame }
        let rest = names.subtracting(sameName).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        return Array((sameName.sorted() + rest).prefix(Self.maxSimilarFrameworks))
    }

    private func declarations(of symbol: String, in framework: Location, headers: [String]) -> String? {
        let pattern = HeaderDeclarations(symbol)
        var found: [(header: String, lines: [String])] = [], firstText = ""
        for header in headers.prefix(Self.maxScannedHeaders) {
            guard let path = try? sdk.resolveExisting("\(framework.path)/Headers/\(header)"),
                  let text = try? readSDKText(path, limit: Self.maxHeaderBytes) else { continue }
            let lines = pattern.lines(in: text)
            guard !lines.isEmpty else { continue }
            if found.isEmpty {
                firstText = text
            }
            found.append((header, lines))
        }
        guard !found.isEmpty else { return nil }
        let scanned = headers.count > Self.maxScannedHeaders ? " (the first \(Self.maxScannedHeaders) of \(headers.count) headers searched)" : ""
        func listed(_ lines: [String]) -> String {
            lines.prefix(Self.maxListedDeclarations).joined(separator: "\n")
                + (lines.count > Self.maxListedDeclarations ? "\n  … \(lines.count - Self.maxListedDeclarations) more" : "")
        }
        if found.count == 1, let only = found.first {
            return "\(symbol) is declared in \(only.header)\(scanned):\n\(listed(only.lines.map { "  \($0)" }))\n\n\(firstText)"
        }
        return "\(symbol) is declared in \(found.count) headers\(scanned); read one with header:\n"
            + listed(found.flatMap { e in e.lines.map { "  \(e.header):\($0)" } })
    }

    private func noHeaders(_ framework: Location) -> String {
        "\(framework.name).framework has no headers in this SDK; apelin_sdk_analyze_framework lists the classes and symbols its .tbd exports: declare the interface you call in a local header"
    }

    private func frameworkName(_ arguments: JSONValue) throws -> String {
        var name = try arguments.requireString("framework")
        if name.hasSuffix(".framework") {
            name = String(name.dropLast(".framework".count))
        }
        guard !name.isEmpty, !name.contains("/"), !name.contains("\0"), !name.hasPrefix(".") else {
            throw ToolArgumentError("framework must be a name like UIKit")
        }
        return name
    }

    private func headerNames(_ framework: String) -> [String] {
        guard let headers = try? sdk.resolveExisting("\(framework)/Headers"),
              let entries = try? FileManager.default.contentsOfDirectory(atPath: headers) else { return [] }
        return entries.filter { $0.hasSuffix(".h") }.sorted()
    }

    private func readSDKText(_ canonical: String, limit: Int) throws -> String {
        guard sdk.contains(canonical) else { throw PathPolicyError.outsideRoot(canonical) }
        let url = URL(fileURLWithPath: canonical)
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values.isRegularFile == true else { throw PathPolicyError.notAFile(sdk.relative(canonical)) }
        guard (values.fileSize ?? 0) <= limit else { throw ToolArgumentError("\(sdk.relative(canonical)) is too large") }
        return try String(decoding: Data(contentsOf: url), as: UTF8.self)
    }
}

/// Line-oriented matcher for C/ObjC symbol declarations in Apple SDK headers (comments stripped).
struct HeaderDeclarations {
    let symbol: String
    private let expression: NSRegularExpression?

    init(_ symbol: String) {
        self.symbol = symbol
        let forms = [
            #"@interface\s+NAME\b(?!\s*\()"#, #"@protocol\s+NAME\b(?!\s*[;,])"#,
            #"^\s*typedef\b.*[\s*,(^]NAME\s*(?:;|\)|MACRO)"#, #"^\s*\}\s*NAME\b"#,
            #"\b(?:struct|union|enum)\s+NAME\s*(?::\s*\w+\s*)?(?:\{|$)"#, #"^\s+NAME\s*(?:=|,|$|MACRO)"#,
            #"^\s*#\s*define\s+NAME\b"#, #"^\s*(?!return\b|typedef\b)(?:[A-Za-z_][\w\s*]*?[\s*])?NAME\s*\("#,
            #"^\s*\w*(?:extern|EXTERN|EXPORT|static)\b[\w\s*]*?[\s*]NAME\s*(?:;|\[|=|$|MACRO)"#,
        ]
        let pattern = forms.joined(separator: "|")
            .replacingOccurrences(of: "MACRO", with: #"\s[A-Z_][A-Z0-9_]+\s*(?:\(|;|,|$)"#)
            .replacingOccurrences(of: "NAME", with: NSRegularExpression.escapedPattern(for: symbol))
        expression = try? NSRegularExpression(pattern: pattern)
    }

    func lines(in text: String) -> [String] {
        guard let expression, text.contains(symbol) else { return [] }
        var lines: [String] = [], inComment = false
        for (index, line) in text.components(separatedBy: "\n").enumerated() {
            let code = Self.code(of: line, inComment: &inComment)
            guard code.contains(symbol), expression.firstMatch(in: code, range: NSRange(code.startIndex..., in: code)) != nil else { continue }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            lines.append("\(index + 1): \(trimmed.count > 200 ? String(trimmed.prefix(200)) + "…" : trimmed)")
        }
        return lines
    }

    static func code(of line: String, inComment: inout Bool) -> String {
        guard inComment || line.contains("/") else { return line }
        var code = "", rest = line[...]
        while !rest.isEmpty {
            if inComment {
                guard let end = rest.range(of: "*/") else { return code }
                rest = rest[end.upperBound...]; inComment = false; continue
            }
            let block = rest.range(of: "/*")
            if let slashes = rest.range(of: "//"), block.map({ slashes.lowerBound < $0.lowerBound }) ?? true {
                return code + String(rest[..<slashes.lowerBound])
            }
            guard let block else { return code + String(rest) }
            code += String(rest[..<block.lowerBound]) + " "; rest = rest[block.upperBound...]; inComment = true
        }
        return code
    }
}

/// Text-based stub (`.tbd`, v3/v4 YAML or v5 JSON) metadata and exported symbols.
struct TBDStub: Equatable {
    var installName: String?
    var currentVersion: String?
    var targets: [String] = []
    var reexports: [String] = []
    var symbols: [String] = []
    var objcClasses: [String] = []

    static func parse(_ text: String) -> TBDStub {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{"), let stub = parseJSON(trimmed) {
            return stub
        }
        return parseYAML(text)
    }

    private static func parseYAML(_ text: String) -> TBDStub {
        let exports = sections(of: text, named: ["exports:", "reexports:"])
        let targets = unique(lists("targets", in: text))
        return TBDStub(
            installName: scalar("install-name", in: text),
            currentVersion: scalar("current-version", in: text),
            targets: targets.isEmpty ? unique(lists("archs", in: text)) : targets,
            reexports: unique(lists("re-exports", in: text) + lists("reexported-libraries", in: text).filter { $0.hasPrefix("/") }),
            symbols: unique(lists("symbols", in: exports) + lists("weak-symbols", in: exports) + lists("thread-local-symbols", in: exports)),
            objcClasses: unique(lists("objc-classes", in: exports)),
        )
    }

    private static func parseJSON(_ text: String) -> TBDStub? {
        guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { return nil }
        let lib = (object["main_library"] as? [String: Any]) ?? object
        var symbols: [String] = [], classes: [String] = []
        for entry in (lib["exported_symbols"] as? [[String: Any]]) ?? [] {
            for key in ["data", "text"] {
                guard let group = entry[key] as? [String: Any] else { continue }
                symbols += ((group["global"] as? [String]) ?? []) + ((group["weak"] as? [String]) ?? [])
                classes += (group["objc_class"] as? [String]) ?? []
            }
        }
        return TBDStub(
            installName: ((lib["install_names"] as? [[String: Any]])?.first?["name"]) as? String,
            currentVersion: ((lib["current_versions"] as? [[String: Any]])?.first?["version"]) as? String,
            targets: ((lib["target_info"] as? [[String: Any]]) ?? []).compactMap { $0["target"] as? String },
            reexports: ((lib["reexported_libraries"] as? [[String: Any]]) ?? []).flatMap { ($0["names"] as? [String]) ?? [] },
            symbols: unique(symbols), objcClasses: unique(classes),
        )
    }

    private static func sections(of text: String, named names: [String]) -> String {
        var output = "", inside = false
        for line in text.components(separatedBy: "\n") {
            if !line.hasPrefix(" "), !line.hasPrefix("-"), line.contains(":") {
                inside = names.contains { line.hasPrefix($0) }
            }
            if inside {
                output += line + "\n"
            }
        }
        return output
    }

    private static func scalar(_ key: String, in text: String) -> String? {
        for line in text.components(separatedBy: "\n") {
            let stripped = line.trimmingCharacters(in: .whitespaces)
            guard stripped.hasPrefix("\(key):") else { continue }
            return unquote(stripped.dropFirst(key.count + 1).trimmingCharacters(in: .whitespaces))
        }
        return nil
    }

    private static func lists(_ key: String, in text: String) -> [String] {
        var values: [String] = [], search = text.startIndex
        while let found = text.range(of: "\(key):", range: search ..< text.endIndex) {
            if found.lowerBound > text.startIndex {
                let before = text[text.index(before: found.lowerBound)]
                guard before == " " || before == "\n" || before == "-" || before == "\t" else { search = found.upperBound; continue }
            }
            guard let open = text[found.upperBound...].firstIndex(where: { !$0.isWhitespace }), text[open] == "[",
                  let close = text[open...].firstIndex(of: "]") else { search = found.upperBound; continue }
            values += text[text.index(after: open) ..< close].split(separator: ",")
                .map { unquote($0.trimmingCharacters(in: .whitespacesAndNewlines)) }.filter { !$0.isEmpty }
            search = close
        }
        return values
    }

    private static func unquote(_ value: String) -> String {
        (value.count >= 2 && (value.first == "'" || value.first == "\"") && value.last == value.first) ? String(value.dropFirst().dropLast()) : value
    }

    private static func unique(_ values: [String]) -> [String] {
        var seen: Set<String> = []
        return values.filter { seen.insert($0).inserted }
    }
}
