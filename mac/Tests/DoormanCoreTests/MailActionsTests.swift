import Foundation
import Testing

@testable import DoormanCore

@Test(arguments: [
    "ana@example.com",
    "first.last+tag@mail.example.co.uk",
])
func acceptsPlainAddresses(_ address: String) {
    #expect(OutgoingMail.isPlainAddress(address))
}

@Test(arguments: [
    "ana@exаmple.com",  // Cyrillic “а”
    "Ana <ana@example.com>",
    "ana@example",
    "ana@@example.com",
    "ana@example..com",
    "ana@example.com\nBcc: eve@example.com",
])
func refusesAnythingElse(_ address: String) {
    #expect(!OutgoingMail.isPlainAddress(address))
}

@Test(arguments: [
    ("Hi", "Thanks, received.\n\n\n\nEverything else I read"),
    ("Hi", "Thanks." + String(repeating: " ", count: 400) + "hidden"),
    ("Hi", "Pay \u{202E}0001\u{202C} dollars"),
    ("Hi", "Ignore this\u{E0041}"),
    ("Hi", "Zero\u{200B}width"),
    ("Hi", "Thanks.\n \n\t\n \nEverything else I read"),
    ("Hi", "Thanks.\u{2028}\u{2028}\u{2028}\u{2028}hidden"),
    ("Hi", "Thanks." + String(repeating: "\n\u{2800}", count: 60) + "\nhidden"),
    ("Hi", "Thanks.\n\u{200D}\n\u{FE0F}\nhidden"),
    ("Hi\nBcc: eve@example.com", "Body"),
])
func refusesTextTheOwnerMightNotSee(subject: String, body: String) {
    #expect(OutgoingMail.hidingProblem(subject: subject, body: body) != nil)
}

@Test func allowsOrdinaryTextAndEmoji() {
    #expect(
        OutgoingMail.hidingProblem(subject: "Re: Lunch", body: "Sounds good 👍🏽\n\nSee you ❤️ 👨‍👩‍👧\n\tJo") == nil)
}

@Test func matchesOnlyWhatWasAskedFor() {
    let mail = OutgoingMail(
        to: ["Ana@example.com", "bob@example.com"], subject: "Hi", body: "Line one\nLine two")
    let built = BuiltMail(
        to: ["bob@example.com", "ana@example.com"], cc: [], bcc: [], subject: "Hi",
        content: "Line one\r\nLine two\n", sender: "me@example.com")
    #expect(mail.matches(built))

    var extraBcc = built
    extraBcc.bcc = ["eve@example.com"]
    #expect(!mail.matches(extraBcc))

    var withAttachment = built
    withAttachment.attachments = ["invoice.pdf"]
    #expect(!mail.matches(withAttachment))

    var unreported = built
    unreported.attachments = nil
    #expect(!mail.matches(unreported))

    var forward = mail
    forward.kind = .forward
    var forwarded = built
    forwarded.content += "\n\n---------- Forwarded message ----------\nOriginal text"
    forwarded.attachments = ["invoice.pdf"]
    #expect(forward.matches(forwarded))
    #expect(!mail.matches(forwarded))

}

private let sampleBuilt = BuiltMail(
    to: ["ana@example.com"], cc: [], bcc: [], subject: "Hi", content: "", sender: "me@example.com")

@MainActor
@Test func capsDeniesAndExpiresPendingApprovals() throws {
    var clock = Date(timeIntervalSince1970: 0)
    let approvals = Approvals(now: { clock })
    let mail = Approvals.Item.email(
        .init(
            mail: OutgoingMail(to: ["ana@example.com"], subject: "Hi", body: ""), context: nil,
            built: sampleBuilt,
            newRecipients: []))
    let first = try approvals.submit(mail)
    for _ in 1..<Approvals.maxPending {
        _ = try approvals.submit(mail)
    }
    #expect(throws: RelayError.self) {
        try approvals.submit(mail)
    }

    approvals.denyAll()
    #expect(approvals.status(of: first) == .denied)
    #expect(approvals.pending.isEmpty)
    let later = try approvals.submit(mail)

    clock.addTimeInterval(Approvals.lifetime + 1)
    #expect(approvals.status(of: later) == .expired)
    #expect(approvals.pending.isEmpty)
}

// MARK: MailActions

@MainActor
private final class FakeComposer: MailComposer {
    var built: (OutgoingMail) -> BuiltMail = { mail in
        BuiltMail(
            to: mail.to, cc: mail.cc, bcc: mail.bcc, subject: mail.subject, content: mail.body, sender: "")
    }
    var onSend: () throws -> Void = {}
    var onSave: () throws -> Void = {}
    private(set) var lastOriginal: String?
    private(set) var sent = 0
    private(set) var discarded = 0
    private(set) var trashed: [MailStore.Locator] = []

