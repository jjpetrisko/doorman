import Foundation

/// Who a text goes to, as Messages knows them.
public struct Conversation: Equatable, Sendable {
    public struct Person: Equatable, Sendable {
        public let handle: String
        /// The owner's contact name for the handle, when allowed and unambiguous.
        public let name: String?
    }

    /// The chat_id agents see; nil for someone the owner has never texted.
    public let chatID: String?
    /// A group's name, if it has one.
    public let name: String?
    public let people: [Person]
    /// Handles the owner has never texted.
    public let newRecipients: Set<String>

    var handles: [String] { people.map(\.handle) }

    /// A plain email address, or a phone number of at least seven digits past any leading zeros
    /// written only with digits and phone punctuation. Everything else, short codes above all
    /// (the numbers businesses send sign-in codes and paid replies from), is refused.
    static func isTextable(_ handle: String) -> Bool {
        if handle.contains("@") { return OutgoingMail.isPlainAddress(handle) }
        let allowed = CharacterSet(charactersIn: "0123456789+-(). ")
        guard handle.count <= 32, handle.unicodeScalars.allSatisfy(allowed.contains) else { return false }
        let digits = handle.filter { ("0"..."9").contains($0) }.drop { $0 == "0" }
        return (7...15).contains(digits.count)
    }

    /// Whether a handle Messages stored is the address an agent gave: emails ignore case, numbers
    /// compare their digits, a 10-digit number matching its +1 form.
    static func sameAddress(_ stored: String, _ given: String, northAmerican: Bool = false) -> Bool {
        guard isTextable(stored), isTextable(given) else { return false }
        return ContactNames.key(stored, northAmerican: northAmerican)
            == ContactNames.key(given, northAmerican: northAmerican)
    }
}

/// Sends through Messages. The app's implementation drives Messages; tests use a fake.
@MainActor
public protocol TextSender {
    func send(_ text: String, chat: String) throws
    func send(_ text: String, to handle: String) throws
    /// Opens the conversation in Messages with the text typed in, for the owner to send.
    func openDraft(_ text: String, to handles: [String]) throws
}

/// Drafts and sends texts. Nothing is sent to a short code, and a send waits for the owner's
/// approval unless they let the agent's app decide.
@MainActor
public final class TextActions {
    public nonisolated static let operations: [String: MailLevel] = [
        "messages_draft": .draft, "messages_send": .send, "messages_send_draft": .send,
    ]
    static let maxLength = 2_000

    private struct Card {
        let agentID: String
        let conversation: Conversation
        let text: String
        let expiry: ContinuousClock.Instant
    }
    private var cards: [String: Card] = [:]
    private let store: MessagesStore
    private let sender: any TextSender
    public let approvals: Approvals
    private let pause: (Duration) async -> Void

