import Foundation

/// A change to one of the owner's own events, waiting for their approval.
public struct EventChange: Equatable, Sendable {
    /// The event as it was when the agent asked; nothing is done if it has changed since.
    public let before: CalendarEvent
    /// The event as it would be; nil to delete it.
    public let after: CalendarEvent?

    public init(before: CalendarEvent, after: CalendarEvent?) {
        self.before = before
        self.after = after
    }
}

/// Reads the calendar and adds, changes and deletes events. Agents change the events they added
/// freely; the owner's own events change only with their approval unless they let agents decide,
/// and events with guests or repeats never change.
@MainActor
public final class CalendarActions {
    public nonisolated static let operations: [String: CalendarLevel] = [
        "calendar_list_calendars": .read, "calendar_search_events": .read, "calendar_read_event": .read,
        "calendar_create_event": .edit, "calendar_update_event": .edit, "calendar_delete_event": .edit,
    ]
    nonisolated static let pageLimit = 50
    nonisolated static let maxSpan: TimeInterval = 366 * 86_400
    nonisolated static let maxNotes = 10_000

    public var rules: [String: CalendarRule] = [:]
    private let store: any CalendarStore
    public let approvals: Approvals
    /// The ids of events agents added, which they may change without asking.
    public var added: Set<String> {
        didSet { addedChanged(added) }
    }
    private let addedChanged: (Set<String>) -> Void

    public init(
        store: any CalendarStore, approvals: Approvals, added: Set<String> = [],
        addedChanged: @escaping (Set<String>) -> Void = { _ in }
    ) {
        self.store = store
        self.approvals = approvals
        self.added = added
        self.addedChanged = addedChanged
    }

    public func run(
        op: String, args: JSONValue, level: CalendarLevel, approval: Bool = true,
        timeZone: TimeZone = .current, agent: String = "Your agent"
    ) -> Result<JSONValue, RelayError> {
        guard let required = Self.operations[op] else { return .failure(RelayError("Unknown operation.")) }
        guard level >= required else {
            return .failure(RelayError("The owner hasn’t allowed this on their Mac."))
        }
        let format = EventFormat(zone: timeZone)
        do {
            switch op {
            case "calendar_list_calendars":
                return .success(
                    .object([
                        "calendars": .array(
                            try store.calendars().filter { rules[$0.id] != .off }.map {
                                .object([
                                    "id": .string($0.id), "title": .string($0.title),
                                    "account": .string($0.account), "writable": .bool(level == .edit && $0.writable && rules[$0.id] == nil),
                                ])
                            })
                    ]))
            case "calendar_search_events":
                return .success(try search(args, format))
            case "calendar_read_event":
                let event = try existing(args)
                var json = format.json(event, detail: true)
                let reason = level == .edit ? problem(with: event) : "Calendar access is read-only."
                json["can_change"] = .bool(reason == nil)
                if let reason { json["why_not"] = .string(reason) }
                json["change_needs_approval"] = .bool(reason == nil && !added.contains(event.id) && approval)
                return .success(json)
            case "calendar_create_event":
                return .success(try create(args, format))
            default:
                return .success(try change(op: op, args: args, approval: approval, format, agent: agent))
            }
        } catch let error as RelayError {
            return .failure(error)
        } catch {
            return .failure(RelayError("Calendar couldn’t complete this request."))
        }
    }

    /// Called when the owner approves a change in the approval window.
    public func approve(_ id: String) async {
        await approvals.approve(id) { request in
            guard case .event(let change) = request.item, rules[change.before.calendarID] == nil else { return .failed("Not an event.") }
            do {
                if let after = change.after {
                    _ = try store.update(expected: change.before, with: Self.fields(of: after, since: change.before))
                } else {
                    try store.delete(expected: change.before)
                }
                return .sent
            } catch let error as RelayError where error == .eventChanged {
                return .failed(RelayError.eventChanged.message)
            } catch {
                return .failed("Calendar couldn’t change the event.")
            }
        }
    }

    private func search(_ args: JSONValue, _ format: EventFormat) throws -> JSONValue {
        guard let since = args["since"]?.string.flatMap(format.day),
            let before = args["before"]?.string.flatMap(format.day)
        else { throw RelayError("Give since and before as YYYY-MM-DD.") }
        guard before > since, before.timeIntervalSince(since) <= Self.maxSpan else {
            throw RelayError("before must come after since, and at most a year after it.")
        }
        let calendar = args["calendar_id"]?.string
        let matches = try store.events(from: since, to: before)
            .filter { rules[$0.calendarID] != .off && (calendar == nil || $0.calendarID == calendar) }
            .sorted { ($0.start, $0.title) < ($1.start, $1.title) }
        let offset = max(0, args["cursor"]?.string.flatMap(Int.init) ?? 0)
        let limit = min(max(args["limit"]?.int ?? Self.pageLimit, 1), Self.pageLimit)
        let page = matches.dropFirst(offset).prefix(limit)
        var result: JSONValue = .object(["events": .array(page.map { format.json($0, detail: false) })])
        if offset + page.count < matches.count {
            result["next_cursor"] = .string(String(offset + page.count))
        }
        return result
    }

