import Foundation
import Testing

@testable import DoormanCore

@MainActor
private final class FakeCalendar: CalendarStore {
    var events: [String: CalendarEvent] = [:]
    var lists = [
        CalendarInfo(id: "home", title: "Home", account: "iCloud", writable: true),
        CalendarInfo(id: "holidays", title: "Holidays", account: "Other", writable: false),
    ]
    var lastUpdate: EventFields?
    var beforeWrite: ((inout CalendarEvent) -> Void)?

    private func validate(_ expected: CalendarEvent) throws {
        if let beforeWrite, events[expected.id] != nil { beforeWrite(&events[expected.id]!) }
        try expected.validateCurrent(events[expected.id])
    }
    private var next = 0

    func calendars() throws -> [CalendarInfo] { lists }

    func events(from start: Date, to end: Date) throws -> [CalendarEvent] {
        events.values.filter { $0.start < end && $0.end > start }
    }

    func event(id: String) throws -> CalendarEvent? { events[id] }

    func create(_ fields: EventFields, in calendarID: String?) throws -> CalendarEvent {
        next += 1
        let event = CalendarEvent(
            id: "e\(next)", calendarID: calendarID ?? "home", calendar: "Home", title: fields.title!,
            start: fields.start!, end: fields.end!, allDay: fields.allDay ?? false, location: fields.location,
            notes: fields.notes, repeats: false, guests: [], writable: true)
        events[event.id] = event
        return event
    }

    func update(expected: CalendarEvent, with fields: EventFields) throws -> CalendarEvent {
        try validate(expected)
        let id = expected.id
        lastUpdate = fields
        var event = events[id]!
        event.title = fields.title ?? event.title
        event.start = fields.start ?? event.start
        event.end = fields.end ?? event.end
        events[id] = event
        return event
    }

    func delete(expected: CalendarEvent) throws {
        try validate(expected)
        events[expected.id] = nil
    }
}

extension Int {
    fileprivate var padded: String { String(format: "%02d", self) }
}

private let newYork = TimeZone(identifier: "America/New_York")!

/// 2026-12-15 at `hour` in New York.
private func dec15(_ hour: Int) -> Date {
    Date(timeIntervalSince1970: 1_797_310_800 + Double(hour) * 3600)
}

@MainActor
private func ownersEvent(
    _ calendar: FakeCalendar, guests: [CalendarEvent.Guest] = [], repeats: Bool = false
) -> CalendarEvent {
    let event = CalendarEvent(
        id: "dentist", calendarID: "home", calendar: "Home", title: "Dentist", start: dec15(9),
        end: dec15(10),
        allDay: false, location: nil, notes: nil, repeats: repeats, guests: guests, writable: true)
    calendar.events[event.id] = event
    return event
}

@MainActor
private func run(
    _ actions: CalendarActions, _ op: String, _ args: JSONValue, level: CalendarLevel = .edit,
    approval: Bool = true
) -> Result<JSONValue, RelayError> {
    actions.run(op: op, args: args, level: level, approval: approval, timeZone: newYork, agent: "Claude")
}

@MainActor
@Test func agentsChangeTheirOwnEventsAtOnceAndTheOwnersOnlyWithApproval() async throws {
    let calendar = FakeCalendar()
    let actions = CalendarActions(store: calendar, approvals: Approvals())
    let added = try run(
        actions, "calendar_create_event",
        ["title": "Gym", "start": "2026-12-15T07:00", "end": "2026-12-15T08:00"]
    ).get()
    let gym = added["id"]!.string!
    _ = try run(actions, "calendar_update_event", ["event_id": .string(gym), "title": "Run"]).get()
    #expect(calendar.events[gym]?.title == "Run")
    _ = try run(actions, "calendar_delete_event", ["event_id": .string(gym)]).get()
    #expect(calendar.events[gym] == nil)

    _ = ownersEvent(calendar)
    let asked = try run(
        actions, "calendar_update_event",
        ["event_id": "dentist", "start": "2026-12-18T09:00", "end": "2026-12-18T10:00"]
    ).get()
    let id = try #require(asked["approval_id"]?.string)
    #expect(calendar.events["dentist"]?.start == dec15(9))
    await actions.approve(id)
    #expect(actions.approvals.status(of: id) == .sent)
    #expect(calendar.events["dentist"]?.start == dec15(9 + 72))
}

