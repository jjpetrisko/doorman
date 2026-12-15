import Foundation

/// Reads the text of an `NSArchiver` stream holding an attributed string, as Messages stores it.
public enum Typedstream {
    public static func messageText(from data: Data) -> String? {
        var reader = Reader(bytes: [UInt8](data))
        return try? reader.messageText()
    }
}

private struct Reader {
    private struct Malformed: Error {}

    private enum Entry {
        case object
        case `class`(String)
    }

    private static let newTag: UInt8 = 0x84
    private static let nilTag: UInt8 = 0x85
    private static let tagBytes: ClosedRange<UInt8> = 0x80...0x91
    /// Back-references count up from the smallest single-byte integer, -110 (0x92).
    private static let firstReference = -110
    private static let maxClassDepth = 64

    private let bytes: [UInt8]
    private var offset = 0
    private var strings: [String] = []
    private var entries: [Entry] = []

    init(bytes: [UInt8]) {
        self.bytes = bytes
    }

    mutating func messageText() throws -> String {
        guard try byte() == 4, try string(count: integer()) == "streamtyped" else { throw Malformed() }
        _ = try integer()
        try object(ofClass: ["NSAttributedString", "NSMutableAttributedString"])
        try object(ofClass: ["NSString", "NSMutableString"])
        guard try sharedString() == "+" else { throw Malformed() }
        return try string(count: integer())
    }

    private mutating func object(ofClass names: Set<String>) throws {
        guard try sharedString() == "@", try byte() == Self.newTag else { throw Malformed() }
        entries.append(.object)
        guard names.contains(try classChain()) else { throw Malformed() }
    }

    /// Consumes a class and its superclasses, returning the first class's name.
    private mutating func classChain() throws -> String {
        var first: String?
        for _ in 0..<Self.maxClassDepth {
            let tag = try byte()
            if tag == Self.nilTag, let first { return first }
            guard tag == Self.newTag else {
                guard case .class(let name) = try lookup(entries, tag: tag) else { throw Malformed() }
                return first ?? name
            }
            let name = try sharedString()
            _ = try integer()
            entries.append(.class(name))
            first = first ?? name
        }
        throw Malformed()
    }

    private mutating func sharedString() throws -> String {
        let tag = try byte()
        guard tag == Self.newTag else { return try lookup(strings, tag: tag) }
        let value = try string(count: integer())
        strings.append(value)
        return value
    }

    private mutating func lookup<T>(_ table: [T], tag: UInt8) throws -> T {
        let index = try integer(tag: tag) - Self.firstReference
        guard table.indices.contains(index) else { throw Malformed() }
        return table[index]
    }

    private mutating func integer() throws -> Int {
        try integer(tag: byte())
    }

    private mutating func integer(tag: UInt8) throws -> Int {
        switch tag {
        case 0x81: Int(Int16(truncatingIfNeeded: try littleEndian(count: 2)))
        case 0x82: Int(Int32(truncatingIfNeeded: try littleEndian(count: 4)))
        case Self.tagBytes: throw Malformed()
        default: Int(Int8(bitPattern: tag))
        }
    }

    private mutating func littleEndian(count: Int) throws -> Int {
        try take(count).reversed().reduce(0) { $0 << 8 | Int($1) }
    }

    private mutating func string(count: Int) throws -> String {
        guard let value = String(validating: try take(count), as: UTF8.self) else { throw Malformed() }
        return value
    }

    private mutating func byte() throws -> UInt8 {
        guard offset < bytes.count else { throw Malformed() }
        defer { offset += 1 }
        return bytes[offset]
    }

    private mutating func take(_ count: Int) throws -> ArraySlice<UInt8> {
        guard count >= 0, count <= bytes.count - offset else { throw Malformed() }
        defer { offset += count }
        return bytes[offset..<offset + count]
    }
}