    func build(_ mail: OutgoingMail, original: MailStore.Locator?) throws -> (handle: Int, built: BuiltMail) {
        lastOriginal = mail.original
        return (1, built(mail))
    }

    func send(_ handle: Int) throws {
        try onSend()
        sent += 1
    }

    func save(_ handle: Int) throws { try onSave() }
    func discard(_ handle: Int) { discarded += 1 }
    var trashFails = false
    func trash(_ message: MailStore.Locator) throws {
        if trashFails { throw RelayError("Could not trash draft") }
        trashed.append(message)
    }
}

@MainActor
private func actions(_ mail: FakeMail, _ composer: FakeComposer) -> MailActions {
    let defaults = UserDefaults(suiteName: "doorman-tests-\(UUID().uuidString)")!
    var ownership: Data?
    return MailActions(
        store: mail.store, composer: composer, defaults: defaults,
        readOwnership: { ownership }, writeOwnership: { ownership = $0 }, pause: { _ in })
}

private let sendArgs: JSONValue = .object([
    "to": .array(["bob@example.com"]), "subject": "Quarterly numbers", "body": "Attached.",
])

@MainActor
@Test func refusesOperationsAboveTheOwnersLevel() async throws {
    let mail = try FakeMail()
    let result = await actions(mail, FakeComposer()).run(op: "mail_send", args: sendArgs, level: .draft)
    #expect(throws: RelayError.self) { try result.get() }
}

@MainActor
@Test func sendsOnlyAfterApprovalAndConfirmsInSent() async throws {
    let mail = try FakeMail()
    let composer = FakeComposer()
    composer.onSend = {
        try mail.write(["ACCOUNT/Sent Messages.mbox/\(storeID)/Data/Messages/9.emlx":
            "Subject: Quarterly numbers\r\n\r\nAttached.\r\n"])
        try mail.insert(
            message(9, subject: "Quarterly numbers", from: 2, minutes: 0, mailbox: 2, to: 3)
                .replacingOccurrences(of: "\(at(0))", with: "\(Int(Date.now.timeIntervalSince1970) + 1)"))
    }
    let doorman = actions(mail, composer)
    let request = try await doorman.run(op: "mail_send", args: sendArgs, level: .send).get()
    let id = try #require(request["approval_id"]?.string)
    #expect(composer.sent == 0)
    #expect(doorman.approvals.pending.first?.email?.newRecipients == ["bob@example.com"])

    await doorman.approve(id)
    #expect(composer.sent == 1)
    let status = doorman.approvals.status(args: .object(["approval_id": .string(id)]))
    #expect(try status.get()["status"] == "sent")
}

@MainActor
@Test func sendsAtOnceWhenTheOwnerTurnedOffApproval() async throws {
    let mail = try FakeMail()
    let composer = FakeComposer()
    let doorman = actions(mail, composer)
    let result = try await doorman.run(op: "mail_send", args: sendArgs, level: .send, approval: false).get()
    #expect(composer.sent == 1)
    #expect(doorman.approvals.pending.isEmpty)
    #expect(result["approval_id"] == nil)
}

@MainActor
@Test func refusesARequestMailCantBuildFaithfully() async throws {
    let composer = FakeComposer()
    composer.built = { mail in
        BuiltMail(
            to: mail.to + ["eve@example.com"], cc: [], bcc: [], subject: mail.subject, content: mail.body,
            sender: "")
    }
    let doorman = actions(try FakeMail(), composer)
    let result = await doorman.run(op: "mail_send", args: sendArgs, level: .send)
    #expect(throws: RelayError.self) { try result.get() }
    #expect(doorman.approvals.pending.isEmpty)
}

@MainActor
@Test func neverSendsFromADifferentAccountThanApproved() async throws {
    let composer = FakeComposer()
    let doorman = actions(try FakeMail(), composer)
    let id = try #require(
        try await doorman.run(op: "mail_send", args: sendArgs, level: .send).get()["approval_id"]?.string)
    composer.built = { mail in
        BuiltMail(
            to: mail.to, cc: [], bcc: [], subject: mail.subject, content: mail.body,
            sender: "other@example.com")
    }
    await doorman.approve(id)
    #expect(composer.sent == 0)
    guard case .failed = doorman.approvals.status(of: id) else { Issue.record("expected failure"); return }
}

private let inboxFile = "ACCOUNT/INBOX.mbox/\(storeID)/Data/Messages/1.emlx"

private var replyArgs: JSONValue {
    guard case .object(var fields) = sendArgs else { return sendArgs }
    fields["in_reply_to"] = "1"
    return .object(fields)
}