    private func create(_ args: JSONValue, _ format: EventFormat) throws -> JSONValue {
        var calendarID = args["calendar_id"]?.string
        if calendarID == nil, !rules.isEmpty {
            guard let target = try store.defaultCalendarID() else {
                throw RelayError("Choose a writable calendar_id.")
            }
            calendarID = target
        }
        if let calendarID {
            guard rules[calendarID] != .off, let calendar = try store.calendars().first(where: { $0.id == calendarID }) else {
                throw RelayError("No calendar with that calendar_id.")
            }
            guard rules[calendarID] == nil, calendar.writable else { throw RelayError("Events can’t be added to that calendar.") }
        }
        let fields = try format.fields(args, merging: nil)
        let event = try store.create(fields, in: calendarID)
        added.insert(event.id)
        return format.json(event, detail: false)
    }

    private func change(
        op: String, args: JSONValue, approval: Bool, _ format: EventFormat, agent: String
    ) throws -> JSONValue {
        let event = try existing(args)
        if let problem = problem(with: event) { throw RelayError(problem) }
        var after: CalendarEvent?
        if op == "calendar_update_event" {
            let fields = try format.fields(args, merging: event)
            after = Self.applying(fields, to: event)
        }
        if approval && !added.contains(event.id) {
            let id = try approvals.submit(.event(EventChange(before: event, after: after)), agent: agent)
            return .object([
                "approval_id": .string(id), "status": "pending",
                "message": "Waiting for the owner to approve this change on their Mac.",
            ])
        }
        guard let after else {
            try store.delete(expected: event)
            added.remove(event.id)
            return .object(["status": "deleted"])
        }
        return format.json(try store.update(expected: event, with: Self.fields(of: after, since: event)), detail: false)
    }

    private func existing(_ args: JSONValue) throws -> CalendarEvent {
        guard let id = args["event_id"]?.string, let event = try store.event(id: id), rules[event.calendarID] != .off else {
            throw RelayError.noSuchEvent
        }
        return event
    }

    /// Why agents can't change `event`; nil if they can.
    private func problem(with event: CalendarEvent) -> String? {
        if rules[event.calendarID] != nil { return "This calendar is read-only." }
        if !event.guests.isEmpty {
            return "Events with guests can’t be changed by agents: it would notify the guests."
        }
        if event.repeats { return "Repeating events can’t be changed by agents." }
        if !event.writable { return "This event’s calendar can’t be changed." }
        return nil
    }

    private static func applying(_ fields: EventFields, to event: CalendarEvent) -> CalendarEvent {
        var event = event
        event.title = fields.title ?? event.title
        event.start = fields.start ?? event.start
        event.end = fields.end ?? event.end
        event.allDay = fields.allDay ?? event.allDay
        if let location = fields.location { event.location = location.isEmpty ? nil : location }
        if let notes = fields.notes { event.notes = notes.isEmpty ? nil : notes }
        return event
    }

    private static func fields(of event: CalendarEvent, since old: CalendarEvent) -> EventFields {
        let sameMode = old.allDay == event.allDay
        return EventFields(
            title: old.title == event.title ? nil : event.title,
            start: sameMode && old.start == event.start ? nil : event.start,
            end: sameMode && old.end == event.end ? nil : event.end,
            allDay: sameMode ? nil : event.allDay,
            location: old.location == event.location ? nil : (event.location ?? ""),
            notes: old.notes == event.notes ? nil : (event.notes ?? ""))
    }
}

