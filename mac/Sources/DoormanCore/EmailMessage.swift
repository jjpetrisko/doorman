import Foundation

/// A message read from Apple Mail's local store, reduced to what an agent needs: headers, the
/// best plain-text body, and attachment names.
///
/// Strangers write these bytes, so everything is parsed by hand, bounds-checked, and capped
/// (nesting depth, part count, decoded size). HTML is converted to text without a web engine,
/// so nothing remote is ever fetched.
public struct EmailMessage: Sendable, Equatable {
    public var headers: [String: String]
    public var text: String
    public var attachmentNames: [String]
    public var textWasTruncated: Bool
    /// Whether another email is attached inside this one, whose text `text` may not show.
    public var containsEmail = false
    /// Every inline text part, including HTML both as text and as raw markup (links hide in
    /// `href`s) and embedded emails', where `text` shows only the best one: everything a forward
    /// could carry, so everything the check before forwarding must see.
    public var allText = ""
    /// Decoding ran out of bytes, independently of the shorter preview limit.
    public var allTextWasTruncated = false
    /// False when the walk stopped at a structure limit, leaving parts unread.
    public var readEveryPart = true
    /// Whether a part that isn't text has no filename, such as an inline image: it would travel
    /// with a forward without appearing in `attachmentNames`.
    public var hasUnnamedParts = false

    /// An `.emlx` or `.partial.emlx` file: a byte-count line, that many bytes of RFC 5322
    /// message, then a plist trailer that is ignored.
    public static func parse(emlx data: Data, maxTextLength: Int = 20_000) -> EmailMessage? {
        rfc822(emlx: data).flatMap { parse($0, maxTextLength: maxTextLength) }
    }

    public static func parse(rfc822 data: Data, maxTextLength: Int = 20_000) -> EmailMessage? {
        parse([UInt8](data)[...], maxTextLength: maxTextLength)
    }

    private static func rfc822(emlx data: Data) -> Bytes? {
        let bytes = [UInt8](data)
        guard let newline = bytes.prefix(32).firstIndex(of: .lf) else { return nil }
        let digits = String(decoding: bytes[..<newline], as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard digits.allSatisfy({ $0.isASCII && $0.isNumber }), let count = Int(digits),
            count <= bytes.count - newline - 1
        else { return nil }
        return bytes[(newline + 1)..<(newline + 1 + count)]
    }

    static func messageID(emlx data: Data) -> String? {
        guard let bytes = rfc822(emlx: data) else { return nil }
        let ids = Entity(bytes).headers.filter { $0.name == "message-id" }
        guard ids.count == 1 else { return nil }
        return String(decoding: ids[0].value, as: UTF8.self).trimmingCharacters(in: .whitespaces)
    }

    private static func parse(_ bytes: Bytes, maxTextLength: Int) -> EmailMessage? {
        let entity = Entity(bytes)
        guard !entity.headers.isEmpty else { return nil }
        var headers: [String: String] = [:]
        for (name, value) in entity.headers where headers[name] == nil {
            headers[name] = decodeEncodedWords(value).trimmingCharacters(in: .whitespaces)
        }
        var walker = Walker()
        var bodies = Bodies()
        walker.collect(entity, depth: 0, into: &bodies)

        var text = bodies.text
        var truncated = walker.budgetExceeded
        let limit = max(0, maxTextLength)
        if text.count > limit {
            text = String(text.prefix(limit))
            truncated = true
        }
        return EmailMessage(
            headers: headers, text: text, attachmentNames: walker.attachments,
            textWasTruncated: truncated, containsEmail: walker.containsEmail, allText: bodies.allText,
            allTextWasTruncated: walker.budgetExceeded, readEveryPart: !walker.stoppedEarly,
            hasUnnamedParts: walker.hasUnnamedParts)
    }
}

public struct EmailAttachment: Sendable, Equatable {
    /// The decoded filename, as listed in `EmailMessage.attachmentNames`.
    public var name: String
    /// Lowercased `type/subtype` from `Content-Type`, `application/octet-stream` if absent.
    public var mimeType: String
    /// The transfer-decoded bytes.
    public var data: Data
}

extension EmailMessage {
    /// The index-th attachment (0-based, same order as `attachmentNames`) decoded, or nil if
    /// missing, beyond limits, or its body isn't present (partial downloads omit attachment
    /// bodies; an empty or absent body returns nil, not empty data).
    public static func attachment(emlx data: Data, index: Int, maxBytes: Int = 10 * 1024 * 1024)
        -> EmailAttachment?
    {
        guard let message = rfc822(emlx: data) else { return nil }
        var walker = Walker(target: index)
        var bodies = Bodies()
        walker.collect(Entity(message), depth: 0, into: &bodies)
        guard !walker.stoppedEarly, let (name, entity) = walker.found else { return nil }
        let bytes = entity.decodedBody(limit: min(max(0, maxBytes), .max - 1) + 1)
        guard !bytes.isEmpty, bytes.count <= maxBytes else { return nil }
        return EmailAttachment(
            name: name, mimeType: entity.declaredType ?? "application/octet-stream", data: Data(bytes))
    }
}

private typealias Bytes = ArraySlice<UInt8>

private enum Limits {
    static let depth = 10
    static let parts = 200
    static let decodedBytes = 4 << 20
}

private extension UInt8 {
    static let tab: UInt8 = 0x09, lf: UInt8 = 0x0A, cr: UInt8 = 0x0D, space: UInt8 = 0x20
    static let quote: UInt8 = 0x22, ampersand: UInt8 = 0x26, dash: UInt8 = 0x2D
    static let colon: UInt8 = 0x3A, semicolon: UInt8 = 0x3B, lessThan: UInt8 = 0x3C
    static let equals: UInt8 = 0x3D, greaterThan: UInt8 = 0x3E, question: UInt8 = 0x3F

