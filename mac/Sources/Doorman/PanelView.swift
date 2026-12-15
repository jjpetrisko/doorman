import AppKit
import DoormanCore
import SwiftUI

/// What the menu bar icon opens: status, what agents may do, who has access, and what they did.
struct PanelView: View {
    @Bindable var model: AppModel
    private let contentHeight = State(initialValue: CGFloat(0))

    /// A menu bar window can't scroll or extend past the screen, so the middle scrolls once it
    /// would; the header and footer leave room for themselves and the menu bar.
    private var maxContentHeight: CGFloat {
        (NSScreen.main?.visibleFrame.height ?? 800) - 150
    }

    var body: some View {
        Group {
            if case .loaded(let calendars) = model.calendarList {
                CalendarChooser(model: model, calendars: calendars, maxHeight: maxContentHeight)
            } else {
                mainPanel
            }
        }
        .frame(width: 340)
        .background(PanelWindow { model.windows.panel = $0 })
        .background(Color(nsColor: .windowBackgroundColor))
        .tint(.brand)
        .onAppear { model.checkSetup() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) {
            notification in
            guard let window = notification.object as? NSWindow, window === model.windows.panel else { return }
            model.checkSetup()
        }
    }

    private var mainPanel: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                content
                    .onGeometryChange(for: CGFloat.self, of: \.size.height) {
                        contentHeight.wrappedValue = $0
                    }
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicators(contentHeight.wrappedValue > maxContentHeight ? .automatic : .never)
            .frame(height: min(contentHeight.wrappedValue, maxContentHeight))
            Divider()
            if let risk = model.risk, risk.id == "redaction" {
                riskConfirmation(risk).padding(10)
            } else {
                footer
            }
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let notice = model.notice {
                Text(notice).font(.callout).foregroundStyle(.secondary)
            }
            if model.showSettingsWarning && model.isSetUp && !model.paused {
                Text("Waiting for your connector to confirm. Previous iCloud permissions may still apply.")
                    .font(.callout).foregroundStyle(.orange)
            }
            if model.paused {
                Notice(
                    symbol: "pause.fill", tint: .orange,
                    title: model.settingsPending ? "Paused on this Mac" : "Doorman is paused",
                    detail: model.settingsPending
                        ? "Waiting for confirmation. iCloud access may still be active."
                        : "Resume to let agents use Doorman again.",
                    action: "Resume"
                ) { model.paused = false }
            }
            if !model.isSetUp {
                Button {
                    model.windows.show(.setup)
                } label: {
                    Text("Set Up Doorman").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            } else if !model.hasFullDiskAccess, let title = diskAccessTitle {
                Notice(
                    symbol: "lock.fill", tint: .brand, title: title,
                    detail: "Turn on Doorman in the list.",
                    action: "Open Settings", perform: model.grantFullDiskAccess)
            } else if !model.hasCalendarAccess && model.settings.calendar && !usesCloudMail {
                Notice(
                    symbol: "calendar", tint: .brand, title: "Allow Calendar",
                    detail: "So agents can see your calendar.",
                    action: "Allow", perform: model.allowCalendar)
            }
            if model.needsNewToken {
                Notice(
                    symbol: "key.fill", tint: .orange, title: "Reconnect Cloudflare",
                    detail: "Needed to keep your connector up to date.",
                    action: "Paste Token", perform: model.replaceToken)
            }
            if let waiting = model.approvals.pending.first {
                let count = model.approvals.pending.count
                Notice(
                    symbol: "paperplane.fill", tint: .orange,
                    title: count == 1 ? "1 request waiting for approval" : "\(count) requests waiting for approval",
                    detail: approvalDetail(waiting),
                    action: "Review", perform: model.reviewApproval)
            }
            section("Access") {
                VStack(spacing: 8) {
                    mailCard
                    messagesCard
                    calendarCard
                    if model.isSetUp && (model.settings.mail || model.settings.calendar || model.cloudMail != .none || model.cloudSetup != nil || usesCloudMail) {
                        cloudCard
                    }
                }
            }
            section(
                "Agents",
                actionLabel: model.agents.isEmpty ? nil : "Disconnect All",
                action: { model.confirmDisconnectAll() }
            ) {
                if let risk = model.risk, risk.id == "agents" { riskConfirmation(risk) }
                agentList
            }
            section("Recent activity") { activityList }
        }
        .padding(14)
    }

    private func approvalDetail(_ request: Approvals.Request) -> String {
        switch request.item {
        case .email(let email):
            "\(request.agent) wants to send “\(MailActions.oneLine(email.built.subject))”"
        case .text:
            "\(request.agent) wants to send a text"
        case .event(let change):
            "\(request.agent) wants to \(change.after == nil ? "delete" : "change") a calendar event"
        }
    }

    private var footer: some View {
        VStack(spacing: 0) {
            switchRow(
                on: model.settings.redaction, symbol: ("lock.fill", "lock.open.fill"),
                text: (
                    "Hide sign-in codes and reset links from agents",
                    "Agents see everything, codes included"
                ),
                set: model.setRedaction
            )
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
        }
        .padding(.vertical, 4)
    }

    private func riskConfirmation(_ risk: AppModel.Risk) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(risk.title, systemImage: "exclamationmark.triangle.fill")
                .font(.callout.weight(.semibold))
                .foregroundStyle(.orange)
            Text(risk.detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(risk.allow) { model.decideRisk(allow: true) }.tint(.primary)
                Button(risk.keep) { model.decideRisk(allow: false) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .controlSize(.small)
        }
        .padding(12)
        .background(Color.orange.opacity(0.1), in: .rect(cornerRadius: 8))
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            Mark()
                .fill(.white)
                .frame(width: 17, height: 17)
                .frame(width: 34, height: 34)
                .background(Color.brand.gradient, in: .rect(cornerRadius: 9))
            VStack(alignment: .leading, spacing: 1) {
                Text("Doorman").font(.headline)
                HStack(spacing: 5) {
                    Circle().fill(statusColor).frame(width: 7, height: 7)
                    Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer()
            Button {
                model.paused.toggle()
            } label: {
                Image(systemName: model.paused ? "play.fill" : "pause.fill")
            }
            .buttonStyle(RoundIcon())
            .help(model.paused ? "Resume Doorman" : "Pause Doorman")
            Menu {
                Toggle("Open at Login", isOn: $model.opensAtLogin)
                if !model.isSnapshot && model.updates.canCheck {
                    Button("Check for Updates…") { model.updates.check() }
                }
                Divider()
                Button("Quit Doorman") { NSApp.terminate(nil) }
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.button)
            .buttonStyle(RoundIcon())
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .padding(14)
    }

    private var status: String {
        switch model.connection {
        case .connected:
            if model.paused { return "Paused" }
            let count = model.agents.count
            return count == 0 ? "Connected" : "Connected · \(count) \(count == 1 ? "agent" : "agents")"
        case .connecting: return "Connecting…"
        case .offline(let reason), .stopped(let reason): return reason
        }
    }

    private var statusColor: Color {
        switch model.connection {
        case .connected: model.paused ? .orange : .green
        case .connecting: .yellow
        case .offline, .stopped: .red
        }
    }

    // MARK: Access

    private var mailCard: some View {
        AccessCard(
            symbol: "envelope.fill", tint: .blue, title: "Mail", isOn: $model.settings.mail,
            level: $model.settings.mailLevel, caption: mailCaption,
            captionTip: model.settings.mail
                ? (usesCloudMail
                    ? "Your connector in Cloudflare reaches iCloud Mail directly, so agents can reach your mail even when this Mac is off."
                    : "Agents reach your mail through Doorman and the Mail app on this Mac, so they lose it while the Mac sleeps or Doorman is quit. To reach it anytime, turn on Always on, through iCloud.")
                : nil
        ) {
            if model.settings.mail && model.settings.mailLevel == .send {
                approvalRow(
                    \.mailApproval, kind: "sending emails",
                    text: (
                        "Doorman asks before agents send emails",
                        "Doorman doesn’t ask before agents send emails"
                    ))
            }
            if model.settings.mail && !usesCloudMail && model.settings.mailLevel != .read
                && !model.mayControlMail
            {
                Hint(
                    symbol: "exclamationmark.circle.fill", tint: .orange,
                    text: "Doorman isn’t allowed to save drafts in Mail.", action: "Allow",
                    perform: MacSetup.openAutomationSettings)
            }
            if model.settings.mail && !usesCloudMail && model.mailLaunchFailed {
                Label("Doorman couldn’t open Mail. Try opening it from Applications.", systemImage: "exclamationmark.circle.fill")
                    .font(.caption).foregroundStyle(.orange)
            }
        }
    }

    /// Full Disk Access is only for reading Mail and Messages on this Mac; mail through iCloud
    /// doesn't need it.
    private var diskAccessTitle: String? {
        let mail = model.settings.mail && !usesCloudMail
        let messages = model.settings.messages
        return switch (mail, messages) {
        case (true, true): "Allow Mail and Messages"
        case (true, false): "Allow Mail"
        case (false, true): "Allow Messages"
        case (false, false): nil
        }
    }

    private var usesCloudMail: Bool { model.settings.cloudMail }

    private var missingCloudAccount: Bool {
        guard usesCloudMail else { return false }
        if case .saved = model.cloudMail { return false }
        return true
    }

    /// Where agents reach mail and calendars: through this Mac, or from the connector straight to iCloud.
    private var cloudCard: some View {
        Card(padding: EdgeInsets(top: 12, leading: 12, bottom: 12, trailing: 12)) {
            if usesCloudMail, case .none = model.cloudMail, model.cloudSetup == nil {
                Text("iCloud is unavailable. Mail and Calendar stay blocked until you reconnect or choose Mac access.")
                    .font(.caption).foregroundStyle(.orange).wrapping()
                Button("Reconnect iCloud") { model.cloudSetup = AppModel.CloudSetup() }
            }
            if model.cloudMail == .removalFailed || model.cloudMail == .removalUnknown || model.cloudMail == .waitingForConnector {
                removalStatus
            } else if model.cloudMail == .checking || model.cloudMail == .removing || model.cloudMail == .checkingRemoval {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Image(systemName: "icloud").frame(width: 14).foregroundStyle(Color.brand)
                        Text("Always on, through iCloud").fontWeight(.medium)
                    }
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.mini).frame(width: 14).accessibilityHidden(true)
                        Text(cloudProgress)
                            .foregroundStyle(.secondary).wrapping()
                    }
                }
                .font(.caption)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
            } else {
                cloudMailRow
                if model.cloudSetup == nil && model.cloudMail != .uncertain {
                    Text(usesCloudMail
                        ? "Only iCloud Mail and Calendar are available to agents. Turn this off to use other accounts on this Mac. Texts still need this Mac."
                        : "Turning this on switches Mail and Calendar to iCloud only, even when this Mac is awake. Texts still need this Mac.")
                        .font(.caption).foregroundStyle(.secondary).wrapping().padding(.leading, 22)
                }
            }
        }
    }

    private var removalStatus: some View {
        let saved = model.cloudMail == .removalFailed
        let waiting = model.cloudMail == .waitingForConnector
        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.icloud")
                .foregroundStyle(.orange).frame(width: 14)
            VStack(alignment: .leading, spacing: 6) {
                Text(waiting ? "Waiting for the connector" : saved ? "iCloud password still saved" : "Couldn’t verify removal")
                    .fontWeight(.semibold)
                Text(waiting
                    ? "Cloudflare removed the password. iCloud is off while the connector updates."
                    : saved ? "Cloudflare still has your app-specific password. iCloud access is off."
                    : "iCloud access is off. Check whether Cloudflare removed your app-specific password.")
                    .foregroundStyle(.secondary).wrapping()
                HStack(spacing: 12) {
                    if saved {
                        Button("Try Again", action: model.removeCloudPassword)
                            .buttonStyle(.borderedProminent)
                            .accessibilityLabel("Try removing password again")
                        Button("Keep Password", action: model.keepCloudPassword)
                            .buttonStyle(.borderless)
                    } else {
                        Button("Check Status", action: model.checkRemovalStatus)
                            .buttonStyle(.borderedProminent)
                        if !waiting {
                            Button("Retry Removal", action: model.removeCloudPassword)
                                .buttonStyle(.borderless)
                        }
                    }
                }.controlSize(.small).padding(.top, 2)
            }
            Spacer(minLength: 0)
        }.font(.caption)
    }

    /// Turning it on opens a short form right here, so the menu stays open throughout.
    @ViewBuilder
    private var cloudMailRow: some View {
        if model.cloudMail == .uncertain && model.cloudSetup == nil {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.icloud")
                    .foregroundStyle(.orange).frame(width: 14)
                VStack(alignment: .leading, spacing: 6) {
                    Text("Couldn’t verify iCloud").fontWeight(.semibold)
                    Text(model.cloudProblem).foregroundStyle(.secondary).wrapping()
                    HStack(spacing: 12) {
                        Button("Check Again", action: model.checkCloudPassword)
                            .buttonStyle(.borderedProminent)
                        Menu("Options") {
                            Button("Replace Password…") { model.cloudSetup = AppModel.CloudSetup() }
                            if usesCloudMail {
                                Button("Use This Mac") { model.settings.cloudMail = false }
                            } else {
                                Button("Remove Password", role: .destructive, action: model.removeCloudPassword)
                            }
                        }.menuStyle(.borderlessButton).fixedSize()
                    }.controlSize(.small).padding(.top, 2)
                }
                Spacer(minLength: 0)
            }.font(.caption)
        } else if model.cloudSetup == nil, case .failed(let message) = model.cloudMail {
            Hint(
                symbol: "exclamationmark.icloud.fill", tint: .orange, text: message,
                action: "Try Again", perform: { model.cloudSetup = AppModel.CloudSetup() })
            if usesCloudMail { Button("Use This Mac") { model.settings.cloudMail = false } }
        } else {
            // The saved password's address: switching off keeps it, so switching on again is instant.
            let address: String? = if case .saved(let address) = model.cloudMail { address } else { nil }
            switchRow(
                on: model.settings.cloudMail,
                symbol: ("icloud.fill", "icloud"),
                text: ("Always on, through iCloud", "Always on, through iCloud"),
                detail: address,
                detailAction: model.settings.cloudMail ? nil : "Remove Password",
                perform: model.removeCloudPassword,
                warnsWhenOff: false,
                set: { on in
                    if !on {
                        model.cloudSetup = nil
                        model.settings.cloudMail = false
                    } else if address != nil {
                        model.enableSavedCloudMail()
                    } else {
                        model.cloudSetup = AppModel.CloudSetup()
                    }
                }
            )
            .modifier(
                HoverTip(
                    text:
                        "Off: agents reach your mail and calendars through Doorman on this Mac, so they lose them while the Mac sleeps or shuts down, or Doorman is quit.\n\nOn: your connector in Cloudflare talks to iCloud directly, so agents reach your iCloud mail and calendars anytime. Other accounts on this Mac, such as Gmail, aren’t reachable while it’s on.",
                    isEnabled: model.cloudSetup == nil))
            if model.cloudSetup != nil { cloudMailSetup }
        }
    }

    private var cloudProgress: String {
        if model.cloudMail == .removing { return "Removing password…" }
        if model.cloudMail == .checkingRemoval { return "Checking removal…" }
        return switch model.cloudPhase {
        case .incoming: "Checking incoming mail…"
        case .outgoing: "Checking outgoing mail…"
        case .incomplete, .malformed: "The connector couldn’t read the saved account."
        case .absent, .decoded, nil: "Checking the connector…"
        }
    }

    private var cloudMailSetup: some View {
        let setup = Binding(
            get: { model.cloudSetup ?? AppModel.CloudSetup() }, set: { model.cloudSetup = $0 })
        let ready =
            OutgoingMail.isPlainAddress(setup.wrappedValue.address.trimmingCharacters(in: .whitespaces))
            && !setup.wrappedValue.password.trimmingCharacters(in: .whitespaces).isEmpty
        return VStack(alignment: .leading, spacing: 10) {
            Text(
                "Agents can use iCloud Mail and Calendar while this Mac is off. Other accounts become unavailable. Your Mac calendar selections are saved separately."
            )
            .foregroundStyle(.secondary).wrapping()
            VStack(alignment: .leading, spacing: 4) {
                Text("To get an app-specific password:").fontWeight(.medium)
                ForEach(Array(Self.passwordSteps.enumerated()), id: \.offset) { index, step in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("\(index + 1).").monospacedDigit().frame(width: 14, alignment: .trailing)
                        Text(step).wrapping()
                    }
                    .foregroundStyle(.secondary)
                }
                Button("Open Apple Account") {
                    NSWorkspace.shared.open(URL(string: "https://account.apple.com/account/manage")!)
                }
                .controlSize(.small)
                .padding(.top, 2)
            }
            VStack(spacing: 6) {
                TextField("iCloud email", text: setup.address)
                HStack(spacing: 6) {
                    Group {
                        if setup.wrappedValue.showsPassword {
                            TextField("App-specific password", text: setup.password)
                        } else {
                            SecureField("App-specific password", text: setup.password)
                        }
                    }
                    .onSubmit { if ready { model.turnOnCloudMail() } }
                    Button {
                        setup.wrappedValue.showsPassword.toggle()
                    } label: {
                        Image(systemName: setup.wrappedValue.showsPassword ? "eye.slash" : "eye")
                    }
                    .buttonStyle(.borderless)
                    .help(setup.wrappedValue.showsPassword ? "Hide password" : "Show password")
                }
            }
            .textFieldStyle(.roundedBorder)
            VStack(alignment: .leading, spacing: 5) {
                assurance(
                    "lock.shield.fill",
                    "Saved only in your own Cloudflare account, encrypted. Never kept on this Mac or sent to Doorman’s makers or anyone else."
                )
                assurance("eye.slash.fill", "Never logged or shown again, not even to you.")
                assurance(
                    "key.fill",
                    "It can’t sign in to or change your Apple Account. Remove it here or delete it at Apple anytime."
                )
            }
            if case .failed(let message) = model.cloudMail {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange).wrapping()
            }
            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") {
                    model.cloudSetup = nil
                    if case .failed = model.cloudMail { model.cloudMail = .none }
                }
                Button("Turn On", action: model.turnOnCloudMail)
                    .buttonStyle(.borderedProminent)
                    .disabled(!ready)
            }
            .controlSize(.small)
        }
        .font(.caption)
        .padding(.leading, 22)
    }

    private static let passwordSteps = [
        "Open Apple Account and sign in.",
        "Choose Sign-In and Security, then App-Specific Passwords.",
        "Click +, name it Doorman, and click Create.",
        "Copy the password it shows and paste it below with your iCloud email.",
    ]

    private func assurance(_ symbol: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: symbol).foregroundStyle(Color.brand).frame(width: 14)
            Text(text).foregroundStyle(.secondary).wrapping()
        }
    }

    private var mailCaption: String {
        guard model.settings.mail else { return "Agents can’t see your mail." }
        if missingCloudAccount { return "iCloud access hasn’t been confirmed." }
        let access =
            switch model.settings.mailLevel {
            case .read: "Agents can read your mail"
            case .draft: "Agents can read mail and write drafts for you"
            case .send: "Agents can read, write and send mail"
            }
        return access + (usesCloudMail ? ", anytime." : Self.whileMacIsOn)
    }

    private var messagesCard: some View {
        AccessCard(
            symbol: "message.fill", tint: .green, title: "Messages", isOn: $model.settings.messages,
            level: $model.settings.messagesLevel, caption: messagesCaption,
            captionTip: model.settings.messages
                ? "Apple lets apps reach your texts only through Messages on a Mac, with no iCloud option like Mail has. Agents lose your texts while this Mac sleeps or Doorman is quit."
                : nil
        ) {
            if model.settings.messages && model.settings.messagesLevel == .send {
                approvalRow(
                    \.messagesApproval, kind: "sending texts",
                    text: (
                        "Doorman asks before agents send texts",
                        "Doorman doesn’t ask before agents send texts"
                    ))
            }
            if model.settings.messages && model.settings.messagesLevel == .send && !model.mayControlMessages {
                Hint(
                    symbol: "exclamationmark.circle.fill", tint: .orange,
                    text: "Doorman isn’t allowed to send in Messages.", action: "Allow",
                    perform: MacSetup.openAutomationSettings)
            }
            if model.settings.messages && !model.showsContactNames {
                Hint(
                    symbol: "person.crop.circle", tint: .secondary,
                    text: "Allow contact names and lookup.", action: "Show Names",
                    perform: model.showContactNames)
            }
        }
    }

    private var calendarCard: some View {
        AccessCard(
            symbol: "calendar", tint: .red, title: "Calendar", isOn: $model.settings.calendar,
            level: $model.settings.calendarLevel, caption: calendarCaption,
            captionTip: model.settings.calendar
                ? (usesCloudMail
                    ? "Your connector in Cloudflare reaches iCloud Calendar directly, so agents can reach your iCloud calendars even when this Mac is off. Other calendars on this Mac aren’t reachable while it’s on."
                    : "Agents reach selected calendars on this Mac through Doorman and Calendar, so they lose them while the Mac sleeps or Doorman is quit. To reach your iCloud calendars anytime, turn on Always on, through iCloud.")
                : nil
        ) {
            if model.settings.calendar { calendarPicker }
            if model.settings.calendar && model.settings.calendarLevel == .edit {
                approvalRow(
                    \.calendarApproval, kind: "changing or deleting your events",
                    text: (
                        "Doorman asks before agents change your events",
                        "Doorman doesn’t ask before agents change your events"
                    ),
                    danger: "A tricked agent could move or delete any event without guests.")
            }
        }
    }

    private var calendarPicker: some View {
        let loading = if case .loading = model.calendarList { true } else { false }
        return Button(action: model.loadCalendars) {
            HStack(spacing: 8) {
                switch model.calendarList {
                case .loading:
                    ProgressView().controlSize(.mini)
                    Text("Loading calendars…")
                case .failed:
                    Label("Retry loading calendars", systemImage: "arrow.clockwise")
                default:
                    Label(usesCloudMail ? "Choose iCloud Calendars" : "Choose Calendars on This Mac", systemImage: "checklist")
                }
                Spacer()
                Image(systemName: "chevron.right").font(.caption2.bold()).foregroundStyle(.secondary)
            }
            .font(.callout.weight(.medium))
            .padding(.horizontal, 9).padding(.vertical, 7)
            .background(Color.primary.opacity(0.05), in: .rect(cornerRadius: 7))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(loading)
    }

    private var calendarCaption: String {
        guard model.settings.calendar else { return "Agents can’t see your calendar." }
        if missingCloudAccount { return "iCloud access hasn’t been confirmed." }
        let action = model.settings.calendarLevel == .read ? "view events" : "view and edit events where allowed"
        return usesCloudMail
            ? "Agents can \(action) on selected iCloud calendars, even when this Mac is off."
            : "Agents can \(action) on selected calendars while this Mac is awake and Doorman is open."
    }

    private var messagesCaption: String {
        guard model.settings.messages else { return "Agents can’t see your texts." }
        let access =
            switch model.settings.messagesLevel {
            case .read: "Agents can read your texts"
            case .draft: "Agents can read texts and draft them for you"
            case .send: "Agents can read, write and send texts"
            }
        return access + Self.whileMacIsOn
    }

    private static let whileMacIsOn = " while this Mac is awake and Doorman is open."

    /// The approval switch, in the same style as the codes switch; turning it off asks first, in
    /// its place. `kind` completes "Doorman won't ask before …".
    @ViewBuilder
    private func approvalRow(
        _ approval: WritableKeyPath<DoormanCore.Settings, Bool>, kind: String,
        text: (on: String, off: String),
        danger: String = "A tricked agent could send anything to anyone."
    ) -> some View {
        if let risk = model.risk, risk.id == kind {
            riskConfirmation(risk)
        } else {
            switchRow(
                on: model.settings[keyPath: approval], symbol: ("hand.raised.fill", "hand.raised.slash.fill"),
                text: text, set: { model.setApproval($0, for: approval, of: kind, danger: danger) })
        }
    }

    // MARK: Protection

    /// A small switch whose label and icon say what it does now; the riskier state is orange.
    private func switchRow(
        on: Bool, symbol: (on: String, off: String), text: (on: String, off: String),
        detail: String? = nil, detailAction: String? = nil, perform: @escaping () -> Void = {},
        warnsWhenOff: Bool = true, set: @escaping (Bool) -> Void
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: on ? symbol.on : symbol.off)
                .frame(width: 14)
            VStack(alignment: .leading, spacing: 1) {
                Text(on ? text.on : text.off)
                if let detail {
                    HStack(spacing: 6) {
                        Text(detail).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
                        if let detailAction {
                            Button(detailAction, action: perform)
                                .buttonStyle(.borderless)
                                .foregroundStyle(Color.brand)
                        }
                    }
                }
            }
            Spacer()
            Toggle(text.on, isOn: Binding(get: { on }, set: set))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .labelsHidden()
        }
        .foregroundStyle(on || !warnsWhenOff ? Color.secondary : Color.orange)
        .font(.caption)
    }

    // MARK: Agents

    private var agentList: some View {
        Card(spacing: 0, padding: EdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 10)) {
            ForEach(model.agents) { agent in
                agentRow(agent)
                Divider().padding(.leading, 40)
            }
            Button {
                model.addAgent()
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "plus")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(Color.brand)
                        .frame(width: 30, height: 30)
                        .background(Color.brand.opacity(0.14), in: .circle)
                    Text("Add an agent").fontWeight(.medium).foregroundStyle(Color.brand)
                    Spacer()
                }
                .padding(.vertical, 8)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
        }
    }

    private func agentRow(_ agent: AgentSummary) -> some View {
        HStack(spacing: 10) {
            Text(agent.name.prefix(1).uppercased())
                .font(.callout.weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(avatarColor(agent.name).gradient, in: .circle)
            VStack(alignment: .leading, spacing: 1) {
                Text(agent.name).fontWeight(.medium).lineLimit(1)
                Text(agentDetail(agent)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            if model.removingAgents.contains(agent.id) {
                Text("Disconnecting…").font(.caption).foregroundStyle(.secondary)
            } else {
                Menu {
                    Button("Disconnect", role: .destructive) { model.removeAgent(agent) }
                } label: {
                    Image(systemName: "ellipsis")
                }
                .menuStyle(.button)
                .buttonStyle(RoundIcon(size: 24))
                .menuIndicator(.hidden)
                .fixedSize()
            }
        }
        .padding(.vertical, 8)
    }

    private func agentDetail(_ agent: AgentSummary) -> String {
        let how = agent.kind == .key ? "Access key" : agent.detail ?? "Unverified app"
        guard let last = agent.lastActive else { return "\(how) · not used yet" }
        return "\(how) · active \(Self.ago(last))"
    }

    private func avatarColor(_ name: String) -> Color {
        let palette: [Color] = [.orange, .purple, .pink, .indigo, .blue, .teal]
        return palette[name.unicodeScalars.reduce(0) { $0 + Int($1.value) } % palette.count]
    }

    // MARK: Activity

    @ViewBuilder
    private var activityList: some View {
        let recent = model.activity.entries.prefix(5)
        if recent.isEmpty {
            Text("Nothing yet. What agents do appears here.").font(.callout).foregroundStyle(.secondary)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(recent) { entry in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: Self.symbol(entry.action))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 16)
                        Text(entry.summary).font(.callout).wrapping()
                        Spacer(minLength: 4)
                        Text(Self.ago(entry.at)).font(.caption).foregroundStyle(.tertiary)
                    }
                }
            }
        }
    }

    private static func symbol(_ action: Activity.Action) -> String {
        switch action {
        case .searchedMail, .searchedMessages: "magnifyingglass"
        case .readMail, .readConversation, .readChat: "eye"
        case .listedFolders, .listedChats, .lookedUpContact: "list.bullet"
        case .openedAttachment: "paperclip"
        case .wroteDraft, .updatedDraft, .wroteText: "square.and.pencil"
        case .askedToSend, .sentWithoutAsking, .askedToText, .textedWithoutAsking: "paperplane"
        case .unconfirmed: "exclamationmark.triangle"
        case .sent, .sentText: "checkmark.circle"
        case .denied, .deniedText: "xmark.circle"
        case .hidSensitive: "eye.slash.fill"
        case .viewedCalendar: "calendar"
        case .readEvent: "eye"
        case .addedEvent: "calendar.badge.plus"
        case .changedEvent, .askedToChangeEvent: "calendar.badge.clock"
        case .deletedEvent: "calendar.badge.minus"
        case .changedEventForAgent: "checkmark.circle"
        case .deniedEvent: "xmark.circle"
        }
    }

    private static func ago(_ date: Date) -> String {
        let seconds = Date.now.timeIntervalSince(date)
        if seconds < 60 { return "now" }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter.localizedString(for: date, relativeTo: .now)
    }

    private func section(
        _ title: String, actionLabel: String? = nil, action: @escaping () -> Void = {},
        @ViewBuilder content: () -> some View
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title.uppercased())
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .kerning(0.6)
                Spacer()
                if let actionLabel {
                    Button(actionLabel, action: action)
                        .buttonStyle(.borderless)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }
            }
            content()
        }
    }
}

