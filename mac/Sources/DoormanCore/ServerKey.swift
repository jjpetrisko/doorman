import CryptoKit
import Foundation

/// An access key for an agent running on a server, which can't open a sign-in page. The Mac keeps
/// only its name; the Worker keeps only its hash.
public struct ServerKey: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let created: Date

    public static func validName(_ name: String) -> Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && name.utf16.count <= 60
    }

    public init(name: String, id: String = UUID().uuidString.lowercased(), created: Date = .now) {
        self.id = id
        self.name = name
        self.created = created
    }

    /// A new secret, `dmn_` and 32 random bytes, and the hash the Worker checks it against.
    public static func makeSecret() -> (secret: String, hash: String) {
        let secret =
            "dmn_" + Base64URL.encode(Data(SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }))
        return (secret, hash(secret))
    }

    static func hash(_ secret: String) -> String {
        Base64URL.encode(Data(SHA256.hash(data: Data(secret.utf8))))
    }
}
