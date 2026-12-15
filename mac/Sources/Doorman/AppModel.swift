import AppKit
import Contacts
import DoormanCore
import Observation
import OSLog

@MainActor
@Observable
final class AppModel {
    var connection: RelayClient.State = .offline(reason: "Not set up yet")
    var setup: SetupStage = .token
    let isSnapshot: Bool
    private(set) var isSetUp = false
    /// The saved Cloudflare token is gone or revoked, so the connector can't be updated.
    private(set) var needsNewToken = false
    var pairing: PairingStage = .waiting(until: .now)
    private var settingsRevision = 0
    private let confirmation = SettingsConfirmation()
    var settingsPending: Bool { confirmation.pending }
    var showSettingsWarning: Bool {
        settingsPending && (connection != .connected || confirmation.delayed)
    }

    fileprivate func applied(_ revision: Int) {
        confirmation.applied(revision)
    }

    var settings: Settings {
        didSet {
            guard !isSnapshot else { return }
            if !settings.mail || settings.cloudMail { mailLaunchFailed = false }
            if settings.mail, !settings.cloudMail, settings.mailLevel != .read,
                !oldValue.mail || oldValue.mailLevel == .read
            {
                askToControl(MacSetup.mail)
            }
            if settings.messages, settings.messagesLevel == .send,
                !oldValue.messages || oldValue.messagesLevel != .send
            {
                askToControl(MacSetup.messages)
            }
            if settings.calendar, !oldValue.calendar, EventKitCalendar.canAsk { allowCalendar() }
            if settings.cloudMail != oldValue.cloudMail {
                approvals.denyAll { !$0.isText }
                closeCalendars()
            }
            if settings.calendarRules != oldValue.calendarRules {
                approvals.denyAll(matching: \.isEventChange)
                calendarActions.rules = settings.calendarRules
            }
            if !settings.calendar { closeCalendars() }
            if settings.timeZone != oldValue.timeZone { approvals.denyAll(matching: \.isEventChange) }
            if settings.redaction && !oldValue.redaction {
                approvals.denyAll { $0.email?.mail?.kind == .forward }
            }
            if !settings.allows("mail_send") { approvals.denyAll { $0.email != nil } }
            if !settings.allows("messages_send") { approvals.denyAll(matching: \.isText) }
            if !settings.allows("calendar_update_event") { approvals.denyAll(matching: \.isEventChange) }
            do { try ProtectedPreferences.save(JSONEncoder().encode(settings), "settings") }
            catch { notice = "Settings couldn’t be saved. They may revert when Doorman restarts." }
            settingsRevision += 1
            confirmation.begin(settingsRevision)
            Task { await relay?.updateSettings(settings, revision: settingsRevision) }
        }
    }
    /// Kept in settings so the connector stops too, including mail it reaches through iCloud.
    var paused: Bool {
        get { settings.paused }
        set {
            settings.paused = newValue
            if newValue { approvals.denyAll() }
        }
    }
    /// A one-line result to show in the menu, such as a completed sign-out.
    var notice: String?
    /// The approval request whose Send button is enabled.
    var armedApproval: String?
    /// Agents with access as the Worker last reported them. Key secrets are never kept.
    var agents: [AgentSummary] = []
    /// Agents the owner removed that the Worker hasn't yet confirmed gone, shown as removing.
    var removingAgents = Set<String>() {
        didSet { if !isSnapshot { Preferences.pendingAgentRemovals = removingAgents } }
    }
    var activity = ActivityLog() {
        didSet { if !isSnapshot { Preferences.activity = activity } }
    }
    private let accessRefresh = PanelRefresh()
    private let automationRefresh = PanelRefresh()
    private(set) var hasFullDiskAccess = true
    private(set) var hasCalendarAccess = true
    private(set) var mailLaunchFailed = false
    private var mailObservation: NSObjectProtocol?
    /// False once the owner refused Doorman control of Mail; drafts and sending fail until allowed.
    private(set) var mayControlMail = true
    /// False once the owner refused Doorman control of Messages; sending texts fails until allowed.
    private(set) var mayControlMessages = true
    var opensAtLogin = false {
        didSet { if !isSnapshot { MacSetup.opensAtLogin = opensAtLogin } }
    }
    /// The iCloud password the connector holds, which lets mail work while this Mac is off. Whether
    /// mail goes that way is `settings.cloudMail`, so the owner can switch it off and back on.
    enum CloudMail: Equatable {
        case none, checking, removing, uncertain, checkingRemoval, removalFailed, removalUnknown, waitingForConnector
        case saved(address: String)
        case failed(String)
    }
    var cloudMail: CloudMail = .none
    private var resolvingRemoval: Bool {
        switch cloudMail {
        case .removing, .checkingRemoval, .removalFailed, .removalUnknown, .waitingForConnector: true
        default: false
        }
    }
    /// What the owner is typing to turn cloud mail on, while the form is open in the Mail card.
    struct CloudSetup: Equatable {
        var address = ""
        var password = ""
        var showsPassword = false
    }
    var cloudSetup: CloudSetup?
    private var cloudAttempt = UUID()
    private var verification: CloudVerification?
    private var cloudIntent: CloudVerification.Intent = .recover
    private var reconnectRequested = false
    var cloudProblem = "Couldn’t check whether Cloudflare saved your password."
    private let cloudLog = Logger(subsystem: "io.github.jjpetrisko.doorman", category: "CloudCheck")
    var cloudPhase: CloudCheckPhase?
    fileprivate func cloudProgress(_ phase: CloudCheckPhase) {
        cloudLog.notice("Checking \(phase.rawValue, privacy: .public)")
        if cloudMail != .removing { cloudPhase = phase }
        if phase == .incoming || phase == .outgoing { reconnectRequested = false }
    }
    /// Agents whose iCloud emails the owner approved, until the connector says what happened.
    fileprivate var connectorSends: [String: (agent: String, done: Activity.Action)] = [:]
    /// A key the Worker has confirmed, shown once until the owner closes it.
    var newKey: (key: ServerKey, secret: String)?
    var keyMessage: String?
    var keyName = ""
    private var pendingKey: (key: ServerKey, secret: String)?