/// Something the owner should act on, with the one button that does it.
private struct Notice: View {
    let symbol: String
    let tint: Color
    let title: String
    let detail: String
    let action: String
    let perform: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(tint.gradient, in: .rect(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).fontWeight(.semibold).wrapping()
                Text(detail).font(.caption).foregroundStyle(.secondary).wrapping()
                // Brand, not the notice's tint: macOS draws white text on a light tint unreadably.
                Button(action, action: perform)
                    .buttonStyle(.borderedProminent)
                    .tint(.brand)
                    .controlSize(.small)
                    .padding(.top, 6)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.12), in: .rect(cornerRadius: 12))
    }
}

/// A tooltip under a row while the pointer rests on it. A menu bar panel shows no standard
/// tooltips, so this is a small window of its own that never takes focus, which would close the menu.
private struct HoverTip: ViewModifier {
    let text: String
    var isEnabled = true

    func body(content: Content) -> some View {
        content.background(TipAnchor(text: text, isEnabled: isEnabled))
    }
}

private struct CalendarCheck: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            HStack(spacing: 9) {
                RoundedRectangle(cornerRadius: 5)
                    .fill(configuration.isOn ? Color.brand : Color.clear)
                    .overlay {
                        if configuration.isOn {
                            Image(systemName: "checkmark").font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.white)
                        } else {
                            RoundedRectangle(cornerRadius: 5).strokeBorder(.secondary.opacity(0.55))
                        }
                    }.frame(width: 17, height: 17)
                configuration.label
            }.frame(minHeight: 25).contentShape(.rect)
        }.buttonStyle(.plain)
    }
}