    var isBlank: Bool { self == .space || self == .tab }
    var isWhitespace: Bool { isBlank || self == .lf || self == .cr || self == 0x0C }
    var isLetter: Bool { (0x41...0x5A).contains(self) || (0x61...0x7A).contains(self) }
    var isAlphanumeric: Bool { isLetter || (0x30...0x39).contains(self) }
    var lowercased: UInt8 { (0x41...0x5A).contains(self) ? self | 0x20 : self }

    var hexValue: UInt8? {
        switch self {
        case 0x30...0x39: self - 0x30
        case 0x41...0x46: self - 0x37
        case 0x61...0x66: self - 0x57
        default: nil
        }
    }
}

/// The next line starting at `start`: its content without the line break, and where the
/// following line begins.
private func line(in bytes: Bytes, from start: Int) -> (content: Bytes, next: Int) {
    let newline = bytes[start...].firstIndex(of: .lf) ?? bytes.endIndex
    var end = newline
    if end > start, bytes[end - 1] == .cr { end -= 1 }
    return (bytes[start..<end], min(newline + 1, bytes.endIndex))
}

// MARK: - MIME structure

private struct Entity {
    /// Lowercased names with raw, unfolded values, in order.
    let headers: [(name: String, value: [UInt8])]
    let body: Bytes
    let contentType: HeaderValue
    /// The `Content-Type` value as sent, if it names a type.
    let declaredType: String?
    let disposition: HeaderValue
    let transferEncoding: String

    init(_ bytes: Bytes) {
        let (headers, body) = Self.split(bytes)
        func field(_ name: String) -> HeaderValue {
            HeaderValue(decodeText(headers.first { $0.name == name }?.value ?? []))
        }
        let type = field("content-type")
        self.headers = headers
        self.body = body
        declaredType = type.value.contains("/") ? type.value : nil
        contentType = declaredType == nil ? HeaderValue("text/plain") : type
        disposition = field("content-disposition")
        transferEncoding = field("content-transfer-encoding").value
    }

    var filename: String? {
        let raw = disposition.params["filename"] ?? contentType.params["name"]
        let name = raw.map { decodeEncodedWords(Array($0.utf8)) }?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return name?.isEmpty == false ? name : nil
    }