    public init(
        store: MessagesStore, sender: any TextSender, approvals: Approvals,
        pause: @escaping (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    ) {
        self.store = store
        self.sender = sender
        self.approvals = approvals
        self.pause = pause
    }

    public func run(
        op: String, args: JSONValue, level: MailLevel, approval: Bool = true, agent: String = "Your agent"
    ) async -> Result<JSONValue, RelayError> {
        guard let required = Self.operations[op] else { return .failure(RelayError("Unknown operation.")) }
        guard level >= required else {
            return .failure(RelayError("The owner hasn’t allowed this on their Mac."))
        }
        do {
            let conversation: Conversation, text: String
            if op == "messages_send_draft" {
                guard let id = args["draft_id"]?.string, let card = cards[id],
                    card.agentID == Approvals.agentID, card.expiry > .now else {
                    throw RelayError("This text card expired or was already used.")
                }
                cards[id] = nil
                conversation = card.conversation
                text = card.text
            } else {
                (conversation, text) = try resolve(args)
            }
            if op == "messages_draft" {
                if args["card"]?.bool == true, let caller = Approvals.agentID {
                    cards = cards.filter { $0.value.expiry > .now }
                    guard cards.count < 100 else { throw RelayError("Too many open text cards.") }
                    let id = UUID().uuidString
                    cards[id] = Card(agentID: caller, conversation: conversation, text: text,
                        expiry: .now.advanced(by: .seconds(86400)))
                    return .success(.object([
                        "status": "ready", "draft_id": .string(id),
                        "draft": .object(["kind": "text", "to": .array(conversation.handles.map(JSONValue.string)),
                            "body": .string(text)]),
                    ]))
                }
                try sender.openDraft(text, to: conversation.handles)
                return .success(
                    .object([
                        "status": "ready",
                        "message": "The text is typed into Messages on the owner’s Mac, for them to send.",
                    ]))
            }
            guard approval else { return .success(try await deliver(text, to: conversation).result()) }
            let id = try approvals.submit(.text(conversation, text), agent: agent)
            return .success(
                .object([
                    "approval_id": .string(id), "status": "pending",
                    "message": "Waiting for the owner to approve this text on their Mac.",
                ]))
        } catch let error as RelayError {
            return .failure(error)
        } catch is ReadOnlyDatabase.Failure {
            return .failure(.noDiskAccess)
        } catch {
            return .failure(RelayError("Messages couldn’t complete this request."))
        }
    }

    /// Called when the owner approves a text in the approval window.
    public func approve(_ id: String) async {
        await approvals.approve(id) { request in
            guard case .text(let conversation, let text) = request.item else { return .failed("Not a text.") }
            return await deliver(text, to: conversation)
        }
    }

    private func resolve(_ args: JSONValue) throws -> (Conversation, String) {
        let text = (args["text"]?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw RelayError("Write the text to send.") }
        guard text.count <= Self.maxLength else { throw RelayError("Texts can be at most 2,000 characters.") }
        if let problem = OutgoingMail.hidingProblem(subject: "", body: text) { throw RelayError(problem) }
        guard (args["chat_id"] != nil) != (args["to"] != nil) else {
            throw RelayError("Choose exactly one destination: chat_id or to.")
        }
        let conversation: Conversation
        if let chat = args["chat_id"]?.string {
            conversation = try store.conversation(chatID: chat)
        } else if case .array(let to) = args["to"], to.count == 1, let address = to[0].string {
            guard Conversation.isTextable(address) else {
                throw RelayError(
                    "Give a full phone number or a plain email address. Short codes can’t be texted.")
            }
            conversation = try store.conversation(with: address)
        } else {
            throw RelayError("Give a chat_id from messages_list_chats, or one phone number or email in to.")
        }
        guard !conversation.handles.isEmpty, conversation.handles.allSatisfy(Conversation.isTextable) else {
            throw RelayError("Doorman only texts people: not short codes or business chats.")
        }
        return (conversation, text)
    }

    private var confirming = Set<[String]>()

    private func deliver(_ text: String, to conversation: Conversation) async -> Approvals.Status {
        let key = [text.trimmingCharacters(in: .whitespacesAndNewlines)]
            + conversation.handles.map { ContactNames.key($0, northAmerican: store.names.northAmerican) }.sorted()
        guard confirming.insert(key).inserted else {
            return .failed("A matching text is already being sent. Check Messages.")
        }
        defer { confirming.remove(key) }
        let baseline: Int64
        do {
            baseline = try store.lastMessageID()
            if let id = conversation.chatID {
                let live = try store.conversation(chatID: id)
                guard !live.handles.isEmpty, live.handles.sorted() == conversation.handles.sorted() else {
                    return .failed("The people in this conversation changed. Request a new approval.")
                }
            }
        } catch {
            return .failed("Couldn’t verify the conversation. Nothing was sent.")
        }
        // A scripting error may arrive after submission. Never try another transport.
        if let id = conversation.chatID {
            try? sender.send(text, chat: id)
        } else if let handle = conversation.handles.first {
            try? sender.send(text, to: handle)
        }
        for attempt in 0..<10 {
            if attempt > 0 { await pause(.seconds(1)) }
            if (try? await store.hasSent(text, to: conversation, after: baseline)) == true { return .sent }
        }
        return .unconfirmed
    }
}
