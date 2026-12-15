import Foundation

/// An email an agent asked to draft or send, validated again on the Mac: the Worker's checks are
/// not trusted for anything that leaves the Mac.
public struct OutgoingMail: Equatable, Sendable {
    public enum Kind: String, Sendable {
        case new, reply, forward
    }

    public static let maxRecipients = 50

    public var kind: Kind
    /// The message replied to or forwarded.
    public var original: String?
    public var to: [String]
    public var cc: [String]
    public var bcc: [String]
    public var subject: String
    public var body: String

    public init(
        kind: Kind = .new, original: String? = nil, to: [String], cc: [String] = [], bcc: [String] = [],
        subject: String, body: String
    ) {
        self.kind = kind
        self.original = original
        self.to = to
        self.cc = cc
        self.bcc = bcc
        self.subject = subject
        self.body = body
    }

    public init(args: JSONValue) throws(RelayError) {
        let replyTo = args["in_reply_to"]?.string
        let forwardOf = args["forward_of"]?.string
        if replyTo != nil, forwardOf != nil { throw RelayError("Use in_reply_to or forward_of, not both.") }
        self.init(
            kind: replyTo != nil ? .reply : forwardOf != nil ? .forward : .new,
            original: replyTo ?? forwardOf,
            to: args["to"]?.strings ?? [], cc: args["cc"]?.strings ?? [], bcc: args["bcc"]?.strings ?? [],
            subject: args["subject"]?.string ?? "", body: args["body"]?.string ?? "")
        if let problem = Self.hidingProblem(subject: subject, body: body) { throw RelayError(problem) }
        let everyone = to + cc + bcc
        guard everyone.count <= Self.maxRecipients else { throw RelayError("Too many recipients.") }
        guard let invalid = everyone.first(where: { !Self.isPlainAddress($0) }) else { return }
        throw RelayError("“\(invalid.prefix(100))” isn’t a plain email address.")
    }

    public var recipients: [String] { to + cc + bcc }

    struct DraftFields: Equatable, Encodable {
        let subject: String
        let to: [String]
        let cc: [String]
        let body: String
    }

    var draftFields: DraftFields {
        DraftFields(
            subject: subject, to: BuiltMail.addresses(to), cc: BuiltMail.addresses(cc),
            body: Self.normalized(body))
    }

    /// ASCII `local@domain` only, so the approval window can't show a look-alike address
    /// (a Cyrillic “а” in a domain, say) as a familiar one.
    public static func isPlainAddress(_ address: String) -> Bool {
        let parts = address.split(separator: "@", omittingEmptySubsequences: false)
        guard address.count <= 254, parts.count == 2, let local = parts.first, let domain = parts.last,
            !local.isEmpty, local.count <= 64, domain.contains("."), !domain.hasPrefix("."),
            !domain.hasSuffix("."), !domain.contains("..")
        else { return false }
        let localAllowed = CharacterSet(
            charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.!#$%&'*+/=?^_`{|}~-"
        )
        let domainAllowed = CharacterSet(
            charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-")
        return local.unicodeScalars.allSatisfy(localAllowed.contains)
            && domain.unicodeScalars.allSatisfy(domainAllowed.contains)
    }

    /// Why the owner might not see all of this text in the approval window, if they might not:
    /// invisible or direction-changing characters, or runs of blank space that push text out of view.
    static func hidingProblem(subject: String, body: String) -> String? {
        if subject.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) {
            return "The subject can’t contain line breaks or control characters."
        }
        if hasInvisibleCharacters(subject) || hasInvisibleCharacters(body) {
            return "It contains invisible characters. Remove them and try again."
        }
        let text = normalized(body)
        var blankRun = 0
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            blankRun = line.unicodeScalars.allSatisfy { $0.properties.isWhitespace } ? blankRun + 1 : 0
            if blankRun > 2 { return "It has more than two blank lines in a row." }
        }
        if text.contains(String(repeating: " ", count: 20)) || text.contains("\t\t\t\t") {
            return "It has long runs of spaces."
        }
        return nil
    }

    /// Characters that draw nothing: controls, format characters, default-ignorable ones, blank
    /// glyphs like U+2800, and whitespace other than space, tab and line breaks. Emoji joiners
    /// and variation selectors are allowed only right after an emoji.
    private static func hasInvisibleCharacters(_ text: String) -> Bool {
        var previous: Unicode.Scalar?
        for scalar in text.unicodeScalars {
            defer { previous = scalar }
            switch scalar {
            case " ", "\n", "\r", "\t": continue
            case "\u{200D}", "\u{FE0E}", "\u{FE0F}":
                if previous?.properties.isEmoji == true { continue }
                return true
            case "\u{2800}", "\u{3164}", "\u{115F}", "\u{1160}", "\u{FFA0}": return true
            default:
                let properties = scalar.properties
                if properties.generalCategory == .control || properties.generalCategory == .format
                    || properties.isDefaultIgnorableCodePoint || properties.isWhitespace
                {
                    return true
                }
            }
        }
        return false
    }

    /// Whether Mail built what was asked for. A forward carries the original below the agent's
    /// text, with its attachments; anything else carries exactly the text and no attachments.
    public func matches(_ built: BuiltMail) -> Bool {
        let approved = Self.normalized(body)
        let content = Self.normalized(built.content)
        guard BuiltMail.addresses(built.to) == BuiltMail.addresses(to),
            BuiltMail.addresses(built.cc) == BuiltMail.addresses(cc),
            BuiltMail.addresses(built.bcc) == BuiltMail.addresses(bcc), built.subject == subject,
            let attachments = built.attachments
        else { return false }
        return kind == .forward ? content.hasPrefix(approved) : content == approved && attachments.isEmpty
    }

    static func normalized(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// An outgoing message as Mail reports it back after building it.
public struct BuiltMail: Equatable, Sendable {
    public var to: [String]
    public var cc: [String]
    public var bcc: [String]
    public var subject: String
    public var content: String
    public var sender: String
    /// Names of the attachments Mail added; nil if Mail didn't say, which never matches.
    public var attachments: [String]?
    var sourceDigest: Data?

    public init(
        to: [String], cc: [String], bcc: [String], subject: String, content: String, sender: String,
        attachments: [String]? = []
    ) {
        self.to = to
        self.cc = cc
        self.bcc = bcc
        self.subject = subject
        self.content = content
        self.sender = sender
        self.attachments = attachments
    }

    /// Whether this is the same email as `other`, the one the owner approved.
    public func isSameEmail(as other: BuiltMail) -> Bool {
        Self.addresses(to) == Self.addresses(other.to) && Self.addresses(cc) == Self.addresses(other.cc)
            && Self.addresses(bcc) == Self.addresses(other.bcc) && subject == other.subject
            && sourceDigest == other.sourceDigest && sender == other.sender && attachments != nil && attachments == other.attachments
            && OutgoingMail.normalized(content) == OutgoingMail.normalized(other.content)
    }

    static func addresses(_ list: [String]) -> [String] { list.map { $0.lowercased() }.sorted() }
}