    @ObservationIgnored private(set) lazy var windows = Windows(model: self)
    private var relay: RelayClient?
    private let names = ContactNames()
    private let operations: Operations
    private(set) var showsContactNames = false
    let approvals = Approvals()
    @ObservationIgnored private(set) lazy var updates = Updates { [unowned self] in
        activeOperations == 0 && connectorSends.isEmpty && approvals.pending.isEmpty
            && cloudMail != .checking && cloudMail != .removing && cloudMail != .checkingRemoval
    }
    private var activeOperations = 0
    let mailActions: MailActions
    let textActions: TextActions
    let calendarActions: CalendarActions

    /// A model that only shows: it connects to nothing and saves nothing. For `--snapshot`.
    init(showing settings: Settings, agents: [AgentSummary], activity: ActivityLog,
        configured: Bool = true, settingsPending: Bool = false
    ) {
        isSnapshot = true
        operations = Operations()
        mailActions = MailActions(store: MailStore(), composer: MailScript(), approvals: approvals, defaults: nil)
        textActions = TextActions(store: MessagesStore(), sender: MessagesScript(), approvals: approvals)
        calendarActions = CalendarActions(store: EventKitCalendar(), approvals: approvals)
        self.settings = settings
        self.agents = agents
        self.activity = activity
        connection = .connected
        if settingsPending { confirmation.begin(settingsRevision) }
        isSetUp = configured
    }