private struct CalendarChooser: View {
    @Bindable var model: AppModel
    let calendars: [CalendarInfo]
    let maxHeight: CGFloat
    private let query = State(initialValue: "")
    private let collapsed = State(initialValue: Set<String>())

    private var source: String { model.settings.cloudMail ? "iCloud" : "This Mac" }

    private var listHeight: CGFloat {
        let groups = Set(calendars.map(\.account)).count
        let estimated = CGFloat(calendars.count * 37 + (model.settings.cloudMail ? 28 : groups * 37 + 15))
        return max(96, min(maxHeight - 162, 465, estimated))
    }

    private func selected(_ items: [CalendarInfo]) -> Int {
        items.count { model.settings.calendarRules[$0.id] != .off }
    }

    var body: some View {
        let groups = CalendarGroup.matching(calendars, query: query.wrappedValue)
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "calendar").font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white).frame(width: 34, height: 34)
                    .background(Color.red.gradient, in: .rect(cornerRadius: 9))
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.settings.cloudMail ? "iCloud calendars" : "Calendars on this Mac").font(.headline)
                    Text("\(selected(calendars)) of \(calendars.count) selected")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done", action: model.closeCalendars)
                    .buttonStyle(.borderedProminent).controlSize(.small)
                    .keyboardShortcut(.cancelAction)
            }.padding(14)
            HStack(alignment: .top, spacing: 7) {
                Image(systemName: model.settings.cloudMail ? "icloud" : "desktopcomputer")
                    .foregroundStyle(Color.brand).frame(width: 16)
                Text(model.settings.cloudMail
                    ? "Only calendars available directly through iCloud appear here. Turn off “Always on” to use your Mac’s full list."
                    : "Apple Calendar lists all your accounts here, including iCloud. Agents need this Mac awake and Doorman open.")
                    .foregroundStyle(.secondary).wrapping()
            }.font(.callout).frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14).padding(.bottom, 12)
            if calendars.count > 5 {
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Find a calendar or account", text: query.projectedValue)
                        .textFieldStyle(.plain)
                    if !query.wrappedValue.isEmpty {
                        Button { query.wrappedValue = "" } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }.buttonStyle(.plain).accessibilityLabel("Clear search")
                    }
                }.font(.callout).padding(8)
                    .background(Color.primary.opacity(0.06), in: .rect(cornerRadius: 8))
                    .padding(.horizontal, 14).padding(.bottom, 12)
            }
            Divider()
            ScrollView {
                VStack(spacing: 14) {
                    if groups.isEmpty {
                        Text(calendars.isEmpty ? "No calendars found." : "No matching calendars.")
                            .foregroundStyle(.secondary).padding(.vertical, 22)
                    }
                    ForEach(groups) { group in
                        if model.settings.cloudMail { rows(group) }
                        else { account(group) }
                    }
                }.padding(14).frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: listHeight)
            Divider()
            HStack(alignment: .top, spacing: 7) {
                Image(systemName: model.showSettingsWarning ? "exclamationmark.triangle" : "info.circle")
                Text(model.showSettingsWarning
                    ? "Waiting for the connector. Previous iCloud permissions may still apply."
                    : accessHint).wrapping()
            }.font(.caption).foregroundStyle(model.showSettingsWarning ? Color.orange : Color.secondary)
                .frame(maxWidth: .infinity, alignment: .leading).padding(12)
        }
    }

    private var accessHint: String {
        if model.settings.calendarLevel == .read {
            return "Calendar is set to Read. Choose Edit on the main panel to allow changes where your account permits."
        }
        if calendars.contains(where: { !$0.writable }) {
            return "Locked calendars are read-only for your account. New calendars start selected."
        }
        return "New calendars start selected. This Mac and iCloud have separate selections."
    }

    private func account(_ group: CalendarGroup) -> some View {
        let folded = query.wrappedValue.isEmpty && collapsed.wrappedValue.contains(group.id)
        return VStack(spacing: 6) {
            Button {
                if folded { collapsed.wrappedValue.remove(group.id) }
                else { collapsed.wrappedValue.insert(group.id) }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: folded ? "chevron.right" : "chevron.down")
                        .font(.system(size: 9, weight: .bold)).frame(width: 12)
                    Text(group.id.isEmpty ? source : group.id).font(.callout.weight(.semibold))
                        .lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Text("\(selected(group.calendars)) / \(group.calendars.count)")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }.padding(.horizontal, 3).contentShape(.rect)
            }.buttonStyle(.plain).disabled(!query.wrappedValue.isEmpty)
            if !folded { rows(group) }
        }
    }

    private func rows(_ group: CalendarGroup) -> some View {
        Card(spacing: 0, padding: EdgeInsets()) {
            ForEach(group.calendars, id: \.id) { calendar in
                if calendar.id != group.calendars.first?.id { Divider().padding(.leading, 36) }
                row(calendar)
            }
        }
    }

    private func row(_ calendar: CalendarInfo) -> some View {
        let id = calendar.id
        let level = model.settings.calendarLevel
        let access = calendar.access(level: level, rule: model.settings.calendarRules[id])
        return HStack(spacing: 6) {
            Toggle(isOn: Binding(get: { access != nil }, set: { on in
                model.settings.calendarRules[id] = on ? .read : .off
            })) {
                Text(calendar.title).font(.callout).lineLimit(2)
                    .foregroundStyle(access == nil ? Color.secondary : Color.primary)
                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
            }.toggleStyle(CalendarCheck()).help(calendar.title)
            if let access {
                if level == .edit && calendar.writable {
                    Menu {
                        Button {
                            model.settings.calendarRules[id] = .read
                        } label: {
                            if access == .read { Label("Read", systemImage: "checkmark") }
                            else { Text("Read") }
                        }
                        Button {
                            model.settings.calendarRules[id] = nil
                        } label: {
                            if access == .edit { Label("Edit", systemImage: "checkmark") }
                            else { Text("Edit") }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(access == .edit ? "Edit" : "Read")
                            Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
                        }.font(.caption.weight(.medium)).frame(width: 56, height: 22)
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden)
                    .controlSize(.small).frame(width: 62, height: 23)
                    .background(Color.brand.opacity(0.11), in: .capsule)
                    .accessibilityLabel("Access for \(calendar.title)")
                    .accessibilityValue(access == .edit ? "Edit" : "Read")
                } else {
                    if calendar.writable {
                        Text("Read").font(.caption).foregroundStyle(.secondary).frame(width: 62)
                            .help("Set Calendar to Edit to choose access for this calendar.")
                    } else {
                        Label("Read only", systemImage: "lock.fill")
                            .labelStyle(.titleAndIcon).font(.caption).foregroundStyle(.secondary)
                            .fixedSize()
                            .help("Your account can only read this calendar.")
                    }
                }
            }
        }.padding(.horizontal, 10).padding(.vertical, 6).frame(minHeight: 37)
    }
}