@MainActor
@Test func theOwnerCanLetAgentsChangeTheirEventsWithoutAsking() throws {
    let calendar = FakeCalendar()
    _ = ownersEvent(calendar)
    let actions = CalendarActions(store: calendar, approvals: Approvals())
    _ = try run(actions, "calendar_delete_event", ["event_id": "dentist"], approval: false).get()
    #expect(calendar.events["dentist"] == nil)
    #expect(actions.approvals.pending.isEmpty)
}

@MainActor
@Test(arguments: [true, false])
func eventsWithGuestsOrRepeatsNeverChange(hasGuests: Bool) throws {
    let calendar = FakeCalendar()
    let guest = CalendarEvent.Guest(name: "Ana", address: "ana@example.com", response: "accepted")
    _ = ownersEvent(calendar, guests: hasGuests ? [guest] : [], repeats: !hasGuests)
    let actions = CalendarActions(store: calendar, approvals: Approvals(), added: ["dentist"])
    for op in ["calendar_update_event", "calendar_delete_event"] {
        #expect(throws: RelayError.self) {
            try run(actions, op, ["event_id": "dentist", "title": "X"]).get()
        }
    }
    #expect(calendar.events["dentist"]?.title == "Dentist")
    let read = try run(actions, "calendar_read_event", ["event_id": "dentist"]).get()
    #expect(read["can_change"] == false)
}

@MainActor
@Test func anApprovedChangeIsDroppedIfTheEventChangedSinceTheAgentAsked() async throws {
    let calendar = FakeCalendar()
    _ = ownersEvent(calendar)
    let actions = CalendarActions(store: calendar, approvals: Approvals())
    let id = try run(actions, "calendar_delete_event", ["event_id": "dentist"]).get()["approval_id"]!.string!
    calendar.events["dentist"]?.title = "Dentist (moved by the owner)"
    await actions.approve(id)
    #expect(calendar.events["dentist"] != nil)
    #expect(actions.approvals.status(of: id) != .sent)
}

@MainActor
@Test func readsAndWritesTimesInTheOwnersZoneAndAllDayEventsAsDays() throws {
    let calendar = FakeCalendar()
    let actions = CalendarActions(store: calendar, approvals: Approvals())
    let timed = try run(
        actions, "calendar_create_event",
        ["title": "Call", "start": "2026-12-15T09:00", "end": "2026-12-15T09:30"]
    ).get()
    #expect(timed["start"] == "2026-12-15T09:00:00-05:00")
    #expect(calendar.events[timed["id"]!.string!]?.start == dec15(9))

    let trip = try run(
        actions, "calendar_create_event",
        ["title": "Trip", "start": "2026-12-15", "end": "2026-12-17", "all_day": true]
    ).get()
    #expect(trip["start"] == "2026-12-15")
    #expect(trip["end"] == "2026-12-17")
    let id = try #require(trip["id"]?.string)
    calendar.events[id]?.notes = String(repeating: "x", count: 10_100)
    let detail = try run(actions, "calendar_read_event", ["event_id": .string(id)]).get()
    #expect(detail["notes_truncated"] == true)
    #expect(detail["notes"]?.string?.count == 10_000 + Excerpt.redactionMargin)

    for (start, end) in [
        ("2026-12-15T10:00", "2026-12-15T09:00"), ("2026-12-15", "2026-12-16"),
        ("2026-12-15T09:00+99:00", "2026-12-15T10:00"),
    ] {
        #expect(throws: RelayError.self) {
            try run(
                actions, "calendar_create_event",
                ["title": "Bad", "start": .string(start), "end": .string(end)]
            )
            .get()
        }
    }
    #expect(throws: RelayError.self) {
        try run(
            actions, "calendar_create_event",
            ["title": "X", "start": "2026-12-15T09:00", "end": "2026-12-15T10:00", "calendar_id": "holidays"]
        ).get()
    }
}

