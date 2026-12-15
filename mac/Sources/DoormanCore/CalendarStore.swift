import EventKit
import Foundation

public struct CalendarInfo: Equatable, Sendable, Codable {
    package init(id: String, title: String, account: String, writable: Bool) {
        self.id = id
        self.title = title
        self.account = account
        self.writable = writable
    }

    public let id: String
    public let title: String
    /// The account it belongs to, such as iCloud or a Google address.
    public let account: String
    public let writable: Bool
}

package struct CalendarGroup: Identifiable {
    package let id: String
    package let calendars: [CalendarInfo]

    package static func matching(_ calendars: [CalendarInfo], query: String) -> [CalendarGroup] {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = calendars.filter {
            search.isEmpty || $0.account.localizedStandardContains(search) || $0.title.localizedStandardContains(search)
        }
        return Dictionary(grouping: filtered, by: \.account)
            .map { CalendarGroup(id: $0.key, calendars: $0.value) }
            .sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
    }
}

extension CalendarInfo {
    package func access(level: CalendarLevel, rule: CalendarRule?) -> CalendarLevel? {
        guard rule != .off else { return nil }
        return writable && level == .edit && rule != .read ? .edit : .read
    }
}

public struct CalendarEvent: Equatable, Sendable {
    public struct Guest: Equatable, Sendable {
        public let name: String?
        public let address: String?
        /// accepted, declined, maybe, no reply or unknown.
        public let response: String
    }

    public var id: String
    public var calendarID: String
    public var calendar: String
    public var title: String
    public var start: Date
    public var end: Date
    public var allDay: Bool
    public var location: String?
    public var notes: String?
    public var repeats: Bool
    /// Everyone invited besides the owner; empty for a personal event.
    public var guests: [Guest]
    public var writable: Bool

    func validateCurrent(_ current: CalendarEvent?) throws {
        guard self == current else { throw RelayError.eventChanged }
    }
}

/// What an agent asks to set on an event; nil leaves a field as it is.
public struct EventFields: Equatable, Sendable {
    public var title: String?
    public var start: Date?
    public var end: Date?
    public var allDay: Bool?
    public var location: String?
    public var notes: String?
}

/// The owner's calendars. The app's implementation is EventKit; tests use a fake.
@MainActor
public protocol CalendarStore {
    func calendars() throws -> [CalendarInfo]
    func defaultCalendarID() throws -> String?
    func events(from start: Date, to end: Date) throws -> [CalendarEvent]
    func event(id: String) throws -> CalendarEvent?
    /// A new event in `calendarID`, or the owner's default calendar.
    func create(_ fields: EventFields, in calendarID: String?) throws -> CalendarEvent
    func update(expected: CalendarEvent, with fields: EventFields) throws -> CalendarEvent
    func delete(expected: CalendarEvent) throws
}

extension CalendarStore {
    public func defaultCalendarID() throws -> String? { nil }
}

@MainActor
public final class EventKitCalendar: CalendarStore {
    /// Made after access is granted: a store made before keeps seeing nothing.
    private var cached: EKEventStore?

    public init() {}

    nonisolated public static var hasAccess: Bool { EKEventStore.authorizationStatus(for: .event) == .fullAccess }
    /// Whether macOS can still ask the owner; once they've answered, only Settings can change it.
    public static var canAsk: Bool { EKEventStore.authorizationStatus(for: .event) == .notDetermined }

    public static func requestAccess() async -> Bool {
        (try? await EKEventStore().requestFullAccessToEvents()) ?? false
    }

    private func store() throws(RelayError) -> EKEventStore {
        guard Self.hasAccess else { throw .noCalendarAccess }
        if let cached { return cached }
        let store = EKEventStore()
        cached = store
        return store
    }

    public func defaultCalendarID() throws -> String? {
        try store().defaultCalendarForNewEvents?.calendarIdentifier
    }

    @concurrent public static func options() async throws -> [CalendarInfo] {
        guard hasAccess else { throw RelayError.noCalendarAccess }
        return EKEventStore().calendars(for: .event).map {
            CalendarInfo(id: $0.calendarIdentifier, title: $0.title, account: $0.source?.title ?? "",
                writable: $0.allowsContentModifications)
        }
    }

    public func calendars() throws -> [CalendarInfo] {
        try store().calendars(for: .event).map {
            CalendarInfo(
                id: $0.calendarIdentifier, title: $0.title, account: $0.source?.title ?? "",
                writable: $0.allowsContentModifications)
        }
    }

