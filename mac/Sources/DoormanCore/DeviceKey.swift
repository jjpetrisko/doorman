import CryptoKit
import Foundation
import Security

/// The Mac's identity to its Worker: a P-256 key held in the Secure Enclave. Only an opaque,
/// device-bound handle to it is stored (in the Keychain); the private key never leaves the chip.
public struct DeviceKey: Sendable {
    private let key: SecureEnclave.P256.Signing.PrivateKey

    public init(key: SecureEnclave.P256.Signing.PrivateKey) {
        self.key = key
    }

    /// The x9.63 public key, base64url: what the Worker stores as DEVICE_PUBLIC_KEY.
    public var publicKey: String {
        Base64URL.encode(key.publicKey.x963Representation)
    }

    /// Signs the Worker's challenge nonce; the raw r||s form is what WebCrypto verifies.
    public func sign(_ nonce: String) throws -> String {
        Base64URL.encode(try key.signature(for: Data(nonce.utf8)).rawRepresentation)
    }
}

extension DeviceKey {
    private static let service = "doorman.device-key"

    /// Loads the key, creating it on first use.
    public static func loadOrCreate() throws -> DeviceKey {
        if let stored = try Keychain.read(service: service) {
            return DeviceKey(key: try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: stored))
        }
        let key = try SecureEnclave.P256.Signing.PrivateKey()
        try Keychain.write(key.dataRepresentation, service: service)
        return DeviceKey(key: key)
    }

}

enum Base64URL {
    static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// What decides where Doorman connects and what agents may do. Another app can rewrite
/// Doorman's defaults; in the Keychain it can't read or change these without the owner's say.
public enum ProtectedPreferences {
    /// Nil if nothing is saved; throws if the Keychain won't say, which callers treat as the most
    /// restrictive value rather than the default.
    public static func data(_ name: String) throws -> Data? {
        try Keychain.read(service: "doorman.\(name)")
    }

    public static func save(_ data: Data, _ name: String) throws {
        try Keychain.write(data, service: "doorman.\(name)")
    }
}

/// Use only the signed app's private access group. Importing legacy login-keychain items would
/// trust credentials or a relay address another local app could have planted before setup.
enum Keychain {
    struct Failure: LocalizedError {
        let status: OSStatus
        var errorDescription: String? {
            if status == errSecMissingEntitlement {
                return "This build needs a signing profile to use Doorman’s private Keychain."
            }
            return "Doorman couldn’t access its Keychain. Unlock this Mac and try again."
        }
    }

    static func item(_ service: String) -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: "doorman",
            kSecUseDataProtectionKeychain: true, kSecAttrSynchronizable: false,
        ]
    }

    static func read(service: String) throws -> Data? {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(
            item(service).merging([kSecReturnData: true]) { $1 } as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw Failure(status: status) }
        guard let data = result as? Data else { throw Failure(status: errSecDecode) }
        return data
    }

    static func write(_ data: Data, service: String) throws {
        var status = SecItemUpdate(item(service) as CFDictionary, [kSecValueData: data] as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(
                item(service).merging([
                    kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly, kSecValueData: data,
                ]) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Failure(status: status) }
    }
}
