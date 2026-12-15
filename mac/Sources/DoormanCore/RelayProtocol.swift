import Foundation

/// Mirrors worker/src/protocol.ts. Both sides test against fixtures/relay/*.json.
public enum RelayProtocol {
    public static let version = 1
}

public enum MailLevel: String, Codable, Sendable, CaseIterable, Comparable {
    case read, draft, send

    public static func < (lhs: MailLevel, rhs: MailLevel) -> Bool {
        allCases.firstIndex(of: lhs)! < allCases.firstIndex(of: rhs)!
    }
}

public enum CalendarLevel: String, Codable, Sendable, CaseIterable, Comparable {
    case read, edit

    public static func < (lhs: CalendarLevel, rhs: CalendarLevel) -> Bool {
        allCases.firstIndex(of: lhs)! < allCases.firstIndex(of: rhs)!
    }
}

public enum CalendarRule: String, Codable, Sendable { case off, read }

public struct Settings: Codable, Equatable, Sendable {
    public var mail: Bool
    /// What the agent may do with mail when `mail` is on; kept while it's off.
    public var mailLevel: MailLevel
    public var messages: Bool
    /// What the agent may do with texts when `messages` is on; kept while it's off.
    public var messagesLevel: MailLevel
    public var calendar: Bool
    /// What the agent may do with the calendar when `calendar` is on; kept while it's off.
    public var calendarLevel: CalendarLevel
    public var calendarRules: [String: CalendarRule] = [:]
    public var redaction: Bool
    /// Whether each email, and each text, an agent asks to send waits for the owner's approval on
    /// this Mac.
    public var mailApproval: Bool
    public var messagesApproval: Bool
    /// Whether an agent's change to one of the owner's own events waits for their approval.
    public var calendarApproval: Bool
    /// The time zone event times are read and written in: this Mac's, kept current by the app.
    public var timeZone: String
    /// Nothing runs until the owner resumes, on this Mac or through the connector.
    public var paused = false
    /// Mail goes through iCloud from the connector instead of through Mail on this Mac.
    public var cloudMail = false

    public init(
        mail: Bool = true, mailLevel: MailLevel = .draft, messages: Bool = true,
        messagesLevel: MailLevel = .read, calendar: Bool = true, calendarLevel: CalendarLevel = .read,
        redaction: Bool = true, mailApproval: Bool = true, messagesApproval: Bool = true,
        calendarApproval: Bool = true, timeZone: String = TimeZone.current.identifier
    ) {
        self.mail = mail
        self.mailLevel = mailLevel
        self.messages = messages
        self.messagesLevel = messagesLevel
        self.calendar = calendar
        self.calendarLevel = calendarLevel
        self.redaction = redaction
        self.mailApproval = mailApproval
        self.messagesApproval = messagesApproval
        self.calendarApproval = calendarApproval
        self.timeZone = timeZone
    }

    /// Everything off: what saved settings that can't be read fall back to.
    public static let closed = Settings(mail: false, mailLevel: .read, messages: false, calendar: false)

    /// Saved settings, keeping every choice an older version stored. Nothing saved yet means the
    /// defaults; anything unreadable means `closed`, never something more permissive.
    public static func restore(from data: Data?) -> Settings {
        guard let data else { return Settings() }
        return (try? JSONDecoder().decode(Settings.self, from: data)) ?? .closed
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        mail = try fields.decodeIfPresent(Bool.self, forKey: .mail) ?? true
        mailLevel = try fields.decode(MailLevel.self, forKey: .mailLevel)
        messages = try fields.decodeIfPresent(Bool.self, forKey: .messages) ?? true
        messagesLevel = try fields.decodeIfPresent(MailLevel.self, forKey: .messagesLevel) ?? .read
        calendar = try fields.decodeIfPresent(Bool.self, forKey: .calendar) ?? true
        calendarRules = try fields.decodeIfPresent([String: CalendarRule].self, forKey: .calendarRules) ?? [:]
        calendarLevel = try fields.decodeIfPresent(CalendarLevel.self, forKey: .calendarLevel) ?? .read
        redaction = try fields.decode(Bool.self, forKey: .redaction)
        mailApproval = try fields.decodeIfPresent(Bool.self, forKey: .mailApproval) ?? true
        messagesApproval = try fields.decodeIfPresent(Bool.self, forKey: .messagesApproval) ?? true
        calendarApproval = try fields.decodeIfPresent(Bool.self, forKey: .calendarApproval) ?? true
        timeZone = TimeZone.current.identifier
        paused = try fields.decodeIfPresent(Bool.self, forKey: .paused) ?? false
        cloudMail = try fields.decodeIfPresent(Bool.self, forKey: .cloudMail) ?? false
    }