    init() {
        isSnapshot = false
        let origin = Preferences.origin
        isSetUp = origin != nil
        removingAgents = Preferences.pendingAgentRemovals
        activity = Preferences.activity
        if Preferences.cloudRemovalPending {
            cloudMail = .checkingRemoval
        } else {
            cloudMail = Preferences.cloudChangePending ? .uncertain : Preferences.cloudMailAddress.map { .saved(address: $0) } ?? .none
        }
        let messages = MessagesStore(names: names)
        operations = Operations(messages: messages)
        mailActions = MailActions(store: MailStore(), composer: MailScript(), approvals: approvals)
        textActions = TextActions(store: messages, sender: MessagesScript(), approvals: approvals)
        calendarActions = CalendarActions(
            store: EventKitCalendar(), approvals: approvals, added: Preferences.addedEvents,
            addedChanged: { Preferences.addedEvents = $0 })
        settings = Preferences.settings
        calendarActions.rules = settings.calendarRules
        _ = updates
        approvals.connectorDecides = { [weak self] id, send in
            Task { await self?.relay?.decideApproval(id: id, send: send) }
        }
        loadContactNames()
        NotificationCenter.default.addObserver(
            forName: .CNContactStoreDidChange, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.loadContactNames() } }
        NotificationCenter.default.addObserver(forName: .NSSystemTimeZoneDidChange, object: nil, queue: .main)
        {
            [weak self] _ in
            MainActor.assumeIsolated {
                NSTimeZone.resetSystemTimeZone()
                self?.settings.timeZone = TimeZone.current.identifier
            }
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.checkSetup() } }
        mailObservation = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                app.bundleIdentifier == MacSetup.mail else { return }
            MainActor.assumeIsolated {
                self?.mailLaunchFailed = false
                self?.checkSetup()
            }
        }
        MacSetup.openAtLoginOnFirstLaunch()
        opensAtLogin = MacSetup.opensAtLogin
        checkSetup()
        if let origin {
            connect(to: origin)
            Task {
                await updateConnector()
                if cloudMail == .checkingRemoval { await confirmRemoval() }
                else if cloudMail == .uncertain { checkCloudPassword() }
            }
        } else {
            // After launch finishes: a window ordered front during init doesn't appear.
            Task { self.windows.show(.setup) }
        }
    }

    /// Puts the connector in the owner's Cloudflare account and connects to it.
    func setUp(token: String) {
        guard !setup.inProgress else { return }
        let firstTime = !isSetUp
        setup = .deploying
        Task {
            do {
                let bundle = try await Self.workerBundle()
                let installation = try CloudflareDeployer.Installation.load(configured: !firstTime)
                if firstTime {
                    try ProtectedPreferences.save(JSONEncoder().encode(settings), "settings")
                    try ProtectedPreferences.save(JSONEncoder().encode([String]()), "addedEvents")
                    calendarActions.added = []
                }
                let origin = try await CloudflareDeployer(token: token).deploy(
                    bundle, devicePublicKey: try DeviceKey.loadOrCreate().publicKey, installation: installation,
                    retrying: { @MainActor retrying in
                        self.setup = retrying ? .retrying : .deploying
                    })
                try CloudflareToken.save(token)
                try ProtectedPreferences.save(Data(origin.absoluteString.utf8), "origin")
                Preferences.workerVersion = bundle.version
                needsNewToken = false
                if firstTime {
                    isSetUp = true
                    setup = .done
                    connect(to: origin)
                } else {
                    setup = .token
                    windows.close(.setup)
                }
            } catch {
                setup = .failed(error.localizedDescription)
            }
        }
    }

    /// Brings the owner's connector up to the version this app carries, or checks the token still
    /// works. Other failures wait for the next launch: the connector keeps working meanwhile.
    private func updateConnector() async {
        let bundled = try? await Self.workerBundle()
        guard let token = CloudflareToken.load() else {
            needsNewToken = true
            return
        }
        let deployer = CloudflareDeployer(token: token)
        do {
            guard let bundle = bundled, bundle.version != Preferences.workerVersion,
                let key = try? DeviceKey.loadOrCreate()
            else { return try await deployer.verify() }
            _ = try await deployer.deploy(
                bundle, devicePublicKey: key.publicKey, installation: try .load(configured: true))
            Preferences.workerVersion = bundle.version
            await relay?.reconnectAfterDeployment()
        } catch let error as CloudflareError where error.accessDenied {
            notice = error.localizedDescription
            needsNewToken = true
        } catch {
            notice = "Couldn’t check or update your connector. \(error.localizedDescription)"
        }
    }

    /// Asks macOS once; after a refusal only Settings can allow it.
    func showContactNames() {
        guard CNContactStore.authorizationStatus(for: .contacts) == .notDetermined else {
            NSWorkspace.shared.open(
                URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Contacts")!)
            return
        }
        Task {
            _ = try? await CNContactStore().requestAccess(for: .contacts)
            loadContactNames()
        }
    }

    private func loadContactNames(allowed: Bool = ContactNames.isAllowed) {
        if showsContactNames != allowed { accessRefresh.invalidate() }
        showsContactNames = allowed
        let names = names
        Task.detached { names.reload() }
    }

    func replaceToken() {
        if !setup.inProgress { setup = .token }
        windows.show(.setup)
    }

    @concurrent private static func workerBundle() async throws -> WorkerBundle {
        guard let script = Bundle.main.url(forResource: "worker", withExtension: "js"),
            let config = Bundle.main.url(forResource: "worker", withExtension: "json")
        else {
            throw CloudflareError(
                message: "This copy of Doorman is missing its connector. Download it again.")
        }
        return try WorkerBundle(script: Data(contentsOf: script), config: Data(contentsOf: config))
    }

    private func prepareApp(_ app: String) async -> Bool {
        let ready = await MacSetup.startHidden(app)
        if app == MacSetup.mail, !Task.isCancelled, settings.allowsLocal("mail_read") {
            mailLaunchFailed = !ready
        }
        return ready
    }

    enum CalendarList {
        case closed, loading(String), failed, loaded([CalendarInfo])
    }
    var calendarList = CalendarList.closed

    func closeCalendars() { calendarList = .closed }

    func loadCalendars() {
        let id = UUID().uuidString
        calendarList = .loading(id)
        Task {
            if settings.cloudMail {
                await relay?.listCalendars(id)
                try? await Task.sleep(for: .seconds(30))
                receivedCalendars(id, nil)
            } else {
                receivedCalendars(id, try? await EventKitCalendar.options())
            }
        }
    }

    fileprivate func receivedCalendars(_ id: String, _ options: [CalendarInfo]?) {
        guard case .loading(let expected) = calendarList, id == expected else { return }
        calendarList = options.map { .loaded($0.sorted { ($0.account, $0.title) < ($1.account, $1.title) }) } ?? .failed
    }

    func checkSetup() {
        guard !isSnapshot else { return }
        accessRefresh.start {
            (disk: MacSetup.hasFullDiskAccess, calendar: EventKitCalendar.hasAccess,
                contacts: ContactNames.isAllowed)
        } apply: { [weak self] status in
            guard let self else { return }
            hasFullDiskAccess = status.disk
            hasCalendarAccess = status.calendar
            if showsContactNames != status.contacts { loadContactNames(allowed: status.contacts) }
        }
        automationRefresh.start {
            (mail: MacSetup.mayControl(MacSetup.mail, ask: false),
                messages: MacSetup.mayControl(MacSetup.messages, ask: false))
        } apply: { [weak self] status in
            if let mail = status.mail { self?.mayControlMail = mail }
            if let messages = status.messages { self?.mayControlMessages = messages }
        }
    }

    /// macOS asks the owner once; after they've answered, only Settings can change it.
    func allowCalendar() {
        guard EventKitCalendar.canAsk else { return grantCalendarAccess() }
        Task {
            _ = await EventKitCalendar.requestAccess()
            accessRefresh.invalidate()
            hasCalendarAccess = EventKitCalendar.hasAccess
            checkSetup()
        }
    }

    /// Asked when the owner picks a level that needs it, so macOS's prompt answers their own click
    /// rather than appearing mid-request. The app must be running for macOS to ask.
    private func askToControl(_ app: String) {
        // Off the main thread: starting the app and macOS's prompt both wait.
        Task {
            if app == MacSetup.mail && (!settings.mail || settings.cloudMail) { return }
            guard await prepareApp(app) else { return }
            let allowed = await Task.detached { MacSetup.mayControl(app, ask: true) }.value
            await MainActor.run {
                guard let allowed else { return }
                self.automationRefresh.invalidate()
                if app == MacSetup.mail {
                    self.mayControlMail = allowed
                } else {
                    self.mayControlMessages = allowed
                }
            }
        }
    }

    private func grantCalendarAccess() {
        MacSetup.openCalendarSettings()
        Task {
            for _ in 0..<90 where !hasCalendarAccess {
                try? await Task.sleep(for: .seconds(2))
                checkSetup()
            }
        }
    }

    /// Settings sends no notice when access is granted, so look for a few minutes after sending
    /// the owner there.
    func grantFullDiskAccess() {
        MacSetup.openFullDiskAccess()
        Task {
            for _ in 0..<90 where !hasFullDiskAccess {
                try? await Task.sleep(for: .seconds(2))
                checkSetup()
            }
        }
    }

    func connect(to origin: URL) {
        do {
            let relay = RelayClient(
                origin: origin, key: try DeviceKey.loadOrCreate(), settings: settings,
                revision: settingsRevision, handler: Handler(model: self))
            confirmation.begin(settingsRevision)
            self.relay = relay
            Task {
                await relay.start()
                if Preferences.signOutPending { await relay.signOutEverything() }
            }
        } catch {
            connection = .stopped(reason: "Doorman couldn’t create its device key.")
        }
    }

    func addAgent() {
        defer { windows.show(.pairing) }
        guard connection == .connected else {
            pairing = .offline
            return
        }
        pairing = .waiting(until: .now.addingTimeInterval(5 * 60))
        Task { await relay?.openPairing() }
    }

    var creatingKey: Bool { pendingKey != nil }

    func dismissKey() {
        if let secret = newKey?.secret, NSPasteboard.general.string(forType: .string)?.contains(secret) == true {
            NSPasteboard.general.clearContents()
        }
        if let id = pendingKey?.key.id {
            removingAgents.insert(id)
            Task { await relay?.removeAgent(id: id) }
        }
        newKey = nil
        pendingKey = nil
        keyName = ""
        keyMessage = nil
    }

    func createKey(name: String) {
        guard !creatingKey, newKey == nil else { return }
        guard ServerKey.validName(name) else {
            keyMessage = "Enter a name of up to 60 characters."
            return
        }
        guard connection == .connected, !Preferences.signOutPending else {
            keyMessage = "Doorman isn’t connected to your connector right now. Try again once it is."
            return
        }
        let key = ServerKey(name: name)
        let (secret, hash) = ServerKey.makeSecret()
        pendingKey = (key, secret)
        keyMessage = "Creating…"
        Task {
            await relay?.addKey(key, hash: hash)
            try? await Task.sleep(for: .seconds(10))
            if pendingKey?.key.id == key.id {
                dismissKey()
                keyMessage = "Your connector didn’t confirm the key. Try again."
            }
        }
    }

    fileprivate func keyAdded(id: String) {
        guard let pending = pendingKey, pending.key.id == id else { return }
        pendingKey = nil
        keyMessage = nil
        newKey = pending
    }

    /// Keep retrying until the connector explicitly acknowledges the removal.
    func removeAgent(_ agent: AgentSummary) {
        removingAgents.insert(agent.id)
        approvals.updateAgents(Set(agents.map(\.id)).subtracting(removingAgents))
        Task { await relay?.removeAgent(id: agent.id) }
    }

    fileprivate func agentsChanged(_ agents: [AgentSummary]) {
        self.agents = agents
        approvals.updateAgents(Set(agents.map(\.id)).subtracting(removingAgents))
    }

    func decide(_ request: PairingRequest, code: Int?) {
        guard case .request(let current) = pairing, current.id == request.id else { return }
        guard connection == .connected else { pairing = .offline; return }
        pairing = .checking(id: request.id, clientName: request.clientName)
        Task { await relay?.decidePairing(id: request.id, code: code) }
        Task {
            try? await Task.sleep(for: .seconds(15))
            if case .checking(let id, _) = pairing, id == request.id { pairing = .unconfirmed }
        }
    }

    func decide(_ request: Approvals.Request, send: Bool) {
        let (done, denied): (Activity.Action, Activity.Action) =
            switch request.item {
            case .email: (.sent, .denied)
            case .text: (.sentText, .deniedText)
            case .event: (.changedEventForAgent, .deniedEvent)
            }
        guard send else {
            approvals.deny(request.id)
            activity.record(denied, by: request.agent)
            return
        }
        Task {
            guard approvals.status(of: request.id) == .pending else { return }
            guard request.isText || request.isConnectors == settings.cloudMail else {
                approvals.deny(request.id)
                return
            }
            activeOperations += 1
            defer { activeOperations -= 1 }
            if request.isConnectors {
                connectorSends[request.id] = (request.agent, done)
                await approvals.approve(request.id) { _ in .sending }
                watchConnectorResult(request.id)
                return
            }
            if !request.isEventChange {
                let ready = await prepareApp(request.isText ? MacSetup.messages : MacSetup.mail)
                guard !Task.isCancelled, approvals.pending.contains(request) else { return }
                if !ready && !request.isText {
                    await approvals.approve(request.id) { _ in .failed("Mail couldn’t open. Nothing was sent.") }
                    return
                }
            }
            switch request.item {
            case .email: await mailActions.approve(request.id)
            case .text: await textActions.approve(request.id)
            case .event: await calendarActions.approve(request.id)
            }
            switch approvals.status(of: request.id) {
            case .sent: activity.record(done, by: request.agent)
            case .unconfirmed: activity.record(.unconfirmed, by: request.agent)
            default: break
            }
        }
    }

    /// Showing everything is the owner's call, made only after they read what it risks.
    /// A protection the owner is turning off, waiting for them to confirm in the panel. Shown
    /// there, not in an alert window, because opening another window closes the menu.
    struct Risk {
        /// The switch it belongs to, so the panel shows it there.
        let id: String
        let title: String, detail: String, keep: String, allow: String
        let apply: @MainActor () -> Void
    }
    var risk: Risk?

    func setRedaction(_ on: Bool) {
        guard !on else { return settings.redaction = true }
        risk = Risk(
            id: "redaction", title: "Show agents everything?",
            detail:
                "Agents will see sign-in codes, password reset links and security emails. If an email or text tricks an agent, it could use them to take over your accounts.",
            keep: "Keep Hidden", allow: "Show Everything", apply: { self.settings.redaction = false })
    }

    /// `kind` names what's approved, such as "sending texts"; `danger` says what a tricked agent could do.
    func setApproval(
        _ on: Bool, for approval: WritableKeyPath<DoormanCore.Settings, Bool>, of kind: String, danger: String
    ) {
        guard !on else { return settings[keyPath: approval] = true }
        risk = Risk(
            id: kind, title: "Let your agent decide?",
            detail: "Doorman won’t ask before \(kind). \(danger)",
            keep: "Keep Approving", allow: "Let Agent Decide",
            apply: { self.settings[keyPath: approval] = false })
    }

    func confirmDisconnectAll() {
        risk = Risk(
            id: "agents", title: "Disconnect all agents?",
            detail:
                "Agents lose access when the connector receives this request. You can add them again.",
            keep: "Cancel", allow: "Disconnect All", apply: signOutEverything)
    }

    func decideRisk(allow: Bool) {
        if allow { risk?.apply() }
        risk = nil
    }

    func reviewApproval() {
        windows.show(.approval)
    }

    func signOutEverything() {
        Preferences.signOutPending = true
        approvals.denyAll()
        notice =
            connection == .connected
            ? "Disconnecting all agents…"
            : "All agents will be disconnected as soon as Doorman is back online."
        Task { await relay?.signOutEverything() }
    }

    // MARK: Cloud mail

    /// Gives the connector the iCloud password, then has it sign in. Saving the secret deploys the
    /// connector again, so the check is repeated until the new deployment answers.
    func turnOnCloudMail() {
        switch cloudMail {
        case .none, .failed, .uncertain: break
        default: return
        }
        guard let setup = cloudSetup else { return }
        let address = setup.address.trimmingCharacters(in: .whitespacesAndNewlines)
        let password = setup.password.trimmingCharacters(in: .whitespacesAndNewlines)
        guard OutgoingMail.isPlainAddress(address), !password.isEmpty else { return }
        let attempt = UUID()
        let account = ["address": address, "password": password, "name": NSFullUserName(), "attempt": attempt.uuidString]
        guard let data = try? JSONSerialization.data(withJSONObject: account),
            let secret = String(data: data, encoding: .utf8)
        else { return }
        cloudAttempt = attempt
        cloudIntent = .enable(address: address, attempt: attempt)
        cloudPhase = nil
        cloudMail = .checking
        Preferences.cloudChangePending = true
        Task {
            do {
                try await changeConnector(.set(secret))
            } catch {
                // A dropped upload response does not tell us whether the write committed.
                try? await Task.sleep(for: .seconds(3))
                guard let stored = try? await cloudPasswordPresent() else {
                    pauseCloudSetup("Couldn’t check whether Cloudflare saved your password.")
                    return
                }
                if !stored {
                    Preferences.cloudMailAddress = nil
                    Preferences.cloudChangePending = false
                    cloudMail = .failed(error.localizedDescription)
                    return
                }
            }
            cloudSetup = nil
            verification = CloudVerification(cloudIntent)
            await relay?.reconnectAfterDeployment()
            await waitForCloudCheck(attempt)
        }
    }

    private func cloudPasswordPresent() async throws -> Bool {
        guard let token = CloudflareToken.load() else {
            needsNewToken = true
            throw CloudflareError(message: "Paste a new Cloudflare token first.")
        }
        let bundle = try await Self.workerBundle()
        return try await CloudflareDeployer(token: token).hasCloudPassword(
            bundle, installation: .load(configured: true))
    }

    func enableSavedCloudMail() {
        guard case .saved(let address) = cloudMail else { return }
        cloudIntent = .enable(address: address, attempt: nil)
        cloudMail = .uncertain
        checkCloudPassword()
    }

    func checkCloudPassword() {
        guard cloudMail == .uncertain else { return }
        cloudPhase = nil
        cloudMail = .checking
        let attempt = UUID()
        cloudAttempt = attempt
        Task {
            guard let stored = try? await cloudPasswordPresent() else {
                pauseCloudSetup("Couldn’t check whether Cloudflare saved your password.")
                return
            }
            cloudLog.notice("Cloudflare binding present: \(stored, privacy: .public)")
            if !stored {
                Preferences.cloudMailAddress = nil
                Preferences.cloudChangePending = false
                cloudIntent = .recover
                cloudMail = settings.cloudMail ? .none : .failed("No password is saved. Enter an app-specific password to connect.")
                return
            }
            verification = CloudVerification(cloudIntent)
            await waitForCloudCheck(attempt)
        }
    }

    private func pauseCloudSetup(_ message: String) {
        verification = nil
        reconnectRequested = false
        cloudSetup = nil
        cloudProblem = message
        cloudMail = .uncertain
    }

    private func waitForCloudCheck(_ attempt: UUID) async {
        var remaining = 23
        while remaining > 0 {
            guard cloudAttempt == attempt, verification != nil else { return }
            if reconnectRequested || (remaining == 20 && cloudPhase == nil) {
                reconnectRequested = false
                cloudPhase = nil
                cloudLog.notice("Opening a fresh connection for iCloud verification")
                await relay?.reconnectAfterDeployment()
                guard cloudAttempt == attempt, verification != nil else { return }
            }
            remaining -= 1
            await relay?.checkCloudMail()
            try? await Task.sleep(for: .seconds(4))
        }
        guard cloudAttempt == attempt, verification != nil else { return }
        cloudLog.notice("No final reply")
        pauseCloudSetup(CloudVerification.retryMessage(cloudPhase))
    }

    func removeCloudPassword() {
        guard !settings.cloudMail else { return }
        switch cloudMail {
        case .saved, .uncertain, .removalFailed, .removalUnknown: break
        default: return
        }
        cloudIntent = .recover
        Preferences.cloudRemovalPending = true
        Preferences.cloudChangePending = false
        cloudMail = .removing
        Task {
            do { try await changeConnector(.remove) }
            catch {
                let failure = error as? CloudflareError
                cloudLog.notice("Password removal unconfirmed. HTTP \(failure?.responseStatus ?? 0, privacy: .public) provider code \(failure?.providerCode ?? 0, privacy: .public)")
                if failure?.accessDenied == true { needsNewToken = true }
            }
            cloudMail = .checkingRemoval
            await confirmRemoval()
        }
    }

    func checkRemovalStatus() {
        guard cloudMail == .removalUnknown || cloudMail == .waitingForConnector else { return }
        cloudMail = .checkingRemoval
        Task { await confirmRemoval() }
    }

    func keepCloudPassword() {
        guard cloudMail == .removalFailed else { return }
        Preferences.cloudRemovalPending = false
        if let address = Preferences.cloudMailAddress {
            cloudMail = .saved(address: address)
        } else {
            cloudMail = .uncertain
            checkCloudPassword()
        }
    }

    private func confirmRemoval() async {
        let result = await PasswordRemoval.confirm { try await self.cloudPasswordPresent() }
        switch result {
        case .removed:
            cloudLog.notice("Cloudflare confirms removal. Waiting for the running connector")
            guard let relay, await PasswordRemoval.waitForConnector(
                reconnect: { await relay.reconnectAfterDeployment() },
                present: { await relay.cloudPasswordPresent },
                refreshStale: { [weak self] in
                    guard let self, self.cloudMail == .checkingRemoval else { return }
                    // The secret API doesn't accept a deployment strategy. Apply the cleared
                    // settings immediately without resubmitting a password or another DELETE.
                    do { try await self.changeConnector(.reloadAfterRemoval) }
                    catch { self.cloudLog.notice("Couldn’t refresh the cleared connector") }
                }
            ) else {
                cloudMail = .waitingForConnector
                return
            }
            Preferences.cloudMailAddress = nil
            Preferences.cloudChangePending = false
            Preferences.cloudRemovalPending = false
            cloudPhase = nil
            cloudMail = .none
            cloudLog.notice("Password removal verified")
        case .stillSaved:
            cloudLog.notice("Password still saved")
            cloudMail = .removalFailed
        case .unknown:
            cloudLog.notice("Removal status unknown")
            cloudMail = .removalUnknown
        }
    }

    private func changeConnector(_ change: CloudflareDeployer.CloudAccountChange) async throws {
        let bundle = try await Self.workerBundle()
        guard let token = CloudflareToken.load() else {
            needsNewToken = true
            throw CloudflareError(message: "Paste a new Cloudflare token first.")
        }
        let deployer = CloudflareDeployer(token: token)
        _ = try await deployer.deploy(
            bundle, devicePublicKey: try DeviceKey.loadOrCreate().publicKey,
            installation: try .load(configured: true), cloudAccount: change)
        if case .remove = change { return }
        Preferences.workerVersion = bundle.version
    }

    fileprivate func cloudMailChecked(address: String?, error: String?, attempt: UUID?) {
        let outcome = address == nil ? "missing" : error == nil ? "verified" :
            error == "iCloud refused the password." ? "rejected" : "unavailable"
        cloudLog.notice("Connector reply: \(outcome, privacy: .public)")
        guard let decision = verification?.receive(address: address, attempt: attempt, error: error, phase: cloudPhase) else {
            guard cloudMail != .checking, !resolvingRemoval, cloudMail != .uncertain else { return }
            if case .failed = cloudMail { return }
            if address == nil, case .saved = cloudMail {
                cloudMail = .uncertain
                checkCloudPassword()
                return
            }
            if let error, address != nil {
                pauseCloudSetup(error == "iCloud refused the password."
                    ? "iCloud rejected the saved password. Replace it to reconnect."
                    : CloudVerification.retryMessage(cloudPhase))
                return
            }
            if address != nil { cloudSetup = nil }
            Preferences.cloudMailAddress = address
            cloudMail = address.map { .saved(address: $0) } ?? .none
            return
        }
        switch decision {
        case .wait: break
        case .reconnect: reconnectRequested = true
        case .retry(let message): pauseCloudSetup(message)
        case .verified(let address, let enable):
            verification = nil
            reconnectRequested = false
            cloudIntent = .recover
            Preferences.cloudMailAddress = address
            Preferences.cloudChangePending = false
            cloudMail = .saved(address: address)
            cloudSetup = nil
            if enable { settings.cloudMail = true }
        }
    }

    fileprivate func connected() {
        connection = .connected
        for id in removingAgents { Task { await relay?.removeAgent(id: id) } }
        if cloudMail == .waitingForConnector {
            Task {
                if await relay?.cloudPasswordPresent == false, cloudMail == .waitingForConnector {
                    checkRemovalStatus()
                }
            }
        } else if verification != nil || (cloudMail != .checking && !resolvingRemoval && cloudMail != .uncertain) {
            Task {
                let present = await relay?.cloudPasswordPresent
                if present == false, cloudMail == .none {
                    cloudLog.notice("Connected without an iCloud password")
                    return
                }
                guard !resolvingRemoval else { return }
                await relay?.checkCloudMail()
            }
        }
    }

    fileprivate func connectorAsks(id: String, agent: String, item: Approvals.Item, expiresAt: Date?) {
        let isEvent = if case .event = item { true } else { false }
        let allowed = settings.cloudMail && !paused && !Preferences.signOutPending && item.hidingProblem == nil
            && settings.allows(isEvent ? "calendar_update_event" : "mail_send")
        if approvals.resume(id, item: item, agent: agent, allowed: allowed) { return }
        guard allowed,
            (try? approvals.submit(item, agent: agent, id: id, expiresAt: expiresAt)) != nil
        else {
            Task { await relay?.decideApproval(id: id, send: false) }
            return
        }
        activity.record(isEvent ? .askedToChangeEvent : .askedToSend, by: agent)
        windows.show(.approval)
    }

    // A lost reply must not hold automatic updates indefinitely.
    private func watchConnectorResult(_ id: String) {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(120))
            if self?.connectorSends[id] != nil {
                self?.connectorFinished(id: id, status: .unconfirmed)
            }
        }
    }

    fileprivate func connectorFinished(id: String, status: Approvals.Status) {
        approvals.record(id, status)
        guard let (agent, done) = connectorSends.removeValue(forKey: id) else { return }
        if status == .sent { activity.record(done, by: agent) }
        if status == .unconfirmed { activity.record(.unconfirmed, by: agent) }
    }

    fileprivate func connectorUsed(op: String, agent: String) {
        guard let action = op == "mail_send" ? .sentWithoutAsking : ActivityLog.action(for: op) else {
            return
        }
        activity.record(action, by: agent)
    }

    private func accessError(for op: String) -> RelayError? {
        guard let caller = Approvals.agentID, !removingAgents.contains(caller),
            agents.contains(where: { $0.id == caller })
        else { return RelayError("Agent access is not confirmed. Try again once connected.") }
        if paused { return RelayError("The owner paused Doorman on their Mac.") }
        if Preferences.signOutPending {
            return RelayError("The owner disconnected all agents in Doorman.")
        }
        guard settings.allowsLocal(op) else {
            return RelayError("The owner hasn’t allowed this on their Mac.")
        }
        return nil
    }

    fileprivate func handle(op: String, args: JSONValue, agent: String) async -> Result<JSONValue, RelayError>
    {
        if let error = accessError(for: op) { return .failure(error) }
        activeOperations += 1
        defer { activeOperations -= 1 }
        if let app = settings.scriptApp(for: op) {
            let revision = settingsRevision
            let ready = await prepareApp(app == .mail ? MacSetup.mail : MacSetup.messages)
            if let error = accessError(for: op) { return .failure(error) }
            guard !Task.isCancelled, revision == settingsRevision else {
                return .failure(RelayError("Request cancelled or settings changed. Try again."))
            }
            if app == .mail && !ready {
                return .failure(RelayError("Doorman couldn’t open Mail on this Mac. Try again."))
            }
        }
        let result: Result<JSONValue, RelayError>
        if op == "approval_status" {
            result = approvals.status(args: args)
        } else if MailActions.operations[op] != nil {
            result = await mailActions.run(
                op: op, args: args, level: settings.mailLevel, approval: settings.mailApproval, agent: agent)
        } else if CalendarActions.operations[op] != nil {
            result = calendarActions.run(
                op: op, args: args, level: settings.calendarLevel, approval: settings.calendarApproval,
                timeZone: TimeZone(identifier: settings.timeZone) ?? .current, agent: agent)
        } else if TextActions.operations[op] != nil {
            result = await textActions.run(
                op: op, args: args, level: settings.messagesLevel, approval: settings.messagesApproval,
                agent: agent)
        } else {
            let operations = operations
            result = await Task.detached { operations.run(op: op, args: args) }.value
        }
        if !approvals.pending.isEmpty { windows.show(.approval) }
        if case .success(let value) = result, let action = ActivityLog.action(for: op) {
            if value["status"] == "unconfirmed" {
                activity.record(.unconfirmed, by: agent)
                return result
            }
            let sentAlready = value["approval_id"] == nil
            activity.record(
                op == "mail_send" && sentAlready
                    ? .sentWithoutAsking
                    : (op == "messages_send" || op == "messages_send_draft") && sentAlready
                        ? .textedWithoutAsking
                        : !sentAlready && op.hasPrefix("calendar_") ? .askedToChangeEvent : action,
                by: agent)
        }
        return result
    }

    fileprivate func show(_ request: PairingRequest) {
        pairing = .request(request)
        windows.show(.pairing)
    }

    fileprivate func show(_ notice: PairingNotice) {
        let name: String? =
            switch pairing {
            case .checking(_, let name): name
            case .request(let request): request.clientName
            default: nil
            }
        pairing =
            switch notice {
            case .approved: .approved(clientName: name ?? "Your agent")
            case .denied: .failed(.denied)
            case .expired: .failed(.expired)
            case .someoneElseTried: .failed(.someoneElseTried)
            }
        windows.show(.pairing)
    }
}