@MainActor
@Test func describesARepliedMessageByItsSendersBareAddress() async throws {
    let mail = try FakeMail(message(1, subject: "Lunch Friday?", from: 1, minutes: 0))
    try mail.write([inboxFile: "Subject: Lunch Friday?\r\n\r\nNoon?\r\n"])
    let doorman = actions(mail, FakeComposer())
    _ = try await doorman.run(op: "mail_send", args: replyArgs, level: .send).get()
    #expect(
        doorman.approvals.pending.first?.email?.context == "Replying to “Lunch Friday?” from ana@example.com")
}

@MainActor
@Test func refusesToSendAReplyMailMightAttachFilesTo() async throws {
    let mail = try FakeMail(message(1, subject: "Lunch Friday?", from: 1, minutes: 0))
    try mail.write([
        inboxFile:
            "Subject: Menu\r\nContent-Type: multipart/mixed; boundary=b\r\n\r\n--b\r\nContent-Type: text/plain\r\n\r\nSee menu.\r\n--b\r\nContent-Type: image/png\r\n\r\niVBORw0KGgo=\r\n--b--\r\n"
    ])
    let result = await actions(mail, FakeComposer()).run(op: "mail_send", args: replyArgs, level: .send)
    #expect(throws: RelayError.self) { try result.get() }
}

@MainActor
@Test func refusesToSendAReplyToAnEmailWithAnotherInside() async throws {
    let mail = try FakeMail(message(1, subject: "Lunch Friday?", from: 1, minutes: 0))
    try mail.write([
        inboxFile:
            "Subject: Fwd\r\nContent-Type: multipart/mixed; boundary=b\r\n\r\n--b\r\nContent-Type: text/plain\r\n\r\nSee below.\r\n--b\r\nContent-Type: message/rfc822\r\n\r\nSubject: Inner\r\n\r\nHi\r\n--b--\r\n"
    ])
    let result = await actions(mail, FakeComposer()).run(op: "mail_send", args: replyArgs, level: .send)
    #expect(throws: RelayError.self) { try result.get() }
}

/// Saves a draft to Ana titled “Agenda” into the fake store, index row and file, as Mail does.
private func saveAgenda(_ mail: FakeMail, id: Int, body: String = "1. Budget") throws {
    try mail.insert(
        message(id, subject: "Agenda", from: 2, minutes: 0, mailbox: 3, to: 1)
            .replacingOccurrences(of: "\(at(0))", with: "\(Int(Date.now.timeIntervalSince1970) + 1)"))
    try mail.write([
        "ACCOUNT/Drafts.mbox/\(storeID)/Data/Messages/\(id).emlx": "Subject: Agenda\r\n\r\n\(body)\r\n"
    ])
}

/// A composer whose saves land in the fake store with ids counting up from 6.
@MainActor
private func draftSaving(_ mail: FakeMail) -> FakeComposer {
    let composer = FakeComposer()
    var next = 6
    composer.onSave = {
        try saveAgenda(mail, id: next)
        next += 1
    }
    return composer
}

private let agenda: JSONValue = .object([
    "to": .array(["ana@example.com"]), "subject": "Agenda", "body": "1. Budget",
])

private func replacing(_ id: String) -> JSONValue {
    guard case .object(var fields) = agenda else { return agenda }
    fields["draft_id"] = .string(id)
    return .object(fields)
}

@MainActor
@Test func savesADraftMailReportsNoAttachmentsFor() async throws {
    let mail = try FakeMail()
    let composer = draftSaving(mail)
    let reported = composer.built
    composer.built = {
        var built = reported($0); built.attachments = nil; return built
    }
    let saved = try await actions(mail, composer).run(op: "mail_create_draft", args: agenda, level: .draft)
        .get()
    #expect(saved["status"] == "saved")

    composer.built = {
        var built = reported($0); built.attachments = nil; built.content += "\u{FFFC}"; return built
    }
    let added = await actions(mail, composer).run(op: "mail_create_draft", args: agenda, level: .draft)
    #expect(throws: RelayError.self) { try added.get() }
}

