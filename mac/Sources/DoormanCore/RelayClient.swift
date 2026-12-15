import Foundation

/// What the relay asks of the rest of the app.
public protocol RelayHandler: Sendable {
    func handle(op: String, args: JSONValue, agent: String) async -> Result<JSONValue, RelayError>
    func agentRemoved(id: String) async
    func settingsApplied(_ revision: Int) async
    func pairingRequested(_ request: PairingRequest) async
    func pairingNotice(_ notice: PairingNotice) async
    func stateChanged(_ state: RelayClient.State) async
    /// The Worker revoked every agent's access.
    func signedOutEverything() async
    /// The Worker stored a server agent's key.
    func keyAdded(id: String) async
    func agentsChanged(_ agents: [AgentSummary]) async
    /// Redaction hid something from this agent.
    func hidden(from agent: String) async
    func calendars(_ id: String, _ calendars: [CalendarInfo]?) async
    func cloudProgress(_ phase: CloudCheckPhase) async
    func cloudMailChecked(address: String?, error: String?, attempt: UUID?) async
    /// An email or event change the connector would make through iCloud, waiting for the owner.
    func approvalRequested(id: String, agent: String, item: Approvals.Item, expiresAt: Date?) async
    func approvalFinished(id: String, status: Approvals.Status) async
    func usedCloudMail(op: String, agent: String) async
}