/// Where first-time setup stands.
enum SetupStage: Equatable {
    case token
    case deploying
    case retrying
    case failed(String)
    case done

    var inProgress: Bool { self == .deploying || self == .retrying }
}

/// Where adding an agent stands, as the Add an agent window shows it.
enum PairingStage: Equatable {
    case offline
    case waiting(until: Date)
    case request(PairingRequest)
    case checking(id: String, clientName: String)
    case unconfirmed
    case approved(clientName: String)
    case failed(PairingNotice)
}

private struct Handler: RelayHandler {
    let model: AppModel

    func handle(op: String, args: JSONValue, agent: String) async -> Result<JSONValue, RelayError> {
        await model.handle(op: op, args: args, agent: agent)
    }

    func agentRemoved(id: String) async {
        await MainActor.run {
            model.agentsChanged(model.agents.filter { $0.id != id })
            model.removingAgents.remove(id)
        }
    }
    func settingsApplied(_ revision: Int) async { await model.applied(revision) }
    func pairingRequested(_ request: PairingRequest) async { await model.show(request) }
    func pairingNotice(_ notice: PairingNotice) async { await model.show(notice) }
    func keyAdded(id: String) async { await model.keyAdded(id: id) }
    func agentsChanged(_ agents: [AgentSummary]) async { await model.agentsChanged(agents) }
    func hidden(from agent: String) async {
        await MainActor.run { model.activity.record(.hidSensitive, by: agent) }
    }
    func stateChanged(_ state: RelayClient.State) async {
        await MainActor.run { state == .connected ? model.connected() : (model.connection = state) }
    }
    func calendars(_ id: String, _ calendars: [CalendarInfo]?) async {
        await model.receivedCalendars(id, calendars)
    }
    func cloudProgress(_ phase: CloudCheckPhase) async { await model.cloudProgress(phase) }
    func cloudMailChecked(address: String?, error: String?, attempt: UUID?) async {
        await model.cloudMailChecked(address: address, error: error, attempt: attempt)
    }
    func approvalRequested(id: String, agent: String, item: Approvals.Item, expiresAt: Date?) async {
        await model.connectorAsks(id: id, agent: agent, item: item, expiresAt: expiresAt)
    }
    func approvalFinished(id: String, status: Approvals.Status) async {
        await model.connectorFinished(id: id, status: status)
    }
    func usedCloudMail(op: String, agent: String) async { await model.connectorUsed(op: op, agent: agent) }
    func signedOutEverything() async {
        await MainActor.run {
            Preferences.signOutPending = false
            model.agentsChanged([])
            model.connectorSends.removeAll()
            model.removingAgents = []
            model.notice = "All agents are disconnected. Add one again to reconnect it."
        }
    }
}