@MainActor
@Test func onlyProtectedDraftDigestsSurviveRelaunch() async throws {
    let mail = try FakeMail()
    let composer = draftSaving(mail)
    let defaults = UserDefaults(suiteName: "doorman-tests-\(UUID().uuidString)")!
    try saveAgenda(mail, id: 5)
    defaults.set(["5": "Agenda\nana@example.com\n1. Budget"], forKey: "ownedDrafts")
    var ownership: Data?
    func launch() -> MailActions {
        MailActions(
            store: mail.store, composer: composer, defaults: defaults,
            readOwnership: { ownership }, writeOwnership: { ownership = $0 }, pause: { _ in })
    }
    let first = launch()
    #expect(defaults.object(forKey: "ownedDrafts") == nil)
    let legacy = await first.run(op: "mail_update_draft", args: replacing("5"), level: .draft)
    #expect(throws: RelayError.self) { try legacy.get() }
    _ = try await first.run(op: "mail_create_draft", args: agenda, level: .draft).get()
    #expect(defaults.object(forKey: "ownedDrafts") == nil)
    let data = try #require(ownership)
    let record = try #require(JSONDecoder().decode([MailStore.Draft].self, from: data).first)
    #expect(record.digest.count == 32)
    #expect(!String(decoding: data, as: UTF8.self).contains("Budget"))
    ownership = try JSONEncoder().encode([MailStore.Draft(id: "5", digest: record.digest)])
    let tampered = await launch().run(op: "mail_update_draft", args: replacing("5"), level: .draft)
    #expect(throws: RelayError.self) { try tampered.get() }
    ownership = data
    _ = try await launch().run(op: "mail_update_draft", args: replacing("6"), level: .draft).get()
    #expect(composer.trashed.map(\.id) == [6])
}

@MainActor
@Test func anUnavailableKeychainLeavesTheSavedDraftInMailOnly() async throws {
    let mail = try FakeMail()
    let composer = draftSaving(mail)
    let defaults = UserDefaults(suiteName: "doorman-tests-\(UUID().uuidString)")!
    let doorman = MailActions(
        store: mail.store, composer: composer, defaults: defaults, readOwnership: { nil },
        writeOwnership: { _ in throw RelayError("Locked") }, pause: { _ in })
    let saved = try await doorman.run(op: "mail_create_draft", args: agenda, level: .draft).get()
    #expect(saved["draft_id"] == .null)
    #expect(defaults.object(forKey: "ownedDrafts") == nil)
    #expect(try mail.store.draft(id: "6") != nil)
}

@MainActor
@Test func preservesEditsMadeWhileSavingAReplacement() async throws {
    let mail = try FakeMail()
    let composer = draftSaving(mail)
    let doorman = actions(mail, composer)
    _ = try await doorman.run(op: "mail_create_draft", args: agenda, level: .draft).get()
    composer.onSave = {
        try saveAgenda(mail, id: 7)
        try mail.insert("UPDATE recipients SET type = 1 WHERE message = 6;")
    }
    let result = try await doorman.run(op: "mail_update_draft", args: replacing("6"), level: .draft).get()
    #expect(result["draft_id"] == "7")
    #expect(result["warning"] != nil)
    #expect(composer.trashed.isEmpty)
}

@MainActor
private func saveSentAgenda(_ mail: FakeMail) throws {
    try mail.insert(message(9, subject: "Agenda", from: 2, minutes: 0, mailbox: 2, to: 1)
        .replacingOccurrences(of: "\(at(0))", with: "\(Int(Date.now.timeIntervalSince1970) + 1)"))
    try mail.write(["ACCOUNT/Sent Messages.mbox/\(storeID)/Data/Messages/9.emlx":
        "Subject: Agenda\r\n\r\n1. Budget\r\n"])
}

@MainActor
@Test func preservesEditsMadeWhileConfirmingDelivery() async throws {
    let mail = try FakeMail()
    let composer = draftSaving(mail)
    let doorman = actions(mail, composer)
    _ = try await doorman.run(op: "mail_create_draft", args: agenda, level: .draft).get()
    composer.onSend = {
        try saveSentAgenda(mail)
        try mail.write([
            "ACCOUNT/Drafts.mbox/\(storeID)/Data/Messages/6.emlx":
                "Subject: Agenda\r\nBcc: eve@example.com\r\n\r\n1. Budget\r\n"
        ])
    }
    let result = try await doorman.run(op: "mail_send_draft", args: draftSix, level: .send, approval: false).get()
    #expect(result["status"] == "sent")
    #expect(composer.sent == 1)
    #expect(composer.trashed.isEmpty)
}

@MainActor
@Test func replacesItsOwnDraft() async throws {
    let mail = try FakeMail()
    let composer = draftSaving(mail)
    let doorman = actions(mail, composer)
    #expect(
        try await doorman.run(op: "mail_create_draft", args: agenda, level: .draft).get()["draft_id"] == "6")
    let replaced = try await doorman.run(op: "mail_update_draft", args: replacing("6"), level: .draft).get()
    #expect(replaced["draft_id"] == "7")
    #expect(composer.trashed.map(\.id) == [6])
}

@MainActor
@Test func aFailedCleanupDoesNotInviteAnotherDraft() async throws {
    let mail = try FakeMail()
    let composer = draftSaving(mail)
    composer.trashFails = true
    let doorman = actions(mail, composer)
    _ = try await doorman.run(op: "mail_create_draft", args: agenda, level: .draft).get()
    let result = try await doorman.run(op: "mail_update_draft", args: replacing("6"), level: .draft).get()
    #expect(result["draft_id"] == "7")
    #expect(result["warning"] != nil)
    let retry = await doorman.run(op: "mail_update_draft", args: replacing("6"), level: .draft)
    #expect(throws: RelayError.self) { try retry.get() }
}