    package enum ScriptApp { case mail, messages }

    package func scriptApp(for op: String) -> ScriptApp? {
        guard allowsLocal(op) else { return nil }
        if (op == "messages_send" || op == "messages_send_draft") && !messagesApproval { return .messages }
        if op == "mail_send_draft" && mailApproval { return nil }
        switch op {
        case "mail_list_folders", "mail_search", "mail_read", "mail_read_thread", "mail_get_attachment":
            return .mail
        default:
            return MailActions.operations[op] == nil ? nil : .mail
        }
    }

    /// Whether these settings let an agent run `op`. Checked on the Mac before anything runs.
    public func allowsLocal(_ op: String) -> Bool {
        if cloudMail && (op.hasPrefix("mail_") || op.hasPrefix("calendar_")) { return false }
        return !paused && allows(op)
    }

    public func allows(_ op: String) -> Bool {
        if op == "approval_status" {
            return allows("mail_send") || allows("messages_send") || allows("calendar_update_event")
        }
        if op.hasPrefix("calendar_") {
            return calendar && calendarLevel >= CalendarActions.operations[op] ?? .read
        }
        if op.hasPrefix("messages_") {
            return messages && messagesLevel >= TextActions.operations[op] ?? .read
        }
        return mail && mailLevel >= MailActions.operations[op] ?? .read
    }
}

public struct PairingRequest: Codable, Equatable, Sendable {
    public let id: String
    public let clientName: String
    public let clientDomain: String?
    public let redirectHost: String
    public let loopback: Bool
    public let codes: [Int]
}

public enum PairingNotice: String, Codable, Sendable {
    case someoneElseTried = "someone_else_tried"
    case expired, approved, denied
}

public enum CloudCheckPhase: String, Decodable, Sendable { case incoming, outgoing, absent, malformed, incomplete, decoded }

/// What the Worker sends.
public enum HubMessage: Decodable, Equatable, Sendable {
    case challenge(nonce: String)
    case ready(cloudPasswordPresent: Bool?)
    case agentRemoved(id: String)
    case settingsApplied(Int)
    case request(id: String, op: String, args: JSONValue, agent: String, agentID: String)
    case pairingRequest(PairingRequest)
    case pairingNotice(PairingNotice)
    case keyAdded(id: String)
    /// Every agent with access, as the Worker holds them.
    case agents([AgentSummary])
    /// Redaction hid something from this agent.
    case hidden(agent: String)
    /// The iCloud address the connector holds, if any, and why it couldn't sign in.
    case cloudCheck(CloudCheckPhase)
    case cloudMail(address: String?, error: String?, attempt: UUID? = nil)
    case calendars(String, [CalendarInfo]?)
    /// An email or event change the connector would make through iCloud, waiting for the owner.
    case approval(id: String, agent: String, agentID: String, item: Approvals.Item, expiresAt: Date? = nil)
    /// What became of an email the owner decided on.
    case approvalResult(id: String, status: Approvals.Status)
    /// An agent used mail through iCloud; a `mail_send` here went out without asking.
    case activity(op: String, agent: String)

    private enum Keys: String, CodingKey {
        case type, cloudPasswordPresent, revision, attempt, phase, calendars, expiresAt, agentId, nonce, id, op, args, notice, agents, agent, address, error, email, event, status, message
    }

    private struct CloudEmail: Decodable {
        let from: String, subject: String, content: String, context: String?
        let to: [String], cc: [String], bcc: [String], attachments: [String], newRecipients: [String]