enum Preferences {
    private static var defaults: UserDefaults { .standard }

    static var origin: URL? {
        (try? ProtectedPreferences.data("origin")).flatMap {
            URL(string: String(decoding: $0, as: UTF8.self))
        }
    }

    /// The connector version last deployed from this Mac.
    static var workerVersion: String? {
        get { defaults.string(forKey: "workerVersion") }
        set { defaults.set(newValue, forKey: "workerVersion") }
    }

    static var cloudRemovalPending: Bool {
        get { defaults.bool(forKey: "cloudRemovalPending") }
        set { defaults.set(newValue, forKey: "cloudRemovalPending") }
    }

    static var cloudChangePending: Bool {
        get { defaults.bool(forKey: "cloudChangePending") }
        set { defaults.set(newValue, forKey: "cloudChangePending") }
    }

    /// The iCloud address the connector signs in with, while cloud mail is on.
    static var cloudMailAddress: String? {
        get { defaults.string(forKey: "cloudMailAddress") }
        set { defaults.set(newValue, forKey: "cloudMailAddress") }
    }

    /// Events agents added, which they may change without asking.
    static var addedEvents: Set<String> {
        get {
            let saved = (try? ProtectedPreferences.data("addedEvents")).flatMap { $0 }
            return Set(saved.flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? [])
        }
        set { try? ProtectedPreferences.save(JSONEncoder().encode(Array(newValue)), "addedEvents") }
    }

    /// Set from the owner's click until the Worker confirms, so a sign-out survives a quit or
    /// restart and nothing is answered in between.
    static var signOutPending: Bool {
        get { defaults.bool(forKey: "signOutPending") }
        set { defaults.set(newValue, forKey: "signOutPending") }
    }

    static var pendingAgentRemovals: Set<String> {
        get { Set(defaults.stringArray(forKey: "pendingAgentRemovals") ?? []) }
        set { defaults.set(Array(newValue), forKey: "pendingAgentRemovals") }
    }

    /// Kinds of action and when, never content.
    static var activity: ActivityLog {
        get {
            defaults.data(forKey: "activity").flatMap {
                try? JSONDecoder().decode(ActivityLog.self, from: $0)
            } ?? ActivityLog()
        }
        set { defaults.set(try? JSONEncoder().encode(newValue), forKey: "activity") }
    }

    static var settings: Settings {
        do { return Settings.restore(from: try ProtectedPreferences.data("settings")) } catch {
            return .closed
        }
    }
}