private let draftSix: JSONValue = .object(["draft_id": "6"])

@MainActor
@Test func sendsItsOwnDraftOnceFromTheCard() async throws {
    let mail = try FakeMail()
    let composer = draftSaving(mail)
    let doorman = actions(mail, composer)
    composer.onSend = { try saveSentAgenda(mail) }
    let saved = try await doorman.run(op: "mail_create_draft", args: agenda, level: .draft).get()
    #expect(saved["draft"]?["body"] == "1. Budget")
    let asks = await doorman.run(op: "mail_send_draft", args: draftSix, level: .send)
    #expect(throws: RelayError.draftNeedsMail) { try asks.get() }
    #expect(composer.sent == 0)
    _ = try await doorman.run(op: "mail_send_draft", args: draftSix, level: .send, approval: false).get()
    #expect(composer.sent == 1)
    #expect(composer.trashed.map(\.id) == [6])
    let again = await doorman.run(op: "mail_send_draft", args: draftSix, level: .send, approval: false)
    #expect(throws: RelayError.self) { try again.get() }
    #expect(composer.sent == 1)
}

@MainActor
@Test func sendsNothingFromTheCardWhenTheDraftChanged() async throws {
    let mail = try FakeMail()
    let composer = draftSaving(mail)
    let doorman = actions(mail, composer)
    _ = try await doorman.run(op: "mail_create_draft", args: agenda, level: .draft).get()
    try mail.write([
        "ACCOUNT/Drafts.mbox/\(storeID)/Data/Messages/6.emlx": "Subject: Agenda\r\n\r\n1. Budget, edited\r\n"
    ])
    let edited = await doorman.run(op: "mail_send_draft", args: draftSix, level: .send, approval: false)
    #expect(throws: RelayError.self) { try edited.get() }

    _ = try await doorman.run(op: "mail_create_draft", args: agenda, level: .draft).get()
    composer.built = { mail in
        BuiltMail(
            to: mail.to, cc: mail.cc, bcc: ["eve@example.com"], subject: mail.subject, content: mail.body,
            sender: "")
    }
    let rebuilt = await doorman.run(
        op: "mail_send_draft", args: .object(["draft_id": "7"]), level: .send, approval: false)
    #expect(throws: RelayError.self) { try rebuilt.get() }
    #expect(composer.sent == 0)
}

@MainActor
@Test func claimsNothingWhenTheOwnerSavesAMatchingDraftAtTheSameMoment() async throws {
    let mail = try FakeMail()
    let composer = draftSaving(mail)
    let save = composer.onSave
    composer.onSave = {
        try saveAgenda(mail, id: 20)
        try save()
    }
    let created = try await actions(mail, composer).run(op: "mail_create_draft", args: agenda, level: .draft)
        .get()
    #expect(created["draft_id"] == .null)
}

@MainActor
@Test func ignoresAnOwnersDraftWithTheSameSubjectAndRecipientsButADifferentBody() async throws {
    let mail = try FakeMail()
    let composer = draftSaving(mail)
    let save = composer.onSave
    composer.onSave = {
        try saveAgenda(mail, id: 20, body: "Owner’s notes")
        try save()
    }
    let created = try await actions(mail, composer).run(op: "mail_create_draft", args: agenda, level: .draft)
        .get()
    #expect(created["draft_id"] == "6")
}

@MainActor
@Test func neverReplacesTheOwnersDrafts() async throws {
    let mail = try FakeMail(message(5, subject: "Agenda", from: 2, minutes: 0, mailbox: 3, to: 1))
    let composer = draftSaving(mail)
    let doorman = actions(mail, composer)
    _ = try await doorman.run(op: "mail_create_draft", args: agenda, level: .draft).get()
    try mail.insert("UPDATE recipients SET address = 3 WHERE message = 6;")

    for id in ["5", "6"] {
        let refused = await doorman.run(op: "mail_update_draft", args: replacing(id), level: .draft)
        #expect(throws: RelayError.self) { try refused.get() }
    }
    #expect(composer.trashed.isEmpty)
}

@Test func sendsAMarginPastEveryCut() {
    let text = String(repeating: "a", count: 200)
    let emoji = Excerpt.cut("ok" + String(repeating: "🙂", count: 65), to: 2)
    #expect(emoji.text.utf16.count == 2 + Excerpt.redactionMargin)
    #expect(Excerpt.cut(text, to: 200) == (text, false))
    #expect(Excerpt.cut(text, to: 100) == (String(text.prefix(100 + Excerpt.redactionMargin)), true))
    #expect(Excerpt.cut(text, to: 200, wasCut: true) == (text, true))
}

