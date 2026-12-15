import Foundation

/// One thing an agent did, as the owner sees it in Doorman: what kind of action and when, never
/// the content involved.
public struct Activity: Codable, Equatable, Identifiable, Sendable {
    public enum Action: String, Codable, Sendable {
        case searchedMail, readMail, readConversation, listedFolders, openedAttachment
        case wroteDraft, updatedDraft, askedToSend, sent, sentWithoutAsking, denied
        case lookedUpContact, listedChats, readChat, searchedMessages
        case wroteText, askedToText, sentText, textedWithoutAsking, deniedText
        case viewedCalendar, readEvent, addedEvent, changedEvent, deletedEvent
        case askedToChangeEvent, changedEventForAgent, deniedEvent
        case unconfirmed
        case hidSensitive
    }

    public let id: UUID
    public let agent: String
    public let action: Action
    public var at: Date
    /// Repeats of the same action in a row, folded into one entry.
    public var count: Int

    public var summary: String {
        let what =
            switch action {
            case .searchedMail: "\(agent) searched your mail"
            case .readMail: "\(agent) read an email"
            case .readConversation: "\(agent) read an email conversation"
            case .listedFolders: "\(agent) looked at your mail folders"
            case .openedAttachment: "\(agent) opened an attachment"
            case .wroteDraft: "\(agent) wrote a draft"
            case .updatedDraft: "\(agent) updated a draft"
            case .askedToSend: "\(agent) asked to send an email"
            case .sent: "You sent an email for \(agent)"
            case .sentWithoutAsking: "\(agent) sent an email"
            case .denied: "You turned down an email from \(agent)"
            case .lookedUpContact: "\(agent) looked up a contact"
            case .listedChats: "\(agent) looked at your conversations"
            case .readChat: "\(agent) read a conversation"
            case .searchedMessages: "\(agent) searched your messages"
            case .wroteText: "\(agent) wrote a text"
            case .askedToText: "\(agent) asked to send a text"
            case .sentText: "You sent a text for \(agent)"
            case .textedWithoutAsking: "\(agent) sent a text"
            case .deniedText: "You turned down a text from \(agent)"
            case .viewedCalendar: "\(agent) looked at your calendar"
            case .readEvent: "\(agent) read an event"
            case .addedEvent: "\(agent) added an event"
            case .changedEvent: "\(agent) changed an event"
            case .deletedEvent: "\(agent) deleted an event"
            case .askedToChangeEvent: "\(agent) asked to change an event"
            case .changedEventForAgent: "You changed an event for \(agent)"
            case .deniedEvent: "You turned down an event change from \(agent)"
            case .unconfirmed: "The action for \(agent) is unconfirmed. Check before trying again."
            case .hidSensitive: "Hid a code or link from \(agent)"
            }
        return count > 1 ? "\(what) (\(count)×)" : what
    }
}

/// The most recent activity, newest first.
public struct ActivityLog: Codable, Equatable, Sendable {
    public private(set) var entries: [Activity] = []

    static let limit = 50
    /// The same action again within this long joins the entry before it.
    static let foldWindow: TimeInterval = 10 * 60

    public init() {}

    public mutating func record(_ action: Activity.Action, by agent: String, at date: Date = .now) {
        if let latest = entries.first, latest.agent == agent, latest.action == action,
            date.timeIntervalSince(latest.at) < Self.foldWindow
        {
            entries[0].count += 1
            entries[0].at = date
            return
        }
        entries.insert(Activity(id: UUID(), agent: agent, action: action, at: date, count: 1), at: 0)
        if entries.count > Self.limit { entries.removeLast(entries.count - Self.limit) }
    }

    /// The action an operation stands for; nil for one the owner needn't see.
    public static func action(for op: String) -> Activity.Action? {
        switch op {
        case "mail_search": .searchedMail
        case "mail_read": .readMail
        case "mail_read_thread": .readConversation
        case "mail_list_folders": .listedFolders
        case "mail_get_attachment": .openedAttachment
        case "mail_create_draft": .wroteDraft
        case "mail_update_draft": .updatedDraft
        case "mail_send": .askedToSend
        case "mail_send_draft": .sentWithoutAsking
        case "messages_lookup_contact": .lookedUpContact
        case "messages_list_chats": .listedChats
        case "messages_read_chat": .readChat
        case "messages_search": .searchedMessages
        case "messages_draft": .wroteText
        case "messages_send", "messages_send_draft": .askedToText
        case "calendar_list_calendars", "calendar_search_events": .viewedCalendar
        case "calendar_read_event": .readEvent
        case "calendar_create_event": .addedEvent
        case "calendar_update_event": .changedEvent
        case "calendar_delete_event": .deletedEvent
        default: nil
        }
    }
}

/// An agent with access, as the Worker lists it.
public struct AgentSummary: Decodable, Equatable, Identifiable, Sendable {
    public enum Kind: String, Decodable, Sendable {
        /// Connected by signing in and number matching.
        case signin
        /// Connected with an access key made on this Mac.
        case key
    }

    public let id: String
    public let name: String
    public let kind: Kind
    /// A signed-in agent's verified domain.
    public let detail: String?
    public let created: Date
    public let lastActive: Date?

    public init(id: String, name: String, kind: Kind, detail: String?, created: Date, lastActive: Date?) {
        self.id = id
        self.name = name
        self.kind = kind
        self.detail = detail
        self.created = created
        self.lastActive = lastActive
    }

    private enum Keys: String, CodingKey { case id, name, kind, detail, created, lastActive }

    /// Times arrive as JavaScript milliseconds since 1970.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        kind = try c.decode(Kind.self, forKey: .kind)
        detail = try c.decodeIfPresent(String.self, forKey: .detail)
        created = Date(timeIntervalSince1970: try c.decode(Double.self, forKey: .created) / 1000)
        lastActive = try c.decodeIfPresent(Double.self, forKey: .lastActive).map {
            Date(timeIntervalSince1970: $0 / 1000)
        }
    }
}