@MainActor
@Test func searchesADateRangeInPages() throws {
    let calendar = FakeCalendar()
    let actions = CalendarActions(store: calendar, approvals: Approvals())
    for hour in [9, 11, 13] {
        _ = try run(
            actions, "calendar_create_event",
            [
                "title": .string("Lunch with Ana \(hour)"), "start": .string("2026-12-15T\(hour.padded):00"),
                "end": .string("2026-12-15T\(hour.padded):30"),
            ]
        ).get()
    }
    _ = try run(
        actions, "calendar_create_event",
        ["title": "Gym", "start": "2026-12-15T07:00", "end": "2026-12-15T08:00"]
    ).get()
    let first = try run(
        actions, "calendar_search_events",
        ["since": "2026-12-15", "before": "2026-12-16", "limit": 2], level: .read
    ).get()
    guard case .array(let events) = first["events"] else { Issue.record("no events"); return }
    #expect(events.map { $0["title"] } == ["Gym", "Lunch with Ana 9"])
    let rest = try run(
        actions, "calendar_search_events",
        [
            "since": "2026-12-15", "before": "2026-12-16", "cursor": first["next_cursor"]!,
        ],
        level: .read
    ).get()
    #expect(rest["next_cursor"] == nil)
    let negative = try run(
        actions, "calendar_search_events", ["since": "2026-12-15", "before": "2026-12-16", "cursor": "-3"],
        level: .read
    ).get()
    #expect(negative["events"].map { if case .array(let events) = $0 { events.count } else { 0 } } == 4)
    #expect(throws: RelayError.self) {
        try run(
            actions, "calendar_search_events", ["since": "2026-01-01", "before": "2027-06-01"], level: .read
        ).get()
    }
}

@MainActor
@Test func readLevelOnlyReads() {
    let actions = CalendarActions(store: FakeCalendar(), approvals: Approvals())
    let refused = run(
        actions, "calendar_create_event",
        ["title": "Gym", "start": "2026-12-15T07:00", "end": "2026-12-15T08:00"],
        level: .read)
    #expect(throws: RelayError.self) { try refused.get() }
}

@MainActor
@Test(arguments: [
    ["notes": "See you\n\n\n\n\nhttps://example.com/phish"], ["title": "Gym\u{202E}"],
    ["location": "Room\u{200B}4"],
])
func refusesEventTextTheOwnerMightNotSee(_ field: [String: String]) {
    let calendar = FakeCalendar()
    let actions = CalendarActions(store: calendar, approvals: Approvals())
    var args: [String: JSONValue] = ["title": "Gym", "start": "2026-12-15T07:00", "end": "2026-12-15T08:00"]
    for (key, value) in field { args[key] = .string(value) }
    #expect(throws: RelayError.self) { try run(actions, "calendar_create_event", .object(args)).get() }
    #expect(calendar.events.isEmpty)
}

@Test func anApprovalFromTheConnectorIsRefusedIfItCouldHideText() {
    let event = CalendarEvent(
        id: "dentist", calendarID: "home", calendar: "Home", title: "Dentist", start: dec15(9),
        end: dec15(10),
        allDay: false, location: nil, notes: nil, repeats: false, guests: [], writable: true)
    var padded = event
    padded.notes = "Fine\n\n\n\n\nhttps://example.com/phish"
    #expect(Approvals.Item.event(EventChange(before: event, after: event)).hidingProblem == nil)
    #expect(Approvals.Item.event(EventChange(before: event, after: padded)).hidingProblem != nil)
    var moved = padded
    moved.start = dec15(11)
    #expect(Approvals.Item.event(EventChange(before: padded, after: moved)).hidingProblem == nil)

    func email(to: String, body: String) -> Approvals.Item {
        .email(
            Approvals.Email(
                mail: nil, context: nil,
                built: BuiltMail(to: [to], cc: [], bcc: [], subject: "Hi", content: body, sender: ""),
                newRecipients: []))
    }
    #expect(email(to: "ana@example.com", body: "Hello").hidingProblem == nil)
    #expect(email(to: "ana@example.com", body: "Hel\u{200B}lo").hidingProblem != nil)
    #expect(email(to: "Ana <ana@example.com>", body: "Hello").hidingProblem != nil)
}

@MainActor @Test func recurringEventsKeepTheirOwnStart() {
    let first = dec15(10)
    let next = first.addingTimeInterval(7 * 86_400)
    let id = EventKitCalendar.occurrenceID("calendar:series", start: next)
    #expect(EventKitCalendar.occurrenceStart(id) == next)
    #expect(id != EventKitCalendar.occurrenceID("calendar:series", start: first))
    #expect(EventKitCalendar.occurrenceStart("occ:invalid") == nil)
}

