import Foundation
import Observation

/// Emails, texts and event changes waiting for the owner's decision. Nothing an agent sends reaches
/// Mail or Messages, and none of the owner's own events change, until they approve that exact
/// request here.
@MainActor
@Observable
public final class Approvals {
    // Local tool handlers can suspend before asking for approval. Each task keeps its own caller.
    @TaskLocal public static var agentID: String?
    private var activeAgents: Set<String>?

    public func updateAgents(_ active: Set<String>) {
        activeAgents = active
        denyAll { request in
            guard let id = request.agentID else { return true }
            return !active.contains(id)
        }
    }

    public static let maxPending = 5
    public static let lifetime: TimeInterval = 24 * 60 * 60

    public struct Email: Equatable, Sendable {
        /// What Mail builds again to send; nil for an email the connector sends through iCloud.
        public let mail: OutgoingMail?
        /// What is being replied to or forwarded, as the owner should see it.
        public let context: String?
        /// The email as Mail built it: what the owner sees, and what must be sent.
        public let built: BuiltMail
        /// Recipients the owner has never emailed.
        public let newRecipients: Set<String>

        public init(mail: OutgoingMail?, context: String?, built: BuiltMail, newRecipients: Set<String>) {
            self.mail = mail
            self.context = context
            self.built = built
            self.newRecipients = newRecipients
        }
    }

    public enum Item: Equatable, Sendable {
        case email(Email)
        case text(Conversation, String)
        case event(EventChange)

        /// Why the owner might not see all of it in the approval window. The Mac's own actions
        /// refuse such items before asking; the connector's iCloud ones arrive unchecked.
        public var hidingProblem: String? {
            switch self {
            case .email(let email):
                let built = email.built
                guard (built.to + built.cc + built.bcc).allSatisfy(OutgoingMail.isPlainAddress) else {
                    return "An address isn’t a plain email address."
                }
                return OutgoingMail.hidingProblem(subject: built.subject, body: built.content)
            case .text(_, let text):
                return OutgoingMail.hidingProblem(subject: "", body: text)
            case .event(let change):
                // Only what the agent would change: the owner's own text is theirs to keep.
                guard let after = change.after else { return nil }
                let before = change.before
                return EventFields.hidingProblem(
                    after.title != before.title ? after.title : "",
                    after.location != before.location ? after.location : nil,
                    after.notes != before.notes ? after.notes : nil)
            }
        }
    }

    public struct Request: Identifiable, Equatable, Sendable {
        public let id: String
        public let item: Item
        /// The agent asking, by the name it gave when it connected.
        public let agent: String
        public let agentID: String?
        public let created: Date
        /// Carried out by the connector, which hears the owner's decision through `connectorDecides`.
        public let isConnectors: Bool

        public var email: Email? {
            if case .email(let email) = item { email } else { nil }
        }

        public var isText: Bool {
            if case .text = item { true } else { false }
        }

        public var isEventChange: Bool {
            if case .event = item { true } else { false }
        }
    }

    public enum Status: Equatable, Sendable {
        case pending, sending, sent, unconfirmed, denied, expired
        case failed(String)

        public var json: JSONValue {
            switch self {
            case .pending: .object(["status": "pending"])
            case .sending: .object(["status": "sending"])
            case .sent: .object(["status": "sent"])
            case .unconfirmed:
                .object([
                    "status": "unconfirmed",
                    "message": "Delivery is uncertain. Check the conversation or Sent before trying again.",
                ])
            case .denied: .object(["status": "denied"])
            case .expired: .object(["status": "expired"])
            case .failed(let message): .object(["status": "failed", "message": .string(message)])
            }
        }

        /// A send that just ran, as a tool result: a failure is an error.
        public func result() throws(RelayError) -> JSONValue {
            if case .failed(let message) = self { throw RelayError(message) }
            return json
        }
    }

    private var queue: [Request] = []
    public var pending: [Request] {
        let cutoff = now().addingTimeInterval(-Self.lifetime)
        return queue.filter { $0.created > cutoff }
    }
    @ObservationIgnored private var expiry: Task<Void, Never>?