        private enum CodingKeys: String, CodingKey {
            case from, subject, content, context, to, cc, bcc, attachments
            case newRecipients = "new_recipients"
        }

        var email: Approvals.Email {
            Approvals.Email(
                mail: nil, context: context,
                built: BuiltMail(
                    to: to, cc: cc, bcc: bcc, subject: subject, content: content, sender: from,
                    attachments: attachments),
                newRecipients: Set(newRecipients))
        }
    }

    private struct CloudEvent: Decodable {
        struct Shown: Decodable {
            let title: String, calendar: String, start: Date, end: Date, allDay: Bool
            let location: String?, notes: String?

            private enum CodingKeys: String, CodingKey {
                case title, calendar, start, end, location, notes
                case allDay = "all_day"
            }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                func time(_ key: CodingKeys) throws -> Date {
                    try Date(try c.decode(String.self, forKey: key), strategy: .iso8601)
                }
                title = try c.decode(String.self, forKey: .title)
                calendar = try c.decode(String.self, forKey: .calendar)
                start = try time(.start)
                end = try time(.end)
                allDay = try c.decode(Bool.self, forKey: .allDay)
                location = try c.decodeIfPresent(String.self, forKey: .location)
                notes = try c.decodeIfPresent(String.self, forKey: .notes)
            }

            var event: CalendarEvent {
                CalendarEvent(
                    id: "", calendarID: "", calendar: calendar, title: title, start: start, end: end,
                    allDay: allDay,
                    location: location, notes: notes, repeats: false, guests: [], writable: true)
            }
        }

        let before: Shown
        let after: Shown?
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "challenge": self = .challenge(nonce: try c.decode(String.self, forKey: .nonce))
        case "ready": self = .ready(cloudPasswordPresent: try c.decodeIfPresent(Bool.self, forKey: .cloudPasswordPresent))
        case "agent_removed": self = .agentRemoved(id: try c.decode(String.self, forKey: .id))
        case "settings_applied": self = .settingsApplied(try c.decode(Int.self, forKey: .revision))
        case "request":
            self = .request(
                id: try c.decode(String.self, forKey: .id),
                op: try c.decode(String.self, forKey: .op),
                args: try c.decodeIfPresent(JSONValue.self, forKey: .args) ?? .object([:]),
                agent: try c.decodeIfPresent(String.self, forKey: .agent) ?? "An agent",
                agentID: try c.decode(String.self, forKey: .agentId))
        case "pairing_request": self = .pairingRequest(try PairingRequest(from: decoder))
        case "pairing_notice": self = .pairingNotice(try c.decode(PairingNotice.self, forKey: .notice))
        case "key_added": self = .keyAdded(id: try c.decode(String.self, forKey: .id))
        case "agents": self = .agents(try c.decode([AgentSummary].self, forKey: .agents))
        case "hidden": self = .hidden(agent: try c.decode(String.self, forKey: .agent))
        case "calendars":
            self = .calendars(try c.decode(String.self, forKey: .id),
                try c.decodeIfPresent([CalendarInfo].self, forKey: .calendars))
        case "cloud_check": self = .cloudCheck(try c.decode(CloudCheckPhase.self, forKey: .phase))
        case "cloud_mail":
            self = .cloudMail(
                address: try c.decodeIfPresent(String.self, forKey: .address),
                error: try c.decodeIfPresent(String.self, forKey: .error),
                attempt: try c.decodeIfPresent(UUID.self, forKey: .attempt))
        case "approval":
            let item: Approvals.Item =
                if let event = try c.decodeIfPresent(CloudEvent.self, forKey: .event) {
                    .event(EventChange(before: event.before.event, after: event.after?.event))
                } else {
                    .email(try c.decode(CloudEmail.self, forKey: .email).email)
                }
            self = .approval(
                id: try c.decode(String.self, forKey: .id), agent: try c.decode(String.self, forKey: .agent),
                agentID: try c.decode(String.self, forKey: .agentId), item: item,
                expiresAt: try c.decodeIfPresent(Double.self, forKey: .expiresAt).map {
                    Date(timeIntervalSince1970: $0 / 1000)
                })
        case "approval_result":
            let message = try c.decodeIfPresent(String.self, forKey: .message)
            let status: Approvals.Status =
                switch try c.decode(String.self, forKey: .status) {
                case "sent": .sent
                case "unconfirmed": .unconfirmed
                case "denied": .denied
                case "expired": .expired
                default: .failed(message ?? "The email couldn’t be sent.")
                }
            self = .approvalResult(id: try c.decode(String.self, forKey: .id), status: status)
        case "activity":
            self = .activity(
                op: try c.decode(String.self, forKey: .op), agent: try c.decode(String.self, forKey: .agent))
        case let other:
            throw DecodingError.dataCorruptedError(
                forKey: .type, in: c, debugDescription: "Unknown type \(other)")
        }
    }
}

