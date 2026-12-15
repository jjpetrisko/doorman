import Foundation
import Testing

@testable import DoormanCore

private protocol LegacyArchiver {
    static func archivedData(withRootObject: Any) -> Data
}

@available(macOS, deprecated: 10.13)
extension NSArchiver: LegacyArchiver {}

/// Looked up by name because spelling `NSArchiver` outside a deprecated context warns.
private func legacyArchive(_ object: Any) -> Data {
    (NSClassFromString("NSArchiver") as! any LegacyArchiver.Type).archivedData(withRootObject: object)
}

func archive(_ string: NSAttributedString) -> Data {
    legacyArchive(string)
}

private func attributed() -> NSMutableAttributedString {
    let string = NSMutableAttributedString(string: "Lunch at noon? 🍜 café")
    string.addAttribute(
        NSAttributedString.Key("NSLink"), value: URL(string: "https://example.com")!,
        range: NSRange(location: 0, length: 5))
    string.addAttribute(
        NSAttributedString.Key("count"), value: NSNumber(value: 42), range: NSRange(location: 9, length: 4))
    return string
}

/// The offset just past the text's bytes, which must occur once in `data`.
private func textEnd(_ text: String, in data: Data) -> Int {
    data.firstRange(of: Data(text.utf8))!.upperBound
}

@Test(arguments: [127, 128, 32767, 32768, 80000])
func readsTextAtEachLengthEncodingBoundary(length: Int) {
    let text = String(repeating: "x", count: length)
    #expect(Typedstream.messageText(from: archive(NSAttributedString(string: text))) == text)
}

@Test func readsMultibyteText() {
    let text = "héllo 🏃‍♀️ 中文"
    #expect(Typedstream.messageText(from: archive(NSAttributedString(string: text))) == text)
}

@Test func readsEmptyText() {
    #expect(Typedstream.messageText(from: archive(NSAttributedString(string: ""))) == "")
}

@Test func readsMutableTextWithAttributes() {
    #expect(Typedstream.messageText(from: archive(attributed())) == attributed().string)
}

@Test func rejectsOtherInputs() throws {
    let inputs = [
        Data("streamtyped hello".utf8),
        try NSKeyedArchiver.archivedData(
            withRootObject: NSAttributedString(string: "hello"), requiringSecureCoding: false),
        legacyArchive("hello" as NSString),
    ]
    for input in inputs {
        #expect(Typedstream.messageText(from: input) == nil)
    }
}

enum Corruption: CaseIterable, Sendable {
    case renamedRootClass, renamedStringClass, invalidUTF8, danglingReference, negativeLength

    func apply(to data: inout Data) {
        let (old, new): ([UInt8], [UInt8]) =
            switch self {
            case .renamedRootClass: (Array("NSAttributedString".utf8), Array("NSAttributedStrinG".utf8))
            case .renamedStringClass: (Array("NSString".utf8), Array("NSStrinG".utf8))
            case .invalidUTF8: (Array("hello".utf8), [0x68, 0xFF, 0x6C, 0x6C, 0x6F])
            case .danglingReference: ([0x85, 0x92], [0x85, 0x99])
            case .negativeLength: ([0x05] + Array("hello".utf8), [0xFF] + Array("hello".utf8))
            }
        data.replaceSubrange(data.firstRange(of: old)!, with: new)
    }
}

@Test(arguments: Corruption.allCases)
func rejectsCorruptedArchives(_ corruption: Corruption) {
    var data = archive(NSAttributedString(string: "hello"))
    #expect(Typedstream.messageText(from: data) == "hello")
    corruption.apply(to: &data)
    #expect(Typedstream.messageText(from: data) == nil)
}

@Test func readsAPrefixOnlyOnceItHoldsTheWholeText() {
    let data = archive(attributed())
    let end = textEnd(attributed().string, in: data)
    for count in 0...data.count {
        let expected = count < end ? nil : attributed().string
        #expect(Typedstream.messageText(from: data.prefix(count)) == expected, "prefix \(count)")
    }
}

@Test func survivesRandomByteMutations() {
    let text = attributed().string
    let original = archive(attributed())
    let end = textEnd(text, in: original)
    var random = SplitMix64(state: 0x5EED)
    for round in 0..<5000 {
        var data = original
        let lowest = round.isMultiple(of: 2) ? 0 : end
        let positions = (0..<Int.random(in: 1...4, using: &random)).map { _ in
            Int.random(in: lowest..<data.count, using: &random)
        }
        for position in positions {
            data[position] = UInt8.random(in: 0...255, using: &random)
        }
        let result = Typedstream.messageText(from: data)
        if positions.min()! >= end {
            #expect(result == text, "round \(round)")
        }
    }
}
