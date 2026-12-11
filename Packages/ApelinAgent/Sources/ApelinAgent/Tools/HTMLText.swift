import Foundation

/// Extracts readable markdown-like text and `<title>` from HTML for `apelin_web_fetch`.
struct HTMLText {
    private(set) var title: String?
    private(set) var text: String

    init(_ html: String, url: URL) {
        var reader = Reader(bytes: Array(html.utf8), base: url)
        reader.run()
        title = reader.title; text = reader.output.finished
    }

    /// Reads `<meta charset="…">` or `<meta http-equiv content="…; charset=…">` from the first 4 KB.
    static func declaredCharset(_ html: [UInt8]) -> String? {
        let head = Array(html.prefix(4096)), meta = Array("<meta".utf8)
        var i = 0
        while i + meta.count < head.count {
            let start = i; i += 1
            guard zip(meta, head[start...]).allSatisfy({ $0 == $1 | 0x20 }), isSpace(head[start + meta.count]) else { continue }
            let attrs = head[start + meta.count ..< (head[start...].firstIndex(of: B.gt) ?? head.count)]
            if let charset = attribute("charset", in: attrs)?.trimmingCharacters(in: .whitespaces), !charset.isEmpty {
                return charset
            }
            if let content = attribute("content", in: attrs), let charset = WebFetch.charset(content) {
                return charset
            }
        }
        return nil
    }

    static func attribute(_ name: String, in tag: ArraySlice<UInt8>) -> String? {
        var i = tag.startIndex
        func skip(_ pred: (UInt8) -> Bool) {
            while i < tag.endIndex, pred(tag[i]) {
                i += 1
            }
        }
        while i < tag.endIndex {
            let start = i
            skip { isSpace($0) || $0 == B.slash }
            let nameStart = i
            skip { !isSpace($0) && $0 != B.eq && $0 != B.slash }
            let attr = String(decoding: tag[nameStart ..< i], as: UTF8.self).lowercased()
            skip(isSpace)
            var value: ArraySlice<UInt8> = []
            if i < tag.endIndex, tag[i] == B.eq {
                i += 1; skip(isSpace)
                if i < tag.endIndex, tag[i] == B.dq || tag[i] == B.sq {
                    let quote = tag[i], valueStart = i + 1
                    i = tag[valueStart...].firstIndex(of: quote) ?? tag.endIndex
                    value = tag[valueStart ..< i]; i = min(i + 1, tag.endIndex)
                } else {
                    let valueStart = i; skip { !isSpace($0) }; value = tag[valueStart ..< i]
                }
            }
            if attr == name {
                return decodeEntities(value)
            }
            if i == start {
                i += 1
            }
        }
        return nil
    }

