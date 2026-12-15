import CryptoKit
import Foundation

// Verify the published archive against the public key the client will actually use.
let arguments = CommandLine.arguments
guard arguments.count == 4 else { fatalError("Expected app, release folder and download URL") }
let app = URL(fileURLWithPath: arguments[1])
let folder = URL(fileURLWithPath: arguments[2])
let info = try PropertyListSerialization.propertyList(
    from: Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")), format: nil
) as? [String: Any]
let xml = try XMLDocument(contentsOf: folder.appendingPathComponent("appcast.xml"))
let entries = try xml.nodes(forXPath: "/rss/channel/item")
let archive = try Data(contentsOf: folder.appendingPathComponent("Doorman.zip"))
guard entries.count == 1, let item = entries.first as? XMLElement,
    let enclosure = item.elements(forName: "enclosure").first,
    enclosure.attribute(forName: "url")?.stringValue == arguments[3],
    enclosure.attribute(forName: "length")?.stringValue == String(archive.count),
    let signature = enclosure.attribute(forName: "sparkle:edSignature")?.stringValue,
    let bytes = Data(base64Encoded: signature),
    let encoded = info?["SUPublicEDKey"] as? String, let key = Data(base64Encoded: encoded),
    try Curve25519.Signing.PublicKey(rawRepresentation: key).isValidSignature(bytes, for: archive)
else { print("Update archive does not match its feed or signing key"); exit(1) }
print("Verified update URL, size and signature")
