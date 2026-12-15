import Contacts
import Foundation
import Synchronization

/// Names for the phone numbers and emails in Messages, from the owner's contacts. Empty until
/// the owner allows Contacts access.
public final class ContactNames: Sendable {
    private let names: Mutex<[String: String]>
    let northAmerican: Bool
    private let permitted: @Sendable () -> Bool
    private let reloadLock = Mutex<Void>(())

    /// Regions whose numbers are written without their +1 country code.
    @usableFromInline static let northAmericanRegions: Set<String> = ["US", "CA", "PR"]

    public convenience init() {
        self.init([:], permitted: { ContactNames.isAllowed })
    }

    init(
        _ names: [String: String],
        northAmerican: Bool = northAmericanRegions.contains(Locale.current.region?.identifier ?? ""),
        permitted: @escaping @Sendable () -> Bool = { true }
    ) {
        self.permitted = permitted
        self.northAmerican = northAmerican
        self.names = Mutex(Self.index(names.map { ($0.key, $0.value) }, northAmerican: northAmerican))
    }

    public func name(for handle: String) -> String? {
        guard permitted() else {
            names.withLock { $0.removeAll() }
            return nil
        }
        return names.withLock { $0[Self.key(handle, northAmerican: northAmerican)] }
    }

    public static var isAllowed: Bool {
        CNContactStore.authorizationStatus(for: .contacts) == .authorized
    }

    func lookup(_ query: String) throws -> JSONValue {
        let name = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (2...100).contains(name.count), name.contains(where: { $0.isLetter }) else {
            throw RelayError("Enter a contact name with at least two characters.")
        }
        guard permitted() else { throw RelayError("Allow Contacts with Show Names in Doorman first.") }
        let keys = [
            CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
            CNContactPhoneNumbersKey as CNKeyDescriptor, CNContactEmailAddressesKey as CNKeyDescriptor,
        ]
        let matches = try CNContactStore().unifiedContacts(
            matching: CNContact.predicateForContacts(matchingName: name), keysToFetch: keys)
        guard permitted() else { throw RelayError("Contacts access was turned off.") }
        if matches.count > 10 { throw RelayError("More than ten matches. Give a more specific name.") }
        return .object(["contacts": .array(matches.map { person in
            .object([
                "name": .string(CNContactFormatter.string(from: person, style: .fullName) ?? ""),
                "phones": .array(person.phoneNumbers.prefix(10).map { .string($0.value.stringValue) }),
                "emails": .array(person.emailAddresses.prefix(10).map { .string($0.value as String) }),
            ])
        })])
    }

    /// Reads every contact's name, numbers and emails; call again when contacts change.
    public func reload() {
        reloadLock.withLock { _ in refresh() }
    }

    private func refresh() {
        guard permitted() else {
            names.withLock { $0.removeAll() }
            return
        }
        let keys = [
            CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
            CNContactPhoneNumbersKey as CNKeyDescriptor, CNContactEmailAddressesKey as CNKeyDescriptor,
        ]
        var entries: [(String, String)] = []
        try? CNContactStore().enumerateContacts(with: CNContactFetchRequest(keysToFetch: keys)) {
            contact, _ in
            guard let name = CNContactFormatter.string(from: contact, style: .fullName), !name.isEmpty
            else { return }
            entries += contact.phoneNumbers.map { ($0.value.stringValue, name) }
            entries += contact.emailAddresses.map { ($0.value as String, name) }
        }
        let found = Self.index(entries, northAmerican: northAmerican)
        names.withLock { $0 = permitted() ? found : [:] }
    }

    /// A name labels a sender an agent may trust, so numbers match on their whole international
    /// form: a foreign number sharing a contact's last digits gets no name. A number written
    /// without its country code is completed only for North American owners; elsewhere it matches
    /// only the same number written the same way.
    static func key(_ handle: String, northAmerican: Bool) -> String {
        if handle.contains("@") { return handle.lowercased() }
        let digits = String(handle.filter { $0.isASCII && $0.isNumber })
        let international = handle.trimmingCharacters(in: .whitespaces).hasPrefix("+")
        if international { return "+" + digits }
        if northAmerican {
            if digits.count == 10 { return "+1" + digits }
            if digits.count == 11 && digits.hasPrefix("1") { return "+" + digits }
        }
        return digits
    }

    /// Two contacts with one number name nobody: guessing could put the wrong name on a sender.
    private static func index(_ entries: [(String, String)], northAmerican: Bool) -> [String: String] {
        var found: [String: String] = [:]
        var ambiguous: Set<String> = []
        for (handle, name) in entries {
            let key = key(handle, northAmerican: northAmerican)
            guard !key.isEmpty else { continue }
            if let earlier = found[key], earlier != name { ambiguous.insert(key) }
            found[key] = name
        }
        for key in ambiguous { found.removeValue(forKey: key) }
        return found
    }
}