/// Hands over the window the panel is shown in, once it has one.
private struct PanelWindow: NSViewRepresentable {
    let found: (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView { Finder(found: found) }
    func updateNSView(_ view: NSView, context: Context) {}

    private final class Finder: NSView {
        let found: (NSWindow) -> Void

        init(found: @escaping (NSWindow) -> Void) {
            self.found = found
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            if let window { found(window) }
        }
    }
}

private struct TipAnchor: NSViewRepresentable {
    let text: String
    let isEnabled: Bool

    func makeNSView(context: Context) -> TipView { TipView() }

    func updateNSView(_ view: TipView, context: Context) {
        view.text = text
        view.isEnabled = isEnabled
        if !isEnabled { view.hide() }
    }

    final class TipView: NSView {
        var text = ""
        var isEnabled = true
        private var panel: NSPanel?
        private var pending: DispatchWorkItem?

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(
                NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self))
        }

        override func mouseEntered(with event: NSEvent) {
            guard isEnabled else { return }
            let show = DispatchWorkItem { [weak self] in self?.show() }
            pending = show
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: show)
        }

        override func mouseExited(with event: NSEvent) { hide() }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            hide()
            NotificationCenter.default.removeObserver(self)
            if let newWindow {
                NotificationCenter.default.addObserver(
                    self, selector: #selector(windowClosing), name: NSWindow.didResignKeyNotification,
                    object: newWindow)
            }
        }

        @objc private func windowClosing() { hide() }

        func hide() {
            pending?.cancel()
            panel?.orderOut(nil)
        }

        private func show() {
            guard let window, isEnabled else { return }
            let bubble = NSHostingView(
                rootView: Text(text)
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(width: bounds.width - 20, alignment: .leading)
                    .padding(10)
                    .background(.background, in: .rect(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator))
            )
            let size = bubble.fittingSize
            let row = window.convertToScreen(convert(bounds, to: nil))
            let panel = self.panel ?? Self.makePanel()
            panel.contentView = bubble
            panel.appearance = window.effectiveAppearance
            panel.setFrame(
                NSRect(x: row.minX, y: row.minY - size.height - 4, width: size.width, height: size.height),
                display: true)
            panel.orderFront(nil)
            self.panel = panel
        }

        private static func makePanel() -> NSPanel {
            let panel = NSPanel(
                contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
                defer: true)
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = true
            panel.level = .popUpMenu
            panel.ignoresMouseEvents = true
            panel.isReleasedWhenClosed = false
            return panel
        }
    }
}