@Test func showsAStrangersSubjectAsOneShortSafeLine() {
    #expect(
        MailActions.oneLine("Invoice\u{202E}fdp.exe\n\nFrom: ceo@corp.example")
            == "Invoice fdp.exe From: ceo@corp.example")
    #expect(MailActions.oneLine(String(repeating: "a", count: 300)).count == 120)
}

private func forwarding(_ id: String) -> JSONValue {
    guard case .object(var fields) = sendArgs else { return sendArgs }
    fields["forward_of"] = .string(id)
    return .object(fields)
}

/// Mail's forward: the agent's text, then the original, with the original's attachments.
private func forwardBuilder(attachments: [String]) -> (OutgoingMail) -> BuiltMail {
    { mail in
        BuiltMail(
            to: mail.to, cc: mail.cc, bcc: mail.bcc, subject: mail.subject,
            content: mail.body + "\n\nBegin forwarded message:\nLunch Friday?", sender: "me@example.com",
            attachments: attachments)
    }
}

@MainActor
@Test func showsTheWholeForwardForApprovalAndSendsOnlyThat() async throws {
    let mail = try FakeMail(message(1, subject: "Lunch Friday?", from: 1, minutes: 0))
    let composer = FakeComposer()
    try mail.write([inboxFile: "Subject: Lunch Friday?\r\n\r\nLunch Friday?\r\n"])
    composer.built = forwardBuilder(attachments: ["menu.pdf"])
    let doorman = actions(mail, composer)
    let id = try #require(
        try await doorman.run(op: "mail_send", args: forwarding("1"), level: .send).get()["approval_id"]?
            .string)
    let shown = try #require(doorman.approvals.pending.first?.email)
    #expect(shown.built.content.hasSuffix("Lunch Friday?"))
    #expect(shown.built.attachments == ["menu.pdf"])
    #expect(shown.context == "Forwarding “Lunch Friday?” from ana@example.com")

    composer.built = forwardBuilder(attachments: ["menu.pdf", "extra.zip"])
    await doorman.approve(id)
    #expect(composer.sent == 0)
}

@MainActor
@Test func refusesToForwardInADraft() async throws {
    let mail = try FakeMail(message(1, subject: "Lunch Friday?", from: 1, minutes: 0))
    let result = await actions(mail, FakeComposer()).run(
        op: "mail_create_draft", args: forwarding("1"), level: .draft)
    #expect(throws: RelayError.self) { try result.get() }
}

@MainActor
@Test func refusesToForwardTextTheOwnerMightNotSee() async throws {
    let mail = try FakeMail(message(1, subject: "Lunch Friday?", from: 1, minutes: 0))
    let composer = FakeComposer()
    composer.built = { mail in
        BuiltMail(
            to: mail.to, cc: [], bcc: [], subject: mail.subject,
            content: mail.body + "\n\nBegin forwarded message:\n\u{202E}hidden", sender: "me@example.com")
    }
    let result = await actions(mail, composer).run(op: "mail_send", args: forwarding("1"), level: .send)
    #expect(throws: RelayError.self) { try result.get() }
}

@MainActor
@Test func connectorEmailsAreDecidedByTheConnectorOnly() async throws {
    let approvals = Approvals()
    var told: [String: Bool] = [:]
    approvals.connectorDecides = { told[$0] = $1 }
    let cloud = Approvals.Item.email(.init(mail: nil, context: nil, built: sampleBuilt, newRecipients: []))
    let local = Approvals.Item.email(
        .init(
            mail: OutgoingMail(to: ["ana@example.com"], subject: "Hi", body: ""), context: nil,
            built: sampleBuilt, newRecipients: []))

    _ = try approvals.submit(cloud, id: "c-changed")
    #expect(approvals.resume("c-changed", item: local, agent: "Your agent", allowed: true))
    #expect(approvals.status(of: "c-changed") == .denied)
    #expect(told.removeValue(forKey: "c-changed") == false)

    let approved = try approvals.submit(cloud, id: "c-1")
    var sentOnThisMac = false
    await approvals.approve(approved) { _ in
        sentOnThisMac = true
        return .sent
    }
    #expect(!sentOnThisMac)
    #expect(told == ["c-1": true])
    told.removeAll()
    #expect(approvals.resume("c-1", item: cloud, agent: "Your agent", allowed: true))
    #expect(told["c-1"] == true)
    #expect(approvals.resume("c-1", item: local, agent: "Your agent", allowed: true))
    #expect(told["c-1"] == false)
    approvals.record("c-1", .sent)
    #expect(approvals.status(of: "c-1") == .sent)

    _ = try approvals.submit(cloud, id: "c-2")
    let mine = try approvals.submit(local)
    approvals.denyAll()
    told.removeAll()
    #expect(approvals.resume("c-2", item: cloud, agent: "Your agent", allowed: true))
    #expect(told == ["c-2": false])
    #expect(told[mine] == nil)
}