    /// The body with its transfer encoding undone, stopping once `limit` bytes are out.
    func decodedBody(limit: Int) -> [UInt8] {
        switch transferEncoding {
        case "base64": decodeBase64(body, limit: limit)
        case "quoted-printable": decodeQuotedPrintable(body, limit: limit)
        default: Array(body.prefix(limit))
        }
    }

    private static func split(_ bytes: Bytes) -> ([(name: String, value: [UInt8])], Bytes) {
        var headers: [(name: String, value: [UInt8])] = []
        var index = bytes.startIndex
        while index < bytes.endIndex {
            let (content, next) = line(in: bytes, from: index)
            if content.isEmpty { return (headers, bytes[next...]) }
            if content.first?.isBlank == true, !headers.isEmpty {
                headers[headers.count - 1].value += content
            } else if let colon = content.firstIndex(of: .colon),
                let name = headerName(content[..<colon])
            {
                headers.append((name, Array(content[(colon + 1)...])))
            } else {
                // A line that is not a header: the blank separator line is missing.
                return (headers, bytes[index...])
            }
            index = next
        }
        return (headers, bytes[bytes.endIndex...])
    }

    private static func headerName(_ bytes: Bytes) -> String? {
        let name = bytes.reversed().drop(while: \.isBlank).reversed()
        guard !name.isEmpty, name.allSatisfy({ (0x21...0x7E).contains($0) }) else { return nil }
        return String(decoding: name.map(\.lowercased), as: UTF8.self)
    }
}

/// A structured header such as `Content-Type`: a lowercased value plus parameters, with
/// quoted strings and RFC 2231 extended and continued parameters resolved.
private struct HeaderValue {
    let value: String
    private(set) var params: [String: String] = [:]

    init(_ raw: String) {
        var segments = [""]
        var quoted = false, escaped = false
        for character in raw {
            if escaped {
                escaped = false
            } else if quoted, character == "\\" {
                escaped = true
            } else if character == "\"" {
                quoted.toggle()
            } else if character == ";", !quoted {
                segments.append("")
                continue
            }
            segments[segments.count - 1].append(character)
        }
        value = segments[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        var extended: [String: [(index: Int, encoded: Bool, value: String)]] = [:]
        for segment in segments.dropFirst() {
            guard let equals = segment.firstIndex(of: "=") else { continue }
            let name = segment[..<equals].trimmingCharacters(in: .whitespaces).lowercased()
            let value = Self.unquote(segment[segment.index(after: equals)...])
            guard let star = name.firstIndex(of: "*") else {
                if params[name] == nil { params[name] = value }
                continue
            }
            let encoded = name.hasSuffix("*")
            var suffix = name[name.index(after: star)...]
            if encoded { suffix = suffix.dropLast() }
            guard let index = suffix.isEmpty ? 0 : Int(suffix) else { continue }
            extended[String(name[..<star]), default: []].append((index, encoded, value))
        }
        for (name, sections) in extended {
            params[name] = Self.joinExtended(sections.sorted { $0.index < $1.index })
        }
    }

    private static func unquote(_ raw: Substring) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("\"") else { return trimmed }
        var result = "", escaped = false
        for character in trimmed.dropFirst() {
            if escaped {
                escaped = false
            } else if character == "\\" {
                escaped = true
                continue
            } else if character == "\"" {
                break
            }
            result.append(character)
        }
        return result
    }

    /// RFC 2231: `name*0*=charset'lang'%XX..; name*1=...`; only encoded sections are
    /// percent-decoded, and only the first carries the charset.
    private static func joinExtended(_ sections: [(index: Int, encoded: Bool, value: String)])
        -> String
    {
        var bytes: [UInt8] = []
        var charset: String?
        for (offset, section) in sections.enumerated() {
            guard section.encoded else {
                bytes += section.value.utf8
                continue
            }
            var value = section.value[...]
            if offset == 0 {
                let parts = value.split(separator: "'", maxSplits: 2, omittingEmptySubsequences: false)
                if parts.count == 3 {
                    charset = String(parts[0])
                    value = parts[2]
                }
            }
            bytes += percentDecode(Array(value.utf8))
        }
        return decodeText(bytes, charset: charset)
    }