    private func scheduleExpiry() {
        expiry?.cancel()
        guard let first = queue.map(\.created).min() else { expiry = nil; return }
        let delay = max(0, first.addingTimeInterval(Self.lifetime).timeIntervalSince(now()))
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            self?.expire()
            self?.scheduleExpiry()
        }
    }
    /// Tells the connector the owner's decision on one of its emails.
    public var connectorDecides: (_ id: String, _ send: Bool) -> Void = { _, _ in }
    private var finished: [String: (status: Status, at: Date, request: Request?)] = [:]
    private let now: () -> Date

    public init(now: @escaping () -> Date = Date.init) {
        self.now = now
    }

    /// Queues a request: the connector's under its `id`, or one of this Mac's under a new one.
    public func submit(_ item: Item, agent: String = "Your agent", id: String? = nil, expiresAt: Date? = nil) throws(RelayError)
        -> String
    {
        expire()
        if let activeAgents, !activeAgents.contains(Self.agentID ?? "") {
            throw RelayError("The requesting agent is no longer connected.")
        }
        guard pending.count < Self.maxPending else {
            throw RelayError(
                "\(Self.maxPending) requests are already waiting for the owner. Try again later.")
        }
        let created = min(now(), expiresAt?.addingTimeInterval(-Self.lifetime) ?? now())
        guard created.addingTimeInterval(Self.lifetime) > now() else { throw RelayError("Approval expired.") }
        let request = Request(
            id: id ?? UUID().uuidString.lowercased(), item: item, agent: agent, agentID: Self.agentID, created: created,
            isConnectors: id != nil)
        queue.append(request)
        scheduleExpiry()
        return request.id
    }

    /// What the connector reports became of one of its emails.
    public func record(_ id: String, _ status: Status) {
        queue.removeAll { $0.isConnectors && $0.id == id }
        finish(id, status)
    }

    /// The answer to `approval_status`, for an email or a text.
    public func status(args: JSONValue) -> Result<JSONValue, RelayError> {
        status(of: args["approval_id"]?.string ?? "").map { .success($0.json) }
            ?? .failure(RelayError("Unknown approval_id."))
    }

    public func status(of id: String) -> Status? {
        expire()
        if pending.contains(where: { $0.id == id }) { return .pending }
        return finished[id]?.status
    }

    /// The Hub re-offers pending requests on reconnect. Replay only the exact item approved.
    public func resume(_ id: String, item: Item, agent: String, allowed: Bool) -> Bool {
        guard let status = status(of: id) else { return false }
        if status != .pending {
            let request = finished[id]?.request
            connectorDecides(id, allowed && status == .sending && request?.item == item && request?.agent == agent && request?.agentID == Self.agentID)
        } else if let request = pending.first(where: { $0.id == id && $0.isConnectors }) {
            if !allowed || request.item != item || request.agent != agent || request.agentID != Self.agentID { deny(id) }
        } else {
            connectorDecides(id, false)
        }
        return true
    }

    public func deny(_ id: String) {
        denyAll { $0.id == id }
    }

    /// Denies everything waiting, or only what `matching` picks, when the owner pauses, lowers a
    /// level or signs out.
    public func denyAll(matching: (Request) -> Bool = { _ in true }) {
        for request in pending where matching(request) {
            finish(request.id, .denied)
            if request.isConnectors { connectorDecides(request.id, false) }
        }
        queue.removeAll(where: matching)
    }

    /// Sends the request through `send`, which must build, verify and send it.
    public func approve(_ id: String, send: (Request) async -> Status) async {
        expire()
        guard let index = queue.firstIndex(where: { $0.id == id }) else { return }
        let request = queue.remove(at: index)
        finish(request.id, .sending, request: request.isConnectors ? request : nil)
        if request.isConnectors { return connectorDecides(request.id, true) }
        finish(request.id, await send(request))
    }

    private func finish(_ id: String, _ status: Status, request: Request? = nil) {
        finished[id] = (status, now(), request)
    }

    private func expire() {
        let cutoff = now().addingTimeInterval(-Self.lifetime)
        for request in queue where request.created <= cutoff { finish(request.id, .expired) }
        queue.removeAll { $0.created <= cutoff }
        finished = finished.filter { $0.value.at >= cutoff }
    }
}