/// Keeps one outbound WebSocket to the owner's Worker. The Mac never listens for connections.
public actor RelayClient {
    public enum State: Equatable, Sendable {
        case connecting
        case connected
        case offline(reason: String)
        /// The Worker refused this Mac; reconnecting would not help.
        case stopped(reason: String)
    }

    private let endpoint: URL
    private let key: DeviceKey
    private let handler: RelayHandler
    private var revision = 0
    private var settings: Settings
    private var task: URLSessionWebSocketTask?
    private var running = false
    /// Only a signed-in socket may carry anything but `auth`: the Worker drops the Mac for good
    /// if it sends anything else first.
    private var ready = false
    public private(set) var cloudPasswordPresent: Bool?
    /// Sign-out survives a reconnect and is sent once the Mac is signed in again.
    private var signOutPending = false

    public init(origin: URL, key: DeviceKey, settings: Settings, revision: Int, handler: RelayHandler) {
        self.revision = revision
        var components = URLComponents(url: origin, resolvingAgainstBaseURL: false)!
        components.scheme = components.scheme == "http" ? "ws" : "wss"
        components.path = "/relay"
        endpoint = components.url!
        self.key = key
        self.settings = settings
        self.handler = handler
    }

    public func start() {
        guard !running else { return }
        running = true
        Task { await self.runLoop() }
    }

    public func stop() {
        running = false
        task?.cancel(with: .normalClosure, reason: nil)
    }

    public func updateSettings(_ settings: Settings, revision: Int) async {
        guard revision > self.revision else { return }
        self.revision = revision
        self.settings = settings
        await send(.settings(settings, revision: revision))
    }

    public func openPairing() async { await send(.openPairing) }
    public func decidePairing(id: String, code: Int?) async {
        await send(.pairingDecision(id: id, code: code))
    }
    public func addKey(_ key: ServerKey, hash: String) async {
        await send(.addKey(id: key.id, name: key.name, hash: hash))
    }
    public func removeAgent(id: String) async { await send(.removeAgent(id: id)) }
    public func reconnectAfterDeployment() {
        cloudPasswordPresent = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
    }

    public func listCalendars(_ id: String) async { await send(.listCalendars(id)) }
    public func checkCloudMail() async { await send(.checkCloudMail) }
    private var waitingForResult = Set<String>()
    public func decideApproval(id: String, send approved: Bool) async {
        if approved { waitingForResult.insert(id) }
        await send(.approvalDecision(id: id, send: approved))
    }
    public func signOutEverything() async {
        signOutPending = true
        await send(.signOutEverything)
    }

    private func runLoop() async {
        var delay: Duration = .seconds(1)
        while running {
            await handler.stateChanged(.connecting)
            let outcome = await connectOnce()
            guard running else { break }
            switch outcome {
            case .refused(let reason):
                running = false
                await handler.stateChanged(.stopped(reason: reason))
            case .dropped(let reason, let wasReady):
                await handler.stateChanged(.offline(reason: reason))
                if wasReady { delay = .seconds(1) }
                try? await Task.sleep(for: delay + .milliseconds(Int.random(in: 0...500)))
                delay = min(delay * 2, .seconds(60))
            }
        }
    }

    private enum Outcome {
        case refused(String)
        case dropped(String, wasReady: Bool)
    }

    private func connectOnce() async -> Outcome {
        // A pooled connection can keep reaching the previous deployment after a binding change.
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.webSocketTask(with: endpoint)
        self.task = task
        ready = false
        task.resume()
        let keepalive = Task { await Self.keepAlive(task) }
        defer {
            ready = false
            cloudPasswordPresent = nil
            keepalive.cancel()
        }
        do {
            while true {
                guard let message = try await receive(task) else { continue }
                switch message {
                case .challenge(let nonce):
                    await transmit(.auth(signature: try key.sign(nonce)), on: task)
                case .ready(let present):
                    guard self.task === task else { return .dropped("Reconnecting", wasReady: true) }
                    cloudPasswordPresent = present
                    ready = true
                    await send(.settings(settings, revision: revision, resume: Array(waitingForResult)))
                    if signOutPending { await send(.signOutEverything) }
                    await handler.stateChanged(.connected)
                case .agentRemoved(let id):
                    await handler.agentRemoved(id: id)
                case .settingsApplied(let applied):
                    await handler.settingsApplied(applied)
                case .request(let id, let op, let args, let agent, let agentID):
                    Task {
                        let result = await Approvals.$agentID.withValue(agentID) {
                            await handler.handle(op: op, args: args, agent: agent)
                        }
                        await send(.response(id: id, result: result))
                    }
                case .pairingRequest(let request):
                    await handler.pairingRequested(request)
                case .pairingNotice(let notice):
                    await handler.pairingNotice(notice)
                case .keyAdded(let id):
                    await handler.keyAdded(id: id)
                case .agents(let agents):
                    await handler.agentsChanged(agents)
                case .hidden(let agent):
                    await handler.hidden(from: agent)
                case .calendars(let id, let calendars):
                    await handler.calendars(id, calendars)
                case .cloudCheck(let phase): await handler.cloudProgress(phase)
                case .cloudMail(let address, let error, let attempt):
                    await handler.cloudMailChecked(address: address, error: error, attempt: attempt)
                case .approval(let id, let agent, let agentID, let item, let expiresAt):
                    await Approvals.$agentID.withValue(agentID) {
                        await handler.approvalRequested(id: id, agent: agent, item: item, expiresAt: expiresAt)
                    }
                case .approvalResult(let id, let status):
                    waitingForResult.remove(id)
                    await handler.approvalFinished(id: id, status: status)
                case .activity(let op, let agent):
                    await handler.usedCloudMail(op: op, agent: agent)
                }
            }
        } catch {
            if task.closeCode.rawValue == 4001, signOutPending {
                waitingForResult.removeAll()
                signOutPending = false
                await handler.signedOutEverything()
            }
            switch task.closeCode.rawValue {
            case 4003: return .refused("This Mac isn’t the one set up for your Doorman connector.")
            case 4009: return .refused("Another Mac is connected to your Doorman connector.")
            default: return .dropped("Can’t reach your Doorman connector.", wasReady: ready)
            }
        }
    }

    /// A socket can die silently, as when the Mac sleeps, and would then swallow responses and
    /// removals. A ping that fails closes it, so the run loop reconnects.
    private static func keepAlive(_ task: URLSessionWebSocketTask) async {
        while (try? await Task.sleep(for: .seconds(30))) != nil {
            let alive = await withCheckedContinuation { done in
                task.sendPing { done.resume(returning: $0 == nil) }
            }
            if !alive {
                task.cancel(with: .goingAway, reason: nil)
                return
            }
        }
    }

    private func receive(_ task: URLSessionWebSocketTask) async throws -> HubMessage? {
        let data: Data
        switch try await task.receive() {
        case .string(let text): data = Data(text.utf8)
        case .data(let bytes): data = bytes
        @unknown default: throw RelayError("Unexpected message")
        }
        // An older app may not understand a pending approval re-offered on every connection.
        do { return try JSONDecoder().decode(HubMessage.self, from: data) }
        catch where ready { return nil }
    }

    /// Sends on the signed-in socket; anything sent while not signed in is dropped, and settings
    /// and sign-out are sent again when the Mac next signs in.
    private func send(_ message: MacMessage) async {
        guard ready, let task else { return }
        await transmit(message, on: task)
    }

    private func transmit(_ message: MacMessage, on task: URLSessionWebSocketTask) async {
        guard let data = try? JSONEncoder().encode(message) else { return }
        do { try await task.send(.string(String(decoding: data, as: UTF8.self))) }
        catch { task.cancel(with: .goingAway, reason: nil) }
    }
}