    private static func percentDecode(_ bytes: [UInt8]) -> [UInt8] {
        var result: [UInt8] = []
        var index = 0
        while index < bytes.count {
            if bytes[index] == 0x25, index + 2 < bytes.count,
                let high = bytes[index + 1].hexValue, let low = bytes[index + 2].hexValue
            {
                result.append(high << 4 | low)
                index += 3
            } else {
                result.append(bytes[index])
                index += 1
            }
        }
        return result
    }
}

/// Body parts in the boundary-delimited `body`; an unterminated last part (a truncated or
/// partial message) runs to the end.
private func multipartParts(_ body: Bytes, boundary: [UInt8], limit: Int) -> (parts: [Bytes], complete: Bool) {
    let delimiter = [.dash, .dash] + boundary
    var parts: [Bytes] = []
    var partStart: Int?
    var index = body.startIndex
    while index < body.endIndex, parts.count < limit {
        let (content, next) = line(in: body, from: index)
        if content.starts(with: delimiter) {
            var rest = content.dropFirst(delimiter.count)
            let closing = rest.starts(with: [.dash, .dash])
            if closing { rest = rest.dropFirst(2) }
            if rest.allSatisfy(\.isBlank) {
                if let start = partStart {
                    // The line break before a delimiter belongs to the delimiter.
                    var end = index
                    if end > start, body[end - 1] == .lf { end -= 1 }
                    if end > start, body[end - 1] == .cr { end -= 1 }
                    parts.append(body[start..<end])
                }
                if closing { return (parts, !parts.isEmpty) }
                partStart = next
            }
        }
        index = next
    }
    if let start = partStart, parts.count < limit { parts.append(body[start...]) }
    return (parts, false)
}

private struct Bodies {
    var plain: [String] = []
    var html: [String] = []
    var embedded: [String] = []
    var embeddedAll: [String] = []
    var otherText: [String] = []

    var text: String {
        joined(plain) ?? joined(html.map(HTMLText.convert)) ?? joined(embedded) ?? ""
    }

    var allText: String {
        joined(plain + html.map(HTMLText.convert) + html + otherText + embeddedAll) ?? ""
    }

    private func joined(_ texts: [String]) -> String? {
        let parts = texts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
    }
}

private struct Walker {
    private(set) var attachments: [String] = []
    private(set) var budgetExceeded = false
    private(set) var containsEmail = false
    private(set) var stoppedEarly = false
    private(set) var hasUnnamedParts = false
    /// The `target`-th attachment, where the walk stops; nil if not reached or if a decode
    /// that held it was cut at the budget.
    private(set) var found: (name: String, entity: Entity)?
    private let target: Int?
    private var partsLeft = Limits.parts
    private var budget = Limits.decodedBytes

    init(target: Int? = nil) {
        self.target = target
    }

    private var targetReached: Bool { target.map { attachments.count > $0 } ?? false }

    mutating func collect(_ entity: Entity, depth: Int, intact: Bool = true, into bodies: inout Bodies) {
        guard !targetReached else { return }
        guard depth <= Limits.depth, partsLeft > 0 else {
            stoppedEarly = true
            return
        }
        partsLeft -= 1
        let type = entity.contentType
        for header in entity.headers where header.name == "x-apple-content-length" {
            let length = String(decoding: header.value, as: UTF8.self).trimmingCharacters(in: .whitespaces)
            if Int(length) != entity.body.count { stoppedEarly = true }
        }

        if type.value.hasPrefix("multipart/") {
            guard let boundary = type.params["boundary"], !boundary.isEmpty else {
                stoppedEarly = true
                return
            }
            // One part past the limit, so a part left unread trips the limit guard.
            let multipart = multipartParts(entity.body, boundary: Array(boundary.utf8), limit: partsLeft + 1)
            if !multipart.complete { stoppedEarly = true }
            for part in multipart.parts {
                collect(Entity(part), depth: depth + 1, intact: intact, into: &bodies)
            }
            return
        }
        let filename = entity.filename
        if let filename {
            attachments.append(filename)
            if targetReached {
                if intact { found = (filename, entity) }
                return
            }
        }

        if type.value == "message/rfc822" || type.value == "message/global" {
            containsEmail = true
            let exceededBefore = budgetExceeded
            let message =
                ["base64", "quoted-printable"].contains(entity.transferEncoding)
                ? decodeBody(entity)[...] : entity.body
            var inner = Bodies()
            collect(
                Entity(message), depth: depth + 1, intact: intact && budgetExceeded == exceededBefore,
                into: &inner)
            bodies.embedded.append(inner.text)
            bodies.embeddedAll.append(inner.allText)
            return
        }
        guard filename == nil, entity.disposition.value != "attachment", type.value.hasPrefix("text/")
        else {
            if filename == nil { hasUnnamedParts = true }
            return
        }
        let text = normalizeNewlines(decodeText(decodeBody(entity), charset: type.params["charset"]))
        switch type.value {
        case "text/html": bodies.html.append(text)
        case "text/plain": bodies.plain.append(text)
        default: bodies.otherText.append(text)
        }
    }