/// A short note inside a card, with the button that resolves it.
private struct Hint: View {
    let symbol: String
    let tint: Color
    let text: String
    let action: String
    let perform: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).frame(width: 14)
            Text(text).wrapping()
            Spacer(minLength: 4)
            Button(action, action: perform)
                .buttonStyle(.borderless)
                .fontWeight(.medium)
                .foregroundStyle(Color.brand)
        }
        .foregroundStyle(tint)
        .font(.caption)
    }
}

private struct AccessCard<Level: AccessLevel, Control: View>: View {
    let symbol: String
    let tint: Color
    let title: String
    @Binding var isOn: Bool
    @Binding var level: Level
    let caption: String
    /// Where and when access works, on hover over the caption.
    var captionTip: String?
    @ViewBuilder let control: Control

    var body: some View {
        Card(padding: EdgeInsets(top: 12, leading: 12, bottom: 12, trailing: 12)) {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 28, height: 28)
                    .background(tint.gradient, in: .rect(cornerRadius: 7))
                    .saturation(isOn ? 1 : 0)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).fontWeight(.semibold)
                    Text(caption).font(.caption).foregroundStyle(.secondary).wrapping()
                        .modifier(HoverTip(text: captionTip ?? "", isEnabled: captionTip != nil))
                }
            }
            LevelControl(title: title, isOn: $isOn, level: $level)
            control
        }
    }
}

