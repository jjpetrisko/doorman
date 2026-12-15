import Foundation
import Testing

@testable import DoormanCore

// The Worker's tests read the same fixtures, so the two sides can't drift apart.
private let fixtures = URL(filePath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().appending(path: "fixtures/relay")

private func json(_ name: String) throws -> [JSONValue] {
    try JSONDecoder().decode([JSONValue].self, from: Data(contentsOf: fixtures.appending(path: name)))
}

@Test func decodesEveryHubMessage() throws {
    let decoded = try json("hub-messages.json").map {
        try JSONDecoder().decode(HubMessage.self, from: JSONEncoder().encode($0))
    }
    #expect(
        decoded == [
            .challenge(nonce: "bm9uY2U"),
            .ready(cloudPasswordPresent: false),
            .agentRemoved(id: "0b5e4a3c-1f2d-4e6a-9b8c-7d6e5f4a3b2c"),
            .settingsApplied(7),
            .request(
                id: "r1", op: "mail_search",
                args: .object(["query": .string("invoice"), "limit": .number(20)]), agent: "Claude", agentID: "a1"),
            .pairingRequest(
                PairingRequest(
                    id: "p1", clientName: "Claude", clientDomain: "claude.ai", redirectHost: "claude.ai",
                    loopback: false, codes: [42, 17, 88])),
            .pairingNotice(.someoneElseTried),
            .keyAdded(id: "0b5e4a3c-1f2d-4e6a-9b8c-7d6e5f4a3b2c"),
            .agents([
                AgentSummary(
                    id: "0b5e4a3c-1f2d-4e6a-9b8c-7d6e5f4a3b2c", name: "Hermes", kind: .key, detail: nil,
                    created: Date(timeIntervalSince1970: 1_765_700_000), lastActive: nil),
                AgentSummary(
                    id: "7c1d2e3f-4a5b-4c6d-8e7f-9a0b1c2d3e4f", name: "Claude", kind: .signin,
                    detail: "claude.ai", created: Date(timeIntervalSince1970: 1_765_700_000),
                    lastActive: Date(timeIntervalSince1970: 1_765_703_600)),
            ]),
            .hidden(agent: "Claude"),
            .cloudMail(address: "owner@icloud.com", error: "iCloud refused the password."),
            .approval(
                id: "c-1", agent: "Claude", agentID: "a1",
                item: .email(
                    Approvals.Email(
                        mail: nil, context: "Replying to “Plans” from ana@example.com",
                        built: BuiltMail(
                            to: ["ana@example.com"], cc: [], bcc: ["bo@example.com"], subject: "Lunch",
                            content: "Noon?", sender: "owner@icloud.com", attachments: []),
                        newRecipients: ["bo@example.com"])), expiresAt: Date(timeIntervalSince1970: 1_797_343_200)),
            .approval(
                id: "c-2", agent: "Claude", agentID: "a1",
                item: .event(
                    EventChange(
                        before: CalendarEvent(
                            id: "", calendarID: "", calendar: "Home", title: "Dentist",
                            start: Date(timeIntervalSince1970: 1_797_343_200),
                            end: Date(timeIntervalSince1970: 1_797_346_800), allDay: false,
                            location: "Main St",
                            notes: nil, repeats: false, guests: [], writable: true),
                        after: nil))),
            .approvalResult(id: "c-1", status: .failed("iCloud refused the password.")),
            .cloudCheck(.incoming),
            .calendars("q", []),
            .activity(op: "mail_read", agent: "Claude"),
        ])
}

@Test func encodesEveryMacMessageAsTheWorkerExpects() throws {
    let messages: [MacMessage] = [
        .auth(signature: "c2lnbmF0dXJl"),
        .settings(
            Settings(
                mail: true, mailLevel: .draft, messages: true, redaction: true, timeZone: "America/New_York"), revision: 7),
        .response(id: "r1", result: .success(.object(["folders": .array([])]))),
        .response(id: "r2", result: .failure(RelayError("Mail isn’t set up on this Mac."))),
        .openPairing,
        .pairingDecision(id: "p1", code: 42),
        .pairingDecision(id: "p1", code: nil),
        .signOutEverything,
        .addKey(
            id: "0b5e4a3c-1f2d-4e6a-9b8c-7d6e5f4a3b2c", name: "Hermes",
            hash: "47DEQpj8HBSa-_TImW-5JCeuQeRkm5NMpJWZG3hSuFU"),
        .removeAgent(id: "0b5e4a3c-1f2d-4e6a-9b8c-7d6e5f4a3b2c"),
        .checkCloudMail,
        .listCalendars("0b5e4a3c-1f2d-4e6a-9b8c-7d6e5f4a3b2c"),
        .approvalDecision(id: "c-1", send: true),
    ]
    let encoded = try messages.map {
        try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode($0))
    }
    #expect(encoded == (try json("mac-messages.json")))
}