    private mutating func decodeBody(_ entity: Entity) -> [UInt8] {
        var bytes = entity.decodedBody(limit: budget + 1)
        if bytes.count > budget {
            bytes.removeLast(bytes.count - budget)
            budgetExceeded = true
        }
        budget -= bytes.count
        return bytes
    }
}

private func normalizeNewlines(_ text: String) -> String {
    text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).joined(separator: "\n")
}

// MARK: - Decoding

/// Never-trapping base64: skips anything outside the alphabet; `=` ends a quantum, so
/// concatenated padded chunks still decode.
private func decodeBase64(_ input: some Collection<UInt8>, limit: Int) -> [UInt8] {
    var output: [UInt8] = []
    output.reserveCapacity(min(input.count * 3 / 4, limit))
    var accumulator: UInt32 = 0
    var bits = 0
    for byte in input where output.count < limit {
        let value: UInt8
        switch byte {
        case 0x41...0x5A: value = byte - 0x41
        case 0x61...0x7A: value = byte - 0x47
        case 0x30...0x39: value = byte + 4
        case 0x2B: value = 62
        case 0x2F: value = 63
        case .equals:
            bits = 0
            continue
        default: continue
        }
        accumulator = accumulator << 6 | UInt32(value)
        bits += 6
        if bits >= 8 {
            bits -= 8
            output.append(UInt8(truncatingIfNeeded: accumulator >> bits))
        }
    }
    return output
}

private func decodeQuotedPrintable(_ input: Bytes, limit: Int) -> [UInt8] {
    var output: [UInt8] = []
    var index = input.startIndex
    while index < input.endIndex, output.count < limit {
        let byte = input[index]
        index += 1
        guard byte == .equals else {
            output.append(byte)
            continue
        }
        if index + 1 < input.endIndex, let high = input[index].hexValue,
            let low = input[index + 1].hexValue
        {
            output.append(high << 4 | low)
            index += 2
            continue
        }
        var next = index
        while next < input.endIndex, input[next].isBlank { next += 1 }
        if next == input.endIndex || input[next] == .lf {
            index = min(next + 1, input.endIndex)
        } else if input[next] == .cr {
            index = next + 1
            if index < input.endIndex, input[index] == .lf { index += 1 }
        } else {
            output.append(byte)
        }
    }
    return output
}

/// Text in a declared charset. Undeclared, ASCII, unknown, or undecodable bytes are read as
/// UTF-8 if valid, else Latin-1; declared UTF-8 is read lossily.
private func decodeText(_ bytes: some Collection<UInt8>, charset: String? = nil) -> String {
    var name = charset?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
    // As in browsers: senders that say Latin-1 usually mean Windows-1252 (curly quotes).
    if ["iso-8859-1", "latin1", "iso_8859-1"].contains(name) { name = "windows-1252" }
    switch name {
    case "utf-8", "utf8":
        return String(decoding: bytes, as: UTF8.self)
    case "", "us-ascii", "ascii":
        break
    default:
        let encoding = CFStringConvertIANACharSetNameToEncoding(name as CFString)
        if encoding != kCFStringEncodingInvalidId,
            let text = String(
                bytes: bytes,
                encoding: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(encoding)))
        {
            return text
        }
    }
    return String(validating: bytes, as: UTF8.self)
        ?? String(String.UnicodeScalarView(bytes.map(Unicode.Scalar.init)))
}