/// What the Mac sends.
public enum MacMessage: Encodable, Equatable, Sendable {
    case auth(signature: String)
    case settings(Settings, revision: Int, resume: [String] = [])
    case response(id: String, result: Result<JSONValue, RelayError>)
    case openPairing
    case pairingDecision(id: String, code: Int?)
    case signOutEverything
    case addKey(id: String, name: String, hash: String)
    case removeAgent(id: String)
    /// Asks the connector to sign in to iCloud with the password it holds.
    case checkCloudMail
    case listCalendars(String)
    case approvalDecision(id: String, send: Bool)

    private enum Keys: String, CodingKey {
        case type, revision, resume, version, signature, settings, scopedCalendar, id, ok, result, error, code, name, hash, send
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        switch self {
        case .auth(let signature):
            try c.encode("auth", forKey: .type)
            try c.encode(RelayProtocol.version, forKey: .version)
            try c.encode(signature, forKey: .signature)
        case .settings(let settings, let revision, let resume):
            if !resume.isEmpty { try c.encode(resume, forKey: .resume) }
            try c.encode(revision, forKey: .revision)
            try c.encode("settings", forKey: .type)
            // Older connectors discard unknown rules. Keep their calendar route closed.
            var wire = settings
            if settings.calendar && !settings.calendarRules.isEmpty {
                wire.calendar = false
                try c.encode(true, forKey: .scopedCalendar)
            }
            try c.encode(wire, forKey: .settings)
        case .response(let id, let result):
            try c.encode("response", forKey: .type)
            try c.encode(id, forKey: .id)
            switch result {
            case .success(let value):
                try c.encode(true, forKey: .ok)
                try c.encode(value, forKey: .result)
            case .failure(let error):
                try c.encode(false, forKey: .ok)
                try c.encode(error.message, forKey: .error)
            }
        case .openPairing:
            try c.encode("open_pairing", forKey: .type)
        case .pairingDecision(let id, let code):
            try c.encode("pairing_decision", forKey: .type)
            try c.encode(id, forKey: .id)
            try c.encode(code, forKey: .code)
        case .signOutEverything:
            try c.encode("sign_out_everything", forKey: .type)
        case .addKey(let id, let name, let hash):
            try c.encode("add_key", forKey: .type)
            try c.encode(id, forKey: .id)
            try c.encode(name, forKey: .name)
            try c.encode(hash, forKey: .hash)
        case .removeAgent(let id):
            try c.encode("remove_agent", forKey: .type)
            try c.encode(id, forKey: .id)
        case .listCalendars(let id):
            try c.encode("list_calendars", forKey: .type)
            try c.encode(id, forKey: .id)
        case .checkCloudMail:
            try c.encode("check_cloud_mail", forKey: .type)
        case .approvalDecision(let id, let send):
            try c.encode("approval_decision", forKey: .type)
            try c.encode(id, forKey: .id)
            try c.encode(send, forKey: .send)
        }
    }
}

/// An error whose message is safe to show the agent: it never carries message content.
public struct RelayError: Error, Equatable, Sendable {
    public let message: String
    public init(_ message: String) { self.message = String(message.prefix(500)) }

    static let noDiskAccess = RelayError(
        "Doorman can’t read this on your Mac. Open Doorman and allow access to the Mail and Messages folders."
    )
}