/// Event times as agents read and write them: in the owner's time zone, all-day events as dates
/// with the last day as their end.
struct EventFormat {
    let zone: TimeZone

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar
    }

    func json(_ event: CalendarEvent, detail: Bool) -> JSONValue {
        var json: JSONValue = .object([
            "id": .string(event.id), "calendar_id": .string(event.calendarID),
            "calendar": .string(event.calendar),
            "title": .string(event.title), "all_day": .bool(event.allDay),
            "start": .string(event.allDay ? day(event.start) : time(event.start)),
            "end": .string(event.allDay ? day(event.end.addingTimeInterval(-1)) : time(event.end)),
        ])
        if let location = event.location, !location.isEmpty { json["location"] = .string(location) }
        if event.repeats { json["repeats"] = true }
        if detail {
            if let notes = event.notes, !notes.isEmpty {
                let excerpt = Excerpt.cut(notes, to: CalendarActions.maxNotes)
                json["notes"] = .string(excerpt.text)
                if excerpt.cut { json["notes_truncated"] = true }
            }
            json["guests"] = .array(
                event.guests.map { guest in
                    var json: JSONValue = .object(["response": .string(guest.response)])
                    if let name = guest.name { json["name"] = .string(name) }
                    if let address = guest.address { json["address"] = .string(address) }
                    return json
                })
        } else if !event.guests.isEmpty {
            json["has_guests"] = true
        }
        return json
    }

    func time(_ date: Date) -> String {
        date.formatted(
            Date.ISO8601FormatStyle(timeZone: zone).year().month().day().time(
                includingFractionalSeconds: false
            ).timeZone(separator: .colon))
    }

    func day(_ date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle(timeZone: zone).year().month().day())
    }

    /// The start of a YYYY-MM-DD day.
    func day(_ text: String) -> Date? {
        guard case (let date, true)? = moment(text) else { return nil }
        return date
    }

    /// A date or time as agents write them, and whether it was only a date.
    func moment(_ text: String) -> (Date, Bool)? {
        guard
            let match = text.wholeMatch(
                of: /(\d{4})-(\d{2})-(\d{2})(?:T(\d{2}):(\d{2})(?::(\d{2}))?(Z|[+-]\d{2}:\d{2})?)?/)
        else { return nil }
        var parts = DateComponents(
            year: Int(match.1), month: Int(match.2), day: Int(match.3),
            hour: match.4.flatMap { Int($0) } ?? 0,
            minute: match.5.flatMap { Int($0) } ?? 0, second: match.6.flatMap { Int($0) } ?? 0)
        var calendar = calendar
        if let offset = match.7, offset != "Z" {
            let hours = Int(offset.dropFirst().prefix(2)) ?? 99, minutes = Int(offset.suffix(2)) ?? 99
            guard hours <= 18, minutes < 60,
                let zone = TimeZone(
                    secondsFromGMT: (offset.hasPrefix("-") ? -1 : 1) * (hours * 3600 + minutes * 60))
            else { return nil }
            calendar.timeZone = zone
        } else if match.7 == "Z" {
            calendar.timeZone = .gmt
        }
        parts.timeZone = calendar.timeZone
        guard parts.isValidDate(in: calendar), let date = calendar.date(from: parts) else { return nil }
        return (date, match.4 == nil)
    }

    /// The fields an agent gave, checked against the event they change, if any.
    func fields(_ args: JSONValue, merging event: CalendarEvent?) throws -> EventFields {
        var fields = EventFields()
        if let title = args["title"]?.string {
            fields.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !fields.title!.isEmpty else { throw RelayError("Give the event a title.") }
        } else if event == nil {
            throw RelayError("Give the event a title.")
        }
        fields.location = args["location"]?.string
        fields.notes = args["notes"]?.string
        if let problem = EventFields.hidingProblem(fields.title ?? "", fields.location, fields.notes) {
            throw RelayError(problem)
        }
        fields.allDay = args["all_day"]?.bool ?? (event == nil ? false : nil)
        let allDay = fields.allDay ?? event?.allDay ?? false
        func read(_ key: String) throws -> (Date, Bool)? {
            guard let text = args[key]?.string else { return nil }
            guard let moment = moment(text) else {
                throw RelayError("\(key) must be YYYY-MM-DDTHH:MM or YYYY-MM-DD.")
            }
            return moment
        }
        let start = try read("start"), end = try read("end")
        guard event != nil || (start != nil && end != nil) else { throw RelayError("Give start and end.") }
        if allDay {
            // Represent the inclusive last day the same way in previews and in EventKit.
            fields.start = calendar.startOfDay(for: start?.0 ?? event!.start)
            let last = end?.0 ?? event!.end.addingTimeInterval(-1)
            guard let day = calendar.dateInterval(of: .day, for: last), day.start >= fields.start! else {
                throw RelayError("The last day can’t come before the first.")
            }
            fields.end = day.end.addingTimeInterval(-1)
            if let event, event.allDay {
                if start == nil { fields.start = event.start }
                if end == nil { fields.end = event.end }
            }
        } else {
            if start?.1 == true || end?.1 == true {
                throw RelayError("Give times, like 2026-12-15T09:00, or set all_day.")
            }
            if fields.allDay == false, event?.allDay == true, start == nil || end == nil {
                throw RelayError("Give start and end times for an event that’s no longer all day.")
            }
            fields.start = start?.0 ?? event!.start
            fields.end = end?.0 ?? event!.end
            guard fields.end! > fields.start! else { throw RelayError("The event must end after it starts.") }
        }
        guard fields.end!.timeIntervalSince(fields.start!) <= CalendarActions.maxSpan else {
            throw RelayError("Events can last at most a year.")
        }
        return fields
    }
}