/// Header text with RFC 2047 encoded words decoded. Whitespace between adjacent encoded words
/// is dropped, and adjacent words in one charset are decoded together so a character split
/// across them survives.
private func decodeEncodedWords(_ bytes: [UInt8]) -> String {
    var output = ""
    var run: EncodedWord?
    var literalStart = 0
    var index = 0
    while index < bytes.count {
        guard bytes[index] == .equals, let word = EncodedWord(bytes, at: index) else {
            index += 1
            continue
        }
        let gap = bytes[literalStart..<index]
        if let current = run, gap.allSatisfy(\.isWhitespace) {
            if current.charset == word.charset {
                run?.bytes += word.bytes
            } else {
                output += current.text
                run = word
            }
        } else {
            output += (run?.text ?? "") + decodeText(gap)
            run = word
        }
        index = word.end
        literalStart = index
    }
    return output + (run?.text ?? "") + decodeText(bytes[literalStart...])
}

/// `=?charset?B|Q?text?=`. No part may contain whitespace or `?`, which keeps scanning
/// linear across failed candidates.
private struct EncodedWord {
    let charset: String
    var bytes: [UInt8]
    let end: Int

    var text: String { decodeText(bytes, charset: charset) }

    init?(_ input: [UInt8], at start: Int) {
        func field(from index: Int) -> Int? {
            var end = index
            while end < input.count, input[end] != .question {
                if input[end].isWhitespace { return nil }
                end += 1
            }
            return end < input.count ? end : nil
        }
        guard start + 1 < input.count, input[start + 1] == .question,
            let charsetEnd = field(from: start + 2), charsetEnd > start + 2,
            charsetEnd + 2 < input.count, input[charsetEnd + 2] == .question,
            let textEnd = field(from: charsetEnd + 3),
            textEnd + 1 < input.count, input[textEnd + 1] == .equals
        else { return nil }

        let text = input[(charsetEnd + 3)..<textEnd]
        switch input[charsetEnd + 1].lowercased {
        case 0x62: bytes = decodeBase64(text, limit: .max)
        case 0x71: bytes = Self.decodeQ(text)
        default: return nil
        }
        let name = String(decoding: input[(start + 2)..<charsetEnd], as: UTF8.self)
        charset = String(name.prefix { $0 != "*" })
        end = textEnd + 2
    }

    private static func decodeQ(_ text: Bytes) -> [UInt8] {
        let spaced = text.map { $0 == 0x5F ? UInt8.space : $0 }
        return decodeQuotedPrintable(spaced[...], limit: .max)
    }
}

// MARK: - HTML to text