    private static func decodeEntities(_ bytes: ArraySlice<UInt8>) -> String {
        var out: [UInt8] = [], i = bytes.startIndex
        while i < bytes.endIndex {
            if bytes[i] == B.amp, let (scalar, next) = HTMLEntity.decode(bytes, at: i) {
                Unicode.UTF8.encode(scalar) { out.append($0) }; i = next
            } else {
                out.append(bytes[i]); i += 1
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    static func isSpace(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x0C
    }

    static func isLetter(_ b: UInt8) -> Bool {
        b | 0x20 >= 0x61 && b | 0x20 <= 0x7A
    }

    static func isDigit(_ b: UInt8) -> Bool {
        b >= 0x30 && b <= 0x39
    }

    static func isNameByte(_ b: UInt8) -> Bool {
        isLetter(b) || isDigit(b) || b == 0x2D || b == 0x3A || b == 0x5F
    }
}

private enum B {
    static let lt: UInt8 = 0x3C, gt: UInt8 = 0x3E, slash: UInt8 = 0x2F, bang: UInt8 = 0x21, qm: UInt8 = 0x3F
    static let eq: UInt8 = 0x3D, dq: UInt8 = 0x22, sq: UInt8 = 0x27, amp: UInt8 = 0x26, sp: UInt8 = 0x20, nl: UInt8 = 0x0A
}

private struct Reader {
    let bytes: [UInt8]
    var base: URL
    var title: String?
    var output = TextWriter()
    private var hasBase = false
    private var inHead = false
    private var link: (start: Int, url: String)?

    init(bytes: [UInt8], base: URL) {
        self.bytes = bytes; self.base = base
    }

    private static let hidden: Set = ["script", "style", "noscript", "svg", "template"]
    private static let headElements: Set = ["html", "head", "title", "meta", "link", "base", "script", "style", "noscript", "template"]
    private static let blocks: Set = [
        "address", "article", "aside", "blockquote", "caption", "dd", "details", "dialog", "div", "dl", "dt",
        "fieldset", "figcaption", "figure", "footer", "form", "header", "hgroup", "hr", "main", "nav", "p",
        "section", "summary", "table", "tbody", "tfoot", "thead", "tr",
    ]
    private static let paragraphs: Set = ["blockquote", "figure", "hr", "p", "table"]
    private static let headings = ["h1": 1, "h2": 2, "h3": 3, "h4": 4, "h5": 5, "h6": 6]
    private static let commentStart = Array("<!--".utf8), commentEnd = Array("-->".utf8)
    private static let dataStart = Array("<![CDATA[".utf8), dataEnd = Array("]]>".utf8)

    mutating func run() {
        var i = 0, textStart = 0
        while i < bytes.count {
            let next = i + 1 < bytes.count ? bytes[i + 1] : 0
            guard bytes[i] == B.lt, next == B.slash || next == B.bang || next == B.qm || HTMLText.isLetter(next) else { i += 1; continue }
            if !inHead, textStart < i {
                output.write(bytes[textStart ..< i])
            }
            i = markup(at: i); textStart = i
        }
        if !inHead, textStart < bytes.count {
            output.write(bytes[textStart ..< bytes.count])
        }
        closeLink()
    }

    private mutating func markup(at start: Int) -> Int {
        let next = bytes[start + 1]
        if next == B.bang {
            if matches(Self.commentStart, at: start) {
                return after(Self.commentEnd, from: start + Self.commentStart.count)
            }
            if matches(Self.dataStart, at: start) {
                return after(Self.dataEnd, from: start + Self.dataStart.count)
            }
            return bytes[(start + 2)...].firstIndex(of: B.gt).map { $0 + 1 } ?? bytes.count
        }
        if next == B.qm {
            return bytes[(start + 2)...].firstIndex(of: B.gt).map { $0 + 1 } ?? bytes.count
        }
        let closing = next == B.slash, nameStart = closing ? start + 2 : start + 1
        var nameEnd = nameStart
        while nameEnd < bytes.count, HTMLText.isNameByte(bytes[nameEnd]) {
            nameEnd += 1
        }
        let tagEnd = endOfTag(from: nameEnd), end = min(tagEnd + 1, bytes.count)
        guard nameEnd > nameStart else { return end }
        let name = String(decoding: bytes[nameStart ..< nameEnd], as: UTF8.self).lowercased()
        if closing {
            close(name); return end
        }
        let selfClosing = tagEnd > nameEnd && tagEnd < bytes.count && bytes[tagEnd - 1] == B.slash
        return open(name, attributes: bytes[nameEnd ..< tagEnd], selfClosing: selfClosing, end: end)
    }

    private mutating func open(_ name: String, attributes: ArraySlice<UInt8>, selfClosing: Bool, end: Int) -> Int {
        if inHead, !Self.headElements.contains(name) {
            inHead = false
        }
        if Self.hidden.contains(name) || name == "title" {
            guard !selfClosing else { return end }
            let (contentEnd, after) = closingTag(name, from: end)
            if name == "title", title == nil {
                var writer = TextWriter()
                writer.write(bytes[end ..< contentEnd])
                title = writer.finished
            }
            return after
        }
        if let level = Self.headings[name] {
            output.heading(level); return end
        }
        switch name {
        case "head": inHead = true
        case "base":
            if !hasBase, let href = HTMLText.attribute("href", in: attributes),
               let url = URL(string: href.trimmingCharacters(in: .whitespacesAndNewlines), relativeTo: base)?.absoluteURL
            {
                base = url; hasBase = true
            }
        case "a":
            closeLink()
            if let href = HTMLText.attribute("href", in: attributes), let url = resolve(href) {
                link = (output.count, url)
            }
        case "br": output.lineBreak()
        case "li": output.listItem()
        case "ul", "ol": output.startList()
        case "pre": output.startPreformatted()
        case "td", "th": output.cell()
        default: if Self.blocks.contains(name) {
                output.breakLine(blank: Self.paragraphs.contains(name))
            }
        }
        return end
    }

    private mutating func close(_ name: String) {
        if Self.headings[name] != nil {
            output.endMarked(blank: true); return
        }
        switch name {
        case "head": inHead = false
        case "a": closeLink()
        case "li": output.endMarked(blank: false)
        case "ul", "ol": output.endList()
        case "pre": output.endPreformatted()
        default: if Self.blocks.contains(name) {
                output.breakLine(blank: Self.paragraphs.contains(name))
            }
        }
    }

    private mutating func closeLink() {
        guard let open = link else { return }
        link = nil; output.link(from: open.start, to: open.url)
    }

    private func resolve(_ href: String) -> String? {
        let href = href.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !href.isEmpty, !href.hasPrefix("#"),
              let url = URL(string: href, relativeTo: base)?.absoluteURL,
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        return url.absoluteString
    }

    private func matches(_ literal: [UInt8], at i: Int) -> Bool {
        i + literal.count <= bytes.count && bytes[i ..< i + literal.count].elementsEqual(literal)
    }

    private func after(_ terminator: [UInt8], from start: Int) -> Int {
        var i = start
        while i < bytes.count {
            if bytes[i] == terminator[0], matches(terminator, at: i) {
                return i + terminator.count
            }
            i += 1
        }
        return bytes.count
    }

    private func endOfTag(from start: Int) -> Int {
        var i = start
        while i < bytes.count {
            switch bytes[i] {
            case B.gt: return i
            case B.eq:
                i += 1
                while i < bytes.count, HTMLText.isSpace(bytes[i]) {
                    i += 1
                }
                if i < bytes.count, bytes[i] == B.dq || bytes[i] == B.sq {
                    i = (bytes[(i + 1)...].firstIndex(of: bytes[i]) ?? bytes.count) + 1
                }
            default: i += 1
            }
        }
        return bytes.count
    }

    private func closingTag(_ name: String, from start: Int) -> (contentEnd: Int, after: Int) {
        let name = Array(name.utf8); var i = start
        while i + 2 + name.count <= bytes.count {
            if bytes[i] == B.lt, bytes[i + 1] == B.slash, zip(name, bytes[(i + 2)...]).allSatisfy({ $0 == $1 | 0x20 }) {
                let afterName = i + 2 + name.count
                if afterName == bytes.count || !HTMLText.isNameByte(bytes[afterName]) {
                    return (i, min(endOfTag(from: afterName) + 1, bytes.count))
                }
            }
            i += 1
        }
        return (bytes.count, bytes.count)
    }
}

private struct TextWriter {
    private var bytes: [UInt8] = []
    private var pendingSpace = false
    private var preformatted = 0
    private var atPreformattedStart = false
    private var lists = 0
    private var marker: Int?

    var count: Int {
        bytes.count
    }

    private var endsWithEmptyLine: Bool {
        bytes.count >= 2 && bytes[bytes.count - 1] == B.nl && bytes[bytes.count - 2] == B.nl
    }

    var finished: String {
        var out = bytes
        if let marker {
            out.removeSubrange(marker...)
        }
        return String(decoding: out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    mutating func write(_ text: ArraySlice<UInt8>) {
        var i = text.startIndex
        while i < text.endIndex {
            let b = text[i]
            if b == B.amp, let (scalar, next) = HTMLEntity.decode(text, at: i) {
                if scalar == "\u{A0}" {
                    space(B.sp)
                } else {
                    flushSpace(); Unicode.UTF8.encode(scalar) { bytes.append($0) }
                }
                i = next
            } else if b == 0xC2, i + 1 < text.endIndex, text[i + 1] == 0xA0 {
                space(B.sp); i += 2
            } else if HTMLText.isSpace(b) {
                space(b); i += 1
            } else {
                flushSpace(); bytes.append(b); i += 1
            }
        }
    }

    private mutating func space(_ b: UInt8) {
        guard preformatted > 0 else { pendingSpace = true; return }
        if b == 0x0D {
            return
        }
        defer { atPreformattedStart = false }
        if b == B.nl, atPreformattedStart {
            return
        }
        bytes.append(b == 0x0C ? B.sp : b)
    }

    private mutating func flushSpace() {
        marker = nil; atPreformattedStart = false
        guard pendingSpace else { return }
        pendingSpace = false
        if let last = bytes.last, last != B.nl, last != B.sp {
            bytes.append(B.sp)
        }
    }

    private mutating func trimSpaces() {
        while bytes.last == B.sp {
            bytes.removeLast()
        }
    }

    private mutating func startMarker(_ text: String) {
        marker = bytes.count; bytes.append(contentsOf: text.utf8)
    }

    private mutating func dropMarker() {
        if let start = marker {
            bytes.removeSubrange(start...); marker = nil
        }
    }

    mutating func breakLine(blank: Bool = false) {
        pendingSpace = false
        guard marker == nil, !bytes.isEmpty else { return }
        if preformatted == 0 {
            trimSpaces()
        }
        if bytes.last != B.nl {
            bytes.append(B.nl)
        }
        if blank, !endsWithEmptyLine {
            bytes.append(B.nl)
        }
    }

    mutating func lineBreak() {
        if preformatted > 0 {
            bytes.append(B.nl); return
        }
        pendingSpace = false
        guard marker == nil else { return }
        trimSpaces()
        if !bytes.isEmpty, !endsWithEmptyLine {
            bytes.append(B.nl)
        }
    }

    mutating func heading(_ level: Int) {
        dropMarker(); breakLine(blank: true); startMarker(String(repeating: "#", count: level) + " ")
    }

    mutating func startList() {
        breakLine(); lists += 1
    }

    mutating func endList() {
        lists = max(0, lists - 1); endMarked(blank: false)
    }

    mutating func listItem() {
        dropMarker(); breakLine(); startMarker(String(repeating: "  ", count: max(0, lists - 1)) + "- ")
    }

    mutating func endMarked(blank: Bool) {
        dropMarker(); breakLine(blank: blank)
    }

    mutating func cell() {
        guard marker == nil else { return }
        pendingSpace = false; trimSpaces()
        if let last = bytes.last, last != B.nl {
            bytes.append(contentsOf: " | ".utf8)
        }
    }

    mutating func startPreformatted() {
        preformatted += 1
        guard preformatted == 1 else { return }
        dropMarker(); breakLine(blank: true); bytes.append(contentsOf: "```\n".utf8); atPreformattedStart = true
    }

    mutating func endPreformatted() {
        guard preformatted > 0 else { return }
        preformatted -= 1
        guard preformatted == 0 else { return }
        if bytes.last != B.nl {
            bytes.append(B.nl)
        }
        bytes.append(contentsOf: "```".utf8); breakLine(blank: true)
    }

    mutating func link(from start: Int, to url: String) {
        guard start <= bytes.count else { return }
        var labelStart = start
        while labelStart < bytes.count, bytes[labelStart] == B.sp || bytes[labelStart] == B.nl {
            labelStart += 1
        }
        var label = Array(bytes[labelStart...])
        while let last = label.last, last == B.sp || last == B.nl {
            label.removeLast()
        }
        guard !label.isEmpty else { return }
        label = label.map { $0 == B.nl ? B.sp : $0 }
        bytes.replaceSubrange(labelStart..., with: [UInt8(ascii: "[")] + label + Array("](\(url))".utf8))
    }
}

private enum HTMLEntity {
    static func decode(_ bytes: ArraySlice<UInt8>, at start: Int) -> (Unicode.Scalar, Int)? {
        var i = start + 1
        guard i < bytes.endIndex else { return nil }
        if bytes[i] == UInt8(ascii: "#") {
            i += 1
            let hex = i < bytes.endIndex && bytes[i] | 0x20 == UInt8(ascii: "x")
            if hex {
                i += 1
            }
            let digits = i
            while i < bytes.endIndex, i - digits < 8, hex ? (HTMLText.isDigit(bytes[i]) || (bytes[i] | 0x20 >= 0x61 && bytes[i] | 0x20 <= 0x66)) : HTMLText.isDigit(bytes[i]) {
                i += 1
            }
            guard i > digits, i < bytes.endIndex, bytes[i] == UInt8(ascii: ";"),
                  let value = UInt32(String(decoding: bytes[digits ..< i], as: UTF8.self), radix: hex ? 16 : 10) else { return nil }
            return ((value == 0 ? nil : Unicode.Scalar(value)) ?? "\u{FFFD}", i + 1)
        }
        let name = i
        while i < bytes.endIndex, i - name < 10, HTMLText.isLetter(bytes[i]) || HTMLText.isDigit(bytes[i]) {
            i += 1
        }
        guard i > name, i < bytes.endIndex, bytes[i] == UInt8(ascii: ";"),
              let scalar = named[String(decoding: bytes[name ..< i], as: UTF8.self)] else { return nil }
        return (scalar, i + 1)
    }

    private static let named: [String: Unicode.Scalar] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'",
        "nbsp": "\u{A0}", "ensp": "\u{2002}", "emsp": "\u{2003}", "thinsp": "\u{2009}",
        "shy": "\u{AD}", "zwnj": "\u{200C}", "zwj": "\u{200D}",
        "copy": "©", "reg": "®", "trade": "™", "hellip": "…", "mdash": "—", "ndash": "–", "minus": "−",
        "lsquo": "‘", "rsquo": "’", "sbquo": "‚", "ldquo": "“", "rdquo": "”", "bdquo": "„",
        "laquo": "«", "raquo": "»", "lsaquo": "‹", "rsaquo": "›", "middot": "·", "bull": "•",
        "times": "×", "divide": "÷", "deg": "°", "plusmn": "±", "micro": "µ", "para": "¶", "sect": "§",
        "cent": "¢", "pound": "£", "euro": "€", "yen": "¥",
        "larr": "←", "rarr": "→", "uarr": "↑", "darr": "↓", "harr": "↔", "rArr": "⇒",
        "le": "≤", "ge": "≥", "ne": "≠", "infin": "∞", "check": "✓",
    ]
}