    public func events(from start: Date, to end: Date) throws -> [CalendarEvent] {
        let store = try store()
        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: nil)
        return store.events(matching: predicate).map(Self.event)
    }

    static func occurrenceID(_ series: String, start: Date) -> String {
        "occ:\(start.timeIntervalSince1970.bitPattern):\(series)"
    }

    static func occurrenceStart(_ id: String) -> Date? {
        let parts = id.split(separator: ":", maxSplits: 2)
        guard parts.count == 3, parts[0] == "occ", let bits = UInt64(parts[1]) else { return nil }
        let seconds = Double(bitPattern: bits)
        guard seconds.isFinite, abs(seconds) < 253_402_300_800 else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    public func event(id: String) throws -> CalendarEvent? {
        if id.hasPrefix("occ:") {
            guard let start = Self.occurrenceStart(id) else { return nil }
            return try events(from: start.addingTimeInterval(-1), to: start.addingTimeInterval(1))
                .first { $0.id == id }
        }
        guard let event = try store().event(withIdentifier: id),
              !event.hasRecurrenceRules, !event.isDetached else { return nil }
        return Self.event(event)
    }

    public func create(_ fields: EventFields, in calendarID: String?) throws -> CalendarEvent {
        let store = try store()
        let event = EKEvent(eventStore: store)
        guard
            let calendar = calendarID.map({ store.calendar(withIdentifier: $0) })
                ?? store.defaultCalendarForNewEvents
        else { throw RelayError("No calendar with that calendar_id.") }
        event.calendar = calendar
        Self.apply(fields, to: event)
        try store.save(event, span: .thisEvent, commit: true)
        return Self.event(event)
    }

    public func update(expected: CalendarEvent, with fields: EventFields) throws -> CalendarEvent {
        let store = try store()
        guard let event = store.event(withIdentifier: expected.id) else { throw RelayError.eventChanged }
        try expected.validateCurrent(Self.event(event))
        Self.apply(fields, to: event)
        try store.save(event, span: .thisEvent, commit: true)
        return Self.event(event)
    }

    public func delete(expected: CalendarEvent) throws {
        let store = try store()
        guard let event = store.event(withIdentifier: expected.id) else { throw RelayError.eventChanged }
        try expected.validateCurrent(Self.event(event))
        try store.remove(event, span: .thisEvent, commit: true)
    }

    private static func apply(_ fields: EventFields, to event: EKEvent) {
        if let title = fields.title { event.title = title }
        if let allDay = fields.allDay { event.isAllDay = allDay }
        if let start = fields.start { event.startDate = start }
        if let end = fields.end { event.endDate = end }
        if let location = fields.location { event.location = location.isEmpty ? nil : location }
        if let notes = fields.notes { event.notes = notes.isEmpty ? nil : notes }
    }

    private static func event(_ event: EKEvent) -> CalendarEvent {
        let series = event.eventIdentifier ?? ""
        let repeats = event.hasRecurrenceRules || event.isDetached
        return CalendarEvent(
            id: repeats ? occurrenceID(series, start: event.startDate) : series, calendarID: event.calendar?.calendarIdentifier ?? "",
            calendar: event.calendar?.title ?? "", title: event.title ?? "", start: event.startDate,
            end: event.endDate, allDay: event.isAllDay, location: event.location, notes: event.notes,
            repeats: repeats,
            guests: guests(of: event),
            writable: event.calendar?.allowsContentModifications ?? false)
    }

    /// Someone else's organizer makes it an invitation: changing it would reply to them.
    private static func guests(of event: EKEvent) -> [CalendarEvent.Guest] {
        let people = (event.attendees ?? []) + [event.organizer].compactMap { $0 }
        var seen = Set<URL>()
        return people.filter { !$0.isCurrentUser && seen.insert($0.url).inserted }.map(guest)
    }

    private static func guest(_ participant: EKParticipant) -> CalendarEvent.Guest {
        let url = participant.url.absoluteString
        let response =
            switch participant.participantStatus {
            case .accepted: "accepted"
            case .declined: "declined"
            case .tentative: "maybe"
            case .pending: "no reply"
            default: "unknown"
            }
        return CalendarEvent.Guest(
            name: participant.name,
            address: url.lowercased().hasPrefix("mailto:") ? String(url.dropFirst(7)) : nil,
            response: response)
    }
}

extension RelayError {
    public static let noCalendarAccess = RelayError(
        "Doorman isn’t allowed to use Calendar on the owner’s Mac. They can allow it in System Settings.")
    static let eventChanged = RelayError("The event changed after the agent asked, so nothing was done.")
    static let noSuchEvent = RelayError("No event with that event_id.")
}

extension EventFields {
    /// As for an email: the title read as a subject, the rest as its body.
    static func hidingProblem(_ title: String, _ location: String?, _ notes: String?) -> String? {
        OutgoingMail.hidingProblem(
            subject: title, body: [location, notes].compactMap { $0 }.joined(separator: "\n"))
    }
}