/// A tag-stripping converter: no DOM, no layout, no resource loading.
private struct HTMLText {
    private static let skippedElements: Set<String> = ["script", "style", "head", "title", "template"]
    private static let paragraphElements: Set<String> = [
        "p", "h1", "h2", "h3", "h4", "h5", "h6", "blockquote", "table", "ul", "ol", "pre",
    ]
    private static let lineElements: Set<String> = [
        "div", "tr", "li", "hr", "dt", "dd", "section", "article", "header", "footer", "address",
    ]
    private static let cellElements: Set<String> = ["td", "th"]
    private static let entities: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ",
        "ensp": " ", "emsp": " ", "thinsp": " ", "zwnj": "", "zwj": "", "shy": "",
        "copy": "©", "reg": "®", "trade": "™", "hellip": "…", "mdash": "—", "ndash": "–",
        "lsquo": "‘", "rsquo": "’", "ldquo": "“", "rdquo": "”", "bull": "•", "middot": "·",
        "laquo": "«", "raquo": "»", "euro": "€", "pound": "£", "cent": "¢", "yen": "¥",
        "deg": "°", "times": "×",
    ]

    private let html: [UInt8]
    private var output: [UInt8] = []
    private var pendingBreaks = 0
    private var pendingSpace = false
    /// Elements whose closing tag is known not to occur later, so each unclosed `<style>`
    /// does not rescan the rest of the document.
    private var unclosed: Set<String> = []

    static func convert(_ html: String) -> String {
        var converter = HTMLText(html: Array(html.utf8))
        converter.run()
        return String(decoding: converter.output, as: UTF8.self)
    }

    private init(html: [UInt8]) {
        self.html = html
    }

    private mutating func run() {
        var index = 0
        while index < html.count {
            switch html[index] {
            case .lessThan: index = tag(at: index)
            case .ampersand: index = entity(at: index)
            case let byte where byte.isWhitespace:
                pendingSpace = true
                index += 1
            case let byte:
                emit(CollectionOfOne(byte))
                index += 1
            }
        }
    }

    private mutating func emit(_ bytes: some Collection<UInt8>) {
        guard !bytes.isEmpty else { return }
        if !output.isEmpty {
            if pendingBreaks > 0 {
                output += repeatElement(.lf, count: pendingBreaks)
            } else if pendingSpace {
                output.append(.space)
            }
        }
        pendingBreaks = 0
        pendingSpace = false
        output += bytes
    }

    private mutating func tag(at start: Int) -> Int {
        if html[start...].starts(with: "<!--".utf8) {
            return find(Array("-->".utf8), from: start + 4).map { $0 + 3 } ?? html.count
        }
        var index = start + 1
        let closing = index < html.count && html[index] == 0x2F
        if closing { index += 1 }
        guard index < html.count,
            html[index].isLetter || (!closing && (html[index] == 0x21 || html[index] == .question))
        else {
            emit(CollectionOfOne(.lessThan))
            return start + 1
        }
        let nameStart = index
        while index < html.count, html[index].isAlphanumeric { index += 1 }
        let name = String(decoding: html[nameStart..<index].map(\.lowercased), as: UTF8.self)
        guard let end = html[index...].firstIndex(of: .greaterThan) else { return html.count }

        if !closing, Self.skippedElements.contains(name), !unclosed.contains(name) {
            if let close = find(Array("</\(name)".utf8), from: end + 1) {
                return html[close...].firstIndex(of: .greaterThan).map { $0 + 1 } ?? html.count
            }
            unclosed.insert(name)
        }
        if name == "br" {
            pendingBreaks = min(pendingBreaks + 1, 2)
        } else if Self.paragraphElements.contains(name) {
            pendingBreaks = 2
        } else if Self.lineElements.contains(name) {
            pendingBreaks = max(pendingBreaks, 1)
        } else if Self.cellElements.contains(name) {
            pendingSpace = true
        }
        return end + 1
    }

    private mutating func entity(at start: Int) -> Int {
        var end = start + 1
        while end < html.count, end - start <= 32, html[end].isAlphanumeric || html[end] == 0x23 {
            end += 1
        }
        guard end < html.count, html[end] == .semicolon,
            let text = Self.decodeEntity(String(decoding: html[(start + 1)..<end], as: UTF8.self))
        else {
            emit(CollectionOfOne(.ampersand))
            return start + 1
        }
        if !text.isEmpty, text.allSatisfy(\.isWhitespace) {
            pendingSpace = true
        } else {
            emit(Array(text.utf8))
        }
        return end + 1
    }

    private static func decodeEntity(_ name: String) -> String? {
        guard name.hasPrefix("#") else { return entities[name] }
        let isHex = name.dropFirst().first.map { $0 == "x" || $0 == "X" } ?? false
        let digits = name.dropFirst(isHex ? 2 : 1)
        guard !digits.isEmpty, digits.count <= 8,
            let value = UInt32(digits, radix: isHex ? 16 : 10)
        else { return nil }
        let scalar = value == 0 ? nil : Unicode.Scalar(value)
        return String(scalar ?? "\u{FFFD}")
    }

    /// First occurrence of an ASCII-lowercase `pattern`, matched case-insensitively.
    private func find(_ pattern: [UInt8], from start: Int) -> Int? {
        guard !pattern.isEmpty, html.count >= pattern.count else { return nil }
        var index = start
        while index <= html.count - pattern.count {
            if pattern.indices.allSatisfy({ html[index + $0].lowercased == pattern[$0] }) {
                return index
            }
            index += 1
        }
        return nil
    }
}