/// What a card's control offers past Off: Read, Draft and Send, or Read and Edit.
protocol AccessLevel: Hashable, CaseIterable, RawRepresentable<String> {}
extension MailLevel: AccessLevel {}
extension CalendarLevel: AccessLevel {}

/// Off and each level in one control: off is just the lowest level, so there's no separate
/// switch to reconcile with it.
private struct LevelControl<Level: AccessLevel>: View {
    let title: String
    @Binding var isOn: Bool
    @Binding var level: Level
    @Namespace private var selection

    private var choices: [(name: String, level: Level?)] {
        [("Off", nil)] + Level.allCases.map { ($0.rawValue.capitalized, $0) }
    }

    var body: some View {
        HStack(spacing: 2) {
            ForEach(choices, id: \.name) { choice in
                let selected = isOn ? choice.level == level : choice.level == nil
                Button {
                    withAnimation(.snappy(duration: 0.2)) {
                        if let chosen = choice.level { level = chosen }
                        isOn = choice.level != nil
                    }
                } label: {
                    Text(choice.name)
                        .font(.callout.weight(selected ? .semibold : .regular))
                        .foregroundStyle(
                            selected && choice.level != nil ? .white : selected ? .primary : .secondary
                        )
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 5)
                        .background {
                            if selected {
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(choice.level == nil ? Color.selectedSegment : Color.brand)
                                    .shadow(color: .black.opacity(0.18), radius: 1, y: 0.5)
                                    .matchedGeometryEffect(id: "selection", in: selection)
                            }
                        }
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(2)
        .background(.quaternary.opacity(0.7), in: .rect(cornerRadius: 8))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }
}

private struct RoundIcon: ButtonStyle {
    var size: CGFloat = 28

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.secondary)
            .frame(width: size, height: size)
            .background(.quaternary.opacity(configuration.isPressed ? 1 : 0.6), in: .circle)
            .contentShape(.circle)
    }
}