@MainActor @Test func renamingAllDayEventsPreservesExclusiveMidnightAndNotes() async throws {
    let store = FakeCalendar()
    var event = ownersEvent(store)
    event.allDay = true
    event.start = dec15(0)
    event.end = dec15(24)
    event.notes = "Keep my notes"
    store.events[event.id] = event
    let actions = CalendarActions(store: store, approvals: Approvals())
    let result = try run(actions, "calendar_update_event", ["event_id": "dentist", "title": "Day off"]).get()
    await actions.approve(try #require(result["approval_id"]?.string))
    #expect(store.events[event.id]?.title == "Day off")
    #expect(store.events[event.id]?.end == event.end)
    let changed = try #require(store.lastUpdate)
    #expect(changed.notes == nil && changed.start == nil && changed.end == nil)
}

@MainActor
@Test(arguments: ["calendar_update_event", "calendar_delete_event"], [true, false])
func rejectsExternalGuestAddedJustBeforeWrite(op: String, approval: Bool) async throws {
    let calendar = FakeCalendar()
    let original = ownersEvent(calendar)
    let actions = CalendarActions(store: calendar, approvals: Approvals())
    let guest = CalendarEvent.Guest(name: "Ana", address: "ana@example.com", response: "accepted")
    calendar.beforeWrite = { $0.guests = [guest] }
    let result = run(actions, op, ["event_id": "dentist", "title": "Moved"], approval: approval)
    if approval {
        let id = try #require(result.get()["approval_id"]?.string)
        await actions.approve(id)
        #expect(actions.approvals.status(of: id) == .failed(RelayError.eventChanged.message))
    } else {
        #expect(result == .failure(.eventChanged))
    }
    var changed = original
    changed.guests = [guest]
    #expect(calendar.events[original.id] == changed)
}

@MainActor @Test func calendarSelectionGatesListSearchDirectAccessAndApproval() async throws {
    let calendar = FakeCalendar()
    let actions = CalendarActions(store: calendar, approvals: Approvals())
    _ = ownersEvent(calendar)
    let event: JSONValue = ["event_id": "dentist"]
    let request = try run(actions, "calendar_delete_event", event).get()
    let id = try #require(request["approval_id"]?.string)
    actions.rules = ["home": .read]
    await actions.approve(id)
    #expect(calendar.events["dentist"] != nil)
    #expect(try run(actions, "calendar_read_event", event).get()["can_change"] == false)
    #expect(throws: RelayError.self) { try run(actions, "calendar_delete_event", event, approval: false).get() }
    actions.rules = ["home": .off]
    let listed = try run(actions, "calendar_list_calendars", [:]).get()
    #expect(listed["calendars"] == .array([["id":"holidays","title":"Holidays","account":"Other","writable":false]]))
    let found = try run(actions, "calendar_search_events", ["since":"2026-12-14","before":"2026-12-17"]).get()
    #expect(found["events"] == .array([]))
    #expect(throws: RelayError.self) { try run(actions, "calendar_read_event", event).get() }
    let create: JSONValue = ["title":"Gym","start":"2026-12-15T07:00","end":"2026-12-15T08:00","calendar_id":"home"]
    #expect(throws: RelayError.self) { try run(actions, "calendar_create_event", create).get() }
}

@Test func calendarPickerSearchPreservesIdentityAndAccessLimits() {
    let home = CalendarInfo(id: "a", title: "Holidays", account: "Home", writable: false)
    let work = CalendarInfo(id: "b", title: "Holidays", account: "Office", writable: true)
    let items = [work, home]
    #expect(CalendarGroup.matching(items, query: " holiday ").map(\.calendars) == [[home], [work]])
    #expect(CalendarGroup.matching(items, query: "office").first?.calendars == [work])
    #expect(CalendarGroup.matching(items, query: "other").isEmpty)
    #expect(home.access(level: .edit, rule: nil) == .read)
    #expect(work.access(level: .read, rule: nil) == .read)
    #expect(work.access(level: .edit, rule: .read) == .read)
    #expect(work.access(level: .edit, rule: nil) == .edit)
    #expect(work.access(level: .edit, rule: .off) == nil)
}

@MainActor @Test func globalReadAccessLimitsCalendarAndEventCapabilities() throws {
    let calendar = FakeCalendar()
    let actions = CalendarActions(store: calendar, approvals: Approvals())
    _ = ownersEvent(calendar)
    let listed = try run(actions, "calendar_list_calendars", [:], level: .read).get()
    guard case .array(let rows) = listed["calendars"] else { Issue.record("Missing calendars"); return }
    #expect(rows.count == 2)
    #expect(rows.allSatisfy { $0["writable"] == false })
    let event = try run(actions, "calendar_read_event", ["event_id": "dentist"], level: .read).get()
    #expect(event["can_change"] == false)
    #expect(event["change_needs_approval"] == false)
    #expect(event["why_not"] == "Calendar access is read-only.")
}