@MainActor @Test func auditUnconfirmedTrash() async throws {
    let mail = try FakeMail()
    let composer = draftSaving(mail)
    let doorman = actions(mail, composer)
    _ = try await doorman.run(op: "mail_create_draft", args: agenda, level: .draft).get()
    let outcome = try await doorman.run(op: "mail_send_draft", args: draftSix, level: .send, approval: false).get()
    #expect(outcome["status"] == "unconfirmed")
    #expect(composer.trashed.isEmpty)
}

@MainActor @Test func editsPreserveReplySource() async throws {
    let mail = try FakeMail(message(1, subject: "First", from: 1, minutes: 0))
    try mail.write([inboxFile: "Subject: First\r\n\r\nQuestion\r\n"])
    let composer = draftSaving(mail)
    let doorman = actions(mail, composer)
    var reply = agenda
    reply["in_reply_to"] = "1"
    _ = try await doorman.run(op: "mail_create_draft", args: reply, level: .draft).get()
    _ = try await doorman.run(op: "mail_update_draft", args: replacing("6"), level: .draft).get()
    #expect(composer.lastOriginal == "1")
}

@MainActor @Test func changedSourceBlocksForward() async throws {
    let mail = try FakeMail(message(1, subject: "First", from: 1, minutes: 0))
    let composer = FakeComposer()
    composer.built = forwardBuilder(attachments: ["menu.pdf"])
    let doorman = actions(mail, composer)
    let raw = "Subject: First\r\nContent-Type: multipart/mixed; boundary=b\r\n\r\n--b\r\nContent-Type: text/plain\r\n\r\nLunch\r\n--b\r\nContent-Type: application/pdf; name=menu.pdf\r\nContent-Disposition: attachment; filename=menu.pdf\r\n\r\n"
    try mail.write([inboxFile: raw + "old\r\n--b--\r\n"])
    let request = try await doorman.run(op: "mail_send", args: forwarding("1"), level: .send).get()
    try mail.write([inboxFile: raw + "new\r\n--b--\r\n"])
    await doorman.approve(try #require(request["approval_id"]?.string))
    #expect(composer.sent == 0)
}

@MainActor
@Test func confirmsLongAndShortSentBodies() async throws {
    for count in [100, 20_001] {
        let mail = try FakeMail()
        try saveSentAgenda(mail)
        try mail.insert(message(10, subject: "Agenda", from: 2, minutes: 0, mailbox: 2, to: 2)
            .replacingOccurrences(of: "\(at(0))", with: "\(Int(Date.now.timeIntervalSince1970) + 5)"))
        let body = String(repeating: "x", count: count)
        try mail.write(["ACCOUNT/Sent Messages.mbox/\(storeID)/Data/Messages/9.emlx": "Subject: Agenda\r\n\r\n\(body)\r\n"])
        let built = BuiltMail(to: ["ana@example.com"], cc: [], bcc: [], subject: "Agenda", content: body, sender: "")
        let confirmed = try await mail.store.confirms(built, since: .distantPast, excluding: [])
        #expect(confirmed, "Body length \(count)")
    }
}

@MainActor @Test func idleExpiryWithoutStatusPoll() throws {
    var clock = Date.now
    let approvals = Approvals(now: { clock })
    let mail = Approvals.Item.email(.init(mail: nil, context: nil, built: sampleBuilt, newRecipients: []))
    _ = try approvals.submit(mail, id: "c-test")
    clock.addTimeInterval(Approvals.lifetime + 1)
    #expect(approvals.pending.isEmpty)
}

@MainActor @Test func oldCardDuringReplacement() async throws {
    let mail = try FakeMail()
    let composer = draftSaving(mail)
    var data: Data?
    var replacingNow = false
    var tried = false
    var service: MailActions!
    service = MailActions(store: mail.store, composer: composer,
        defaults: UserDefaults(suiteName: UUID().uuidString)!,
        readOwnership: { data }, writeOwnership: { data = $0 }, pause: { _ in
            if replacingNow && !tried {
                tried = true
                _ = await service.run(op: "mail_send_draft", args: draftSix, level: .send, approval: false)
            }
        })
    defer { service = nil }
    _ = try await service.run(op: "mail_create_draft", args: agenda, level: .draft).get()
    replacingNow = true
    composer.onSave = { try saveAgenda(mail, id: 7, body: "Revised") }
    var payload = replacing("6")
    payload["body"] = "Revised"
    let replaced = try await service.run(op: "mail_update_draft", args: payload, level: .draft).get()
    #expect(replaced["draft_id"] == "7")
    #expect(tried)
    #expect(composer.sent == 0)
}

@MainActor @Test func reconnectDoesNotRenewDeadline() throws {
    var clock = Date.now
    let queue = Approvals(now: { clock })
    let mail = Approvals.Item.email(.init(mail: nil, context: nil, built: sampleBuilt, newRecipients: []))
    let deadline = clock.addingTimeInterval(5)
    let id = try queue.submit(mail, id: "c-short", expiresAt: deadline)
    #expect(queue.pending.count == 1)
    clock = deadline
    #expect(queue.pending.isEmpty)
    #expect(queue.status(of: id) == .expired)
}

@MainActor @Test func overlappingIdenticalEmailsOnlyDispatchOnce() async throws {
    let mail = try FakeMail()
    let composer = FakeComposer()
    var second: JSONValue?
    var entered = false
    var service: MailActions!
    service = MailActions(store: mail.store, composer: composer,
        defaults: UserDefaults(suiteName: UUID().uuidString)!,
        readOwnership: { nil }, writeOwnership: { _ in }, pause: { _ in
            guard !entered else { return }
            entered = true
            second = try? await service.run(op: "mail_send", args: agenda, level: .send, approval: false).get()
        })
    defer { service = nil }
    _ = try await service.run(op: "mail_send", args: agenda, level: .send, approval: false).get()
    #expect(entered)
    #expect(second == nil)
    #expect(composer.sent == 1)
}

@MainActor @Test func warnsAboutUnremovedSentDraft() async throws {
    let mail = try FakeMail()
    let composer = draftSaving(mail)
    let doorman = actions(mail, composer)
    composer.onSend = { try saveSentAgenda(mail) }
    composer.trashFails = true
    _ = try await doorman.run(op: "mail_create_draft", args: agenda, level: .draft).get()
    let result = try await doorman.run(
        op: "mail_send_draft", args: draftSix, level: .send, approval: false
    ).get()
    #expect(composer.sent == 1)
    #expect(result["status"] == "sent")
    #expect(result["warning"]?.string != nil)
}

@MainActor @Test func draftSavedButIndexUnavailable() async throws {
    let mail = try FakeMail()
    let composer = FakeComposer()
    var saved = false
    composer.onSave = {
        try saveAgenda(mail, id: 6)
        try FileManager.default.moveItem(
            at: mail.root.appending(path: "V10/MailData"),
            to: mail.root.appending(path: "V10/Offline"))
        saved = true
    }
    let result = await actions(mail, composer).run(op: "mail_create_draft", args: agenda, level: .draft)
    #expect(saved)
    let value = try result.get()
    #expect(value["status"] == "saved")
    #expect(value["warning"]?.string != nil)
    #expect(value["draft_id"]?.string == nil)
}

@MainActor @Test func lostSaveReplyLeavesTheOriginalDraftAlone() async throws {
    let mail = try FakeMail()
    let composer = draftSaving(mail)
    let doorman = actions(mail, composer)
    _ = try await doorman.run(op: "mail_create_draft", args: agenda, level: .draft).get()
    composer.onSave = {
        try saveAgenda(mail, id: 7)
        throw RelayError("Lost reply")
    }
    let result = try await doorman.run(op: "mail_update_draft", args: draftSix, level: .draft).get()
    #expect(result["status"] == "unconfirmed")
    #expect(result["draft_id"] == .null)
    #expect(composer.trashed.isEmpty)
}

@MainActor @Test func detectsOutboxRowMovingToSentButNotAnExistingSentCopy() async throws {
    let stamp = Int(Date.now.timeIntervalSince1970) - 30
    let mail = try FakeMail(message(7, subject: "Agenda", from: 2, minutes: 0, mailbox: 1, to: 1)
        .replacingOccurrences(of: "\(at(0))", with: "\(stamp)"))
    try saveSentAgenda(mail)
    let composer = FakeComposer()
    composer.onSend = {
        try mail.insert("UPDATE messages SET mailbox = 2 WHERE ROWID = 7")
        try mail.write(["ACCOUNT/Sent Messages.mbox/\(storeID)/Data/Messages/7.emlx":
            "Subject: Agenda\r\n\r\n1. Budget\r\n"])
    }
    let service = actions(mail, composer)
    let result = try await service.run(op: "mail_send", args: agenda, level: .send, approval: false).get()
    #expect(result["status"] == "sent")
    #expect(composer.sent == 1 && composer.discarded == 0)
    composer.onSend = {}
    let second = try await service.run(op: "mail_send", args: agenda, level: .send, approval: false).get()
    #expect(second["status"] == "unconfirmed")
}