@Test func cutMarginMatchesTheWorkers() throws {
    let shared = fixtures.deletingLastPathComponent().appending(path: "redaction.json")
    let margin = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: shared))["cut_margin"]?.int
    #expect(margin == Excerpt.redactionMargin)
}

@Test(arguments: [
    (Settings(mail: false, mailLevel: .send), "mail_read", false),
    (Settings(mailLevel: .read), "mail_read", true),
    (Settings(mailLevel: .read), "mail_create_draft", false),
    (Settings(mailLevel: .send), "mail_send", true),
    (Settings(messages: false), "messages_search", false),
    (Settings(messages: true), "messages_search", true),
    (Settings(), "calendar_search_events", true),
    (Settings(), "calendar_create_event", false),
    (Settings(calendarLevel: .edit), "calendar_delete_event", true),
    (Settings(calendar: false, calendarLevel: .edit), "calendar_read_event", false),
    (Settings(mailLevel: .draft, calendarLevel: .edit), "approval_status", true),
])
func settingsAllowOnlyWhatTheOwnerChose(settings: Settings, op: String, allowed: Bool) {
    #expect(settings.allows(op) == allowed)
}

@Test func restoresSavedSettingsAndFailsClosed() {
    let older = Data(#"{"mailLevel":"read","redaction":false}"#.utf8)
    #expect(Settings.restore(from: older) == Settings(mailLevel: .read, messages: true, redaction: false))
    #expect(Settings.restore(from: Data("garbage".utf8)) == .closed)
    #expect(Settings.restore(from: nil) == Settings())
}

@Test func makesServerKeysTheWorkerAccepts() {
    let (secret, hash) = ServerKey.makeSecret()
    #expect(secret.wholeMatch(of: /dmn_[\w-]{43}/) != nil)
    #expect(hash.wholeMatch(of: /[\w-]{43}/) != nil)
    #expect(ServerKey.hash("") == "47DEQpj8HBSa-_TImW-5JCeuQeRkm5NMpJWZG3hSuFU")
    #expect(ServerKey.makeSecret().secret != secret)
}

@Test func foldsRepeatsAndKeepsOnlyRecentActivity() {
    var log = ActivityLog()
    let start = Date(timeIntervalSince1970: 1_765_700_000)
    log.record(.searchedMail, by: "Claude", at: start)
    log.record(.searchedMail, by: "Claude", at: start.addingTimeInterval(60))
    log.record(.searchedMail, by: "Hermes", at: start.addingTimeInterval(120))
    log.record(.searchedMail, by: "Hermes", at: start.addingTimeInterval(120 + ActivityLog.foldWindow))
    #expect(log.entries.map(\.count) == [1, 1, 2])
    #expect(log.entries.last?.summary == "Claude searched your mail (2×)")

    for minute in 0..<(ActivityLog.limit + 5) {
        log.record(
            minute.isMultiple(of: 2) ? .readMail : .readChat, by: "Claude",
            at: start.addingTimeInterval(Double(minute)))
    }
    #expect(log.entries.count == ActivityLog.limit)
    #expect(ActivityLog.action(for: "approval_status") == nil)
}

@Test func messagesLevelGatesWritingAndSendingTexts() {
    let drafting = Settings(messagesLevel: .draft)
    #expect(drafting.allows("messages_read_chat"))
    #expect(drafting.allows("messages_draft"))
    #expect(!drafting.allows("messages_send"))
    #expect(!drafting.allows("approval_status"))
    #expect(Settings(mailLevel: .read, messagesLevel: .send).allows("approval_status"))
}

@MainActor
@Test func disconnectCancelsOnlyTheMatchingAgentEvenWithIdenticalNames() async throws {
    let approvals = Approvals()
    let item = Approvals.Item.email(.init(
        mail: nil, context: nil, built: BuiltMail(to: [], cc: [], bcc: [], subject: "Test",
        content: "Test", sender: "me@example.com"), newRecipients: []))
    approvals.updateAgents(["one", "two"])
    func submit(_ id: String) throws -> String {
        try Approvals.$agentID.withValue(id) { try approvals.submit(item, agent: "Same name") }
    }
    let one = try submit("one")
    let two = try submit("two")
    approvals.updateAgents(["two"])
    #expect(approvals.status(of: one) == .denied)
    #expect(approvals.status(of: two) == .pending)
    #expect(throws: RelayError.self) { try submit("one") }
    await approvals.approve(one) { _ in .sent }
    #expect(approvals.status(of: one) == .denied)
}

@Test func validatesKeyLabelsAgainstTheWorkerLimit() {
    #expect(!ServerKey.validName("  "))
    #expect(ServerKey.validName(String(repeating: "🎧", count: 30)))
    #expect(!ServerKey.validName(String(repeating: "🎧", count: 31)))
}

@Test func reconnectRequestsOutstandingResultsAndDecodesUncertainty() throws {
    let message = MacMessage.settings(Settings(), revision: 4, resume: ["c-1"])
    let json = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(message))
    #expect(json["resume"] == .array(["c-1"]))
    let reply = #"{"type":"approval_result","id":"c-1","status":"unconfirmed"}"#
    let decoded = try JSONDecoder().decode(HubMessage.self, from: Data(reply.utf8))
    #expect(decoded == .approvalResult(id: "c-1", status: .unconfirmed))
}

