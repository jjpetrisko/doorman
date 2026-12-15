import Foundation

/// Builds outgoing messages in Mail. Implemented with Mail's scripting interface in the app.
@MainActor
public protocol MailComposer {
    /// Builds a hidden outgoing message and reports back what Mail actually built.
    func previewSender() throws -> String?
    func build(_ mail: OutgoingMail, original: MailStore.Locator?) throws -> (handle: Int, built: BuiltMail)
    func send(_ handle: Int) throws
    func save(_ handle: Int) throws
    func discard(_ handle: Int)
    func trash(_ message: MailStore.Locator) throws
}

extension MailComposer {
    public func previewSender() throws -> String? { nil }
}

/// Drafts and sends. Every message Mail builds is read back and compared with what was asked
/// for (and, for a send, approved) before it is saved or sent.
@MainActor
public final class MailActions {
    public let approvals: Approvals
    private let store: MailStore
    private let composer: any MailComposer
    private let readOwnership: () throws -> Data?
    private let writeOwnership: (Data) throws -> Void
    private let pause: (Duration) async -> Void

    public init(
        store: MailStore, composer: any MailComposer, approvals: Approvals = Approvals(),
        defaults: UserDefaults? = .standard,
        readOwnership: @escaping () throws -> Data? = { try ProtectedPreferences.data("ownedDrafts") },
        writeOwnership: @escaping (Data) throws -> Void = {
            try ProtectedPreferences.save($0, "ownedDrafts")
        },
        pause: @escaping (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    ) {
        self.store = store
        self.composer = composer
        self.approvals = approvals
        // Legacy preferences contained plaintext and cannot establish ownership.
        defaults?.removeObject(forKey: "ownedDrafts")
        self.readOwnership = readOwnership
        self.writeOwnership = writeOwnership
        self.pause = pause
    }

    public nonisolated static let operations: [String: MailLevel] = [
        "mail_create_draft": .draft, "mail_update_draft": .draft, "mail_send_draft": .send,
        "mail_send": .send,
    ]

    private var busyDrafts = Set<String>()
    private var confirming = Set<[String]>()

    public func run(
        op: String, args: JSONValue, level: MailLevel, approval: Bool = true, agent: String = "Your agent"
    ) async -> Result<JSONValue, RelayError> {
        guard let required = Self.operations[op] else { return .failure(RelayError("Unknown operation.")) }
        guard level >= required else {
            return .failure(RelayError("The owner hasn’t allowed this on their Mac."))
        }
        let draftID = op == "mail_update_draft" || op == "mail_send_draft" ? args["draft_id"]?.string : nil
        if let draftID, !busyDrafts.insert(draftID).inserted {
            return .failure(RelayError("This draft is already being changed or sent. Check Mail."))
        }
        defer { if let draftID { busyDrafts.remove(draftID) } }
        do {
            switch op {
            case "mail_create_draft":
                return .success(try await saveDraft(OutgoingMail(args: args)))
            case "mail_update_draft":
                return .success(try await updateDraft(id: args["draft_id"]?.string ?? "", args: args))
            case "mail_send_draft":
                guard !approval else { throw RelayError.draftNeedsMail }
                return .success(try await sendDraft(id: args["draft_id"]?.string ?? ""))
            default:
                return .success(
                    try await requestSend(OutgoingMail(args: args), approval: approval, agent: agent))
            }
        } catch let error as RelayError {
            return .failure(error)
        } catch {
            return .failure(RelayError("Mail couldn’t complete this request."))
        }
    }

    /// Called when the owner approves a request in the approval window.
    public func approve(_ id: String) async {
        await approvals.approve(id) { request in await deliver(request) }
    }

    // MARK: Drafts

    private func ownedDrafts() throws -> [MailStore.Draft] {
        guard let data = try readOwnership() else { return [] }
        return try JSONDecoder().decode([MailStore.Draft].self, from: data)
    }

    private func remember(_ draft: MailStore.Draft) throws {
        var drafts = try ownedDrafts().filter { $0.id != draft.id }
        drafts.append(draft)
        // Bound the Keychain item and drop stale records for drafts handled directly in Mail.
        let recent = Array(drafts.suffix(48))
        try writeOwnership(JSONEncoder().encode(recent))
        let ids = Set(recent.map(\.id))
        savedMail = savedMail.filter { ids.contains($0.key) }
    }

    private func ownedDraft(_ id: String, consume: Bool = false) throws -> MailStore.Draft {
        var drafts = try ownedDrafts()
        guard let index = drafts.firstIndex(where: { $0.id == id }) else {
            throw RelayError("Only drafts this connector created can be changed.")
        }
        let draft = drafts.remove(at: index)
        let unchanged = try store.matches(draft)
        if consume || !unchanged {
            try writeOwnership(JSONEncoder().encode(drafts))
            savedMail[id] = nil
        }
        guard unchanged else { throw RelayError("That draft was changed or sent in Mail.") }
        return draft
    }

    /// What each draft saved since launch was asked for and how Mail built it, kept only in
    /// memory: what sending it from the agent's email card must build again.
    private var savedMail: [String: (mail: OutgoingMail, built: BuiltMail)] = [:]

    /// A draft is claimed only if it is the one new draft with this exact subject, recipients and
    /// body, still alone a moment after it appears, so an owner's draft is never mistaken for it.
    private func saveDraft(_ mail: OutgoingMail) async throws -> JSONValue {
        guard mail.kind != .forward else { throw RelayError("Drafts can’t forward an email.") }
        guard mail.bcc.isEmpty else { throw RelayError("Drafts can’t include blind copies.") }
        let before = try store.newestDraftID()
        let (handle, built) = try build(mail)
        guard mail.matches(built) else {
            composer.discard(handle)
            throw RelayError("Mail changed the draft while building it, so it wasn’t saved.")
        }
        do { try composer.save(handle) } catch {
            return .object([
                "status": "unconfirmed", "draft_id": .null,
                "message": "Check Drafts in Mail before trying to save again.",
            ])
        }
        let unclaimed: JSONValue = .object([
            "status": "saved", "draft_id": .null,
            "warning": "Draft saved. Finish it in Mail.",
        ])
        var saved: [MailStore.Draft] = []
        for attempt in 0..<10 where saved.isEmpty {
            if attempt > 0 { await pause(.seconds(2)) }
            guard let matches = try? await store.drafts(after: before, matching: mail) else { return unclaimed }
            saved = matches
        }
        guard saved.count == 1, var draft = saved.first else { return unclaimed }
        await pause(.seconds(2))
        guard (try? await store.drafts(after: before, matching: mail)) == saved
        else { return unclaimed }
        draft.replyID = mail.original
        draft.sourceDigest = built.sourceDigest
        guard (try? remember(draft)) != nil else { return unclaimed }
        let id = draft.id
        savedMail[id] = (mail, built)
        return .object([
            "status": "saved", "draft_id": .string(id),
            "draft": .object([
                "from": .string(built.sender), "to": .array(built.to.map(JSONValue.string)),
                "cc": .array(built.cc.map(JSONValue.string)), "subject": .string(built.subject),
                // Mail ends a plain-text body with a space it adds itself.
                "body": .string(String(built.content.reversed().drop(while: \.isWhitespace).reversed())),
            ]),
        ])
    }

    private func updateDraft(id: String, args: JSONValue) async throws -> JSONValue {
        let old = try ownedDraft(id)
        var replacement = try OutgoingMail(args: args)
        guard replacement.kind == .new else { throw RelayError("Can’t change the reply target.") }
        if let original = old.replyID {
            guard try store.originalDigest(original) == old.sourceDigest else {
                throw RelayError("The original email changed. Edit the reply in Mail.")
            }
            replacement.kind = .reply
            replacement.original = original
        }
        var result = try await saveDraft(replacement)
        do {
            guard result["draft_id"]?.string != nil, try ownedDraft(id, consume: true) == old else {
                throw RelayError("Couldn’t verify the replacement.")
            }
            try trashIfUnchanged(old)
        } catch {
            result["warning"] = "The previous draft may still be in Drafts."
        }
        return result
    }

    private func trashIfUnchanged(_ draft: MailStore.Draft) throws {
        let locator = try store.locator(id: draft.id)
        guard try store.matches(draft) else { throw RelayError("The draft changed.") }
        try composer.trash(locator)
    }

    /// Claim the card once before waiting for Mail to confirm delivery.
    private func sendDraft(id: String) async throws -> JSONValue {
        guard let saved = savedMail[id] else {
            throw RelayError("This draft can’t be sent from here anymore. It’s in Drafts in Mail.")
        }
        try refuseAttachmentsMailMightAdd(saved.mail)
        let draft = try ownedDraft(id, consume: true)
        var status = try await send(saved.mail, as: saved.built, attempts: 10).result()
        if status["status"] == "sent" {
            do { try trashIfUnchanged(draft) } catch {
                status["warning"] = "Sent. The original draft may still be in Mail."
            }
        }
        return status
    }

    /// Mail can't list the attachments of an email it is building, so they follow from what the
    /// email is: a forward carries its original's (unknown if any part is unnamed, which never
    /// matches), anything else none. Placeholders in a non-forward's text mean Mail added some
    /// anyway, which never matches; a reply that might carry them is refused before building.
    private func build(_ mail: OutgoingMail) throws -> (handle: Int, built: BuiltMail) {
        let digest = try mail.original.map(store.originalDigest)
        var (handle, built) = try composer.build(mail, original: try mail.original.map(store.locator))
        built.sourceDigest = digest
        if built.attachments == nil {
            built.attachments =
                mail.kind == .forward
                ? try mail.original.flatMap(store.attachmentsToCarry)
                : built.content.contains("\u{FFFC}") ? nil : []
        }
        return (handle, built)
    }

    // MARK: Sending

    /// Mail's include-attachments-in-reply option would add attachments no one saw.
    private func refuseAttachmentsMailMightAdd(_ mail: OutgoingMail) throws {
        if mail.kind == .reply, try mail.original.flatMap(store.attachmentsToCarry) != [] {
            throw RelayError(
                "The email this replies to has attachments Mail might include, so Doorman won’t send it. The owner can send the reply from Mail."
            )
        }
    }

    private func requestSend(_ mail: OutgoingMail, approval: Bool, agent: String) async throws -> JSONValue {
        guard !mail.to.isEmpty else { throw RelayError("Add at least one recipient.") }
        try refuseAttachmentsMailMightAdd(mail)
        let newRecipients = try Set(mail.recipients.filter { try !store.hasSentTo($0) })
        let context = try mail.original.map { id in
            let original = try store.header(id: id)
            let verb = mail.kind == .forward ? "Forwarding" : "Replying to"
            return "\(verb) “\(Self.oneLine(original.subject))” from \(Self.oneLine(original.sender))"
        }
        let built: BuiltMail
        if approval, mail.kind == .new, let sender = try composer.previewSender() {
            built = BuiltMail(to: mail.to, cc: mail.cc, bcc: mail.bcc, subject: mail.subject,
                content: mail.body, sender: sender)
        } else {
            let (handle, preview) = try build(mail)
            guard mail.matches(preview) else {
                composer.discard(handle)
                throw RelayError("Mail couldn’t build this email as written.")
            }
            if mail.kind == .forward,
                OutgoingMail.hidingProblem(subject: preview.subject, body: preview.content) != nil
            {
                composer.discard(handle)
                throw RelayError("The forwarded email has text that might not show in the approval window.")
            }
            if !approval {
                return try await send(mail, as: preview, attempts: 10, prepared: handle).result()
            }
            composer.discard(handle)
            built = preview
        }
        let id = try approvals.submit(
            .email(.init(mail: mail, context: context, built: built, newRecipients: newRecipients)),
            agent: agent)
        return .object([
            "approval_id": .string(id), "status": "pending",
            "message": "Waiting for the owner to approve this email on their Mac.",
        ])
    }

    /// A stranger's text made safe to show as one short line: no control, format or invisible
    /// characters, whitespace collapsed, at most 120 characters.
    public nonisolated static func oneLine(_ text: String) -> String {
        let visible = text.unicodeScalars.map { scalar -> Character in
            let properties = scalar.properties
            if properties.isWhitespace || properties.generalCategory == .control
                || properties.generalCategory == .format || properties.isDefaultIgnorableCodePoint
            {
                return " "
            }
            return Character(scalar)
        }
        let line = String(visible).split(separator: " ").joined(separator: " ")
        return line.count > 120 ? line.prefix(119) + "…" : line
    }

    private func deliver(_ request: Approvals.Request) async -> Approvals.Status {
        guard let mail = request.email?.mail, let built = request.email?.built else {
            return .failed("Not an email Mail sends.")
        }
        return await send(mail, as: built, attempts: 30)
    }

    /// Builds `mail` again and sends it only if Mail builds exactly `expected`.
    private func send(_ mail: OutgoingMail, as expected: BuiltMail, attempts: Int, prepared: Int? = nil) async -> Approvals.Status {
        let key = [expected.subject, OutgoingMail.normalized(expected.content)]
            + BuiltMail.addresses(expected.to)
        var unused = prepared
        defer { if let unused { composer.discard(unused) } }
        guard confirming.insert(key).inserted else {
            return .failed("A matching email is already being sent. Check Sent.")
        }
        defer { confirming.remove(key) }
        let started = Date.now.addingTimeInterval(-120)
        let baseline: Set<Int64>
        do {
            baseline = try store.sentRows(subject: expected.subject, since: started)
            let (handle, built) = try prepared.map { ($0, expected) } ?? build(mail)
            unused = nil
            guard mail.matches(built), built.isSameEmail(as: expected) else {
                composer.discard(handle)
                return .failed("Mail built a different email than the one approved, so nothing was sent.")
            }
            do { try composer.send(handle) } catch { return .unconfirmed }
        } catch {
            return .failed("Mail couldn’t send the email.")
        }
        for attempt in 0..<attempts {
            if attempt > 0 { await pause(.seconds(2)) }
            if (try? await store.confirms(expected, since: started, excluding: baseline)) == true { return .sent }
        }
        return .unconfirmed
    }
}

extension RelayError {
    static let draftNeedsMail = RelayError(
        "Doorman asks the owner before emails are sent, so this draft can’t be sent from here. It’s in Drafts in Mail."
    )
}