@Test func localRouteHonorsCloudSelection() {
    var settings = Settings(mailLevel: .send, calendarLevel: .edit)
    let local = ["mail_search", "mail_send", "calendar_read_event", "calendar_delete_event"]
    #expect(local.allSatisfy(settings.allowsLocal))
    settings.cloudMail = true
    #expect(!local.contains(where: settings.allowsLocal))
    #expect(settings.allowsLocal("messages_search"))
    settings.paused = true
    #expect(!settings.allowsLocal("messages_search"))
}

@Test func cardSendsDoNotImplyOwnerApproval() {
    #expect(ActivityLog.action(for: "mail_send_draft") == .sentWithoutAsking)
}

@Test func launchesOnlyTheLocalAppNeededBeforeDispatch() {
    var settings = Settings(mailLevel: .send, messagesLevel: .send)
    #expect(settings.scriptApp(for: "mail_create_draft") == .mail)
    #expect(settings.scriptApp(for: "mail_update_draft") == .mail)
    #expect(settings.scriptApp(for: "mail_send") == .mail)
    #expect(settings.scriptApp(for: "mail_send_draft") == nil)
    #expect(settings.scriptApp(for: "messages_send") == nil)
    #expect(settings.scriptApp(for: "messages_draft") == nil)
    #expect(settings.scriptApp(for: "mail_unknown") == nil)
    settings.mailApproval = false
    settings.messagesApproval = false
    #expect(settings.scriptApp(for: "mail_send_draft") == .mail)
    #expect(settings.scriptApp(for: "messages_send") == .messages)
    settings.cloudMail = true
    #expect(settings.scriptApp(for: "mail_send") == nil)
    settings.paused = true
    #expect(settings.scriptApp(for: "messages_send") == nil)
}

@Test func olderConnectorsCannotIgnoreCalendarExclusions() throws {
    var settings = Settings()
    settings.calendarRules = ["work": .off]
    let data = try JSONEncoder().encode(MacMessage.settings(settings, revision: 9))
    let wire = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(wire["scopedCalendar"] as? Bool == true)
    let legacy = try #require(wire["settings"] as? [String: Any])
    #expect(legacy["calendar"] as? Bool == false)
    #expect((legacy["calendarRules"] as? [String: String])?["work"] == "off")
}

@Test func localMailReadsLaunchMailOnlyWithAccess() {
    for op in ["mail_list_folders", "mail_search", "mail_read", "mail_read_thread", "mail_get_attachment"] {
        var settings = Settings(mailLevel: .read)
        #expect(settings.scriptApp(for: op) == .mail)
        settings.cloudMail = true
        #expect(settings.scriptApp(for: op) == nil)
        settings.cloudMail = false
        settings.paused = true
        #expect(settings.scriptApp(for: op) == nil)
        settings.paused = false
        settings.mail = false
        #expect(settings.scriptApp(for: op) == nil)
    }
}

@Test func olderConnectorsDoNotConfirmRemoval() throws {
    let message = try JSONDecoder().decode(HubMessage.self, from: Data(#"{"type":"ready"}"#.utf8))
    #expect(message == .ready(cloudPasswordPresent: nil))
}
