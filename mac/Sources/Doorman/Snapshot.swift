import AppKit
import DoormanCore
import SwiftUI

/// Draws the panel offscreen, in light and dark, for a few representative states. Sample data
/// only: nothing is read from or written to the owner's settings.
@MainActor
enum Snapshot {
    static func write(to folder: URL) {
        _ = NSApplication.shared
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let recipients = (1...50).map { "person\($0)@example.com" }
        let built = BuiltMail(
            to: recipients, cc: [], bcc: [], subject: "Invitation", content: "See you there.",
            sender: "host@example.com")
        let queue = Approvals()
        let email = Approvals.Email(mail: nil, context: nil, built: built, newRecipients: Set(recipients))
        _ = try? queue.submit(.email(email))
        if let request = queue.pending.first {
            render(
                ApprovalView(request: request, waiting: 1, armed: true) { _ in }
                    .background(Color(nsColor: .windowBackgroundColor)).fixedSize(),
                dark: false, to: folder.appending(path: "approval-many.png"))
        }
        let setup = AppModel(showing: Settings(), agents: [], activity: activity, configured: false)
        render(SetupView(model: setup).background(Color(nsColor: .windowBackgroundColor)),
            dark: false, to: folder.appending(path: "setup.png"))
        setup.setup = .retrying
        render(SetupView(model: setup).background(Color(nsColor: .windowBackgroundColor)),
            dark: false, to: folder.appending(path: "setup-retry.png"))
        setup.pairing = .unconfirmed
        render(PairingWindow(model: setup).background(Color(nsColor: .windowBackgroundColor)),
            dark: false, to: folder.appending(path: "pairing-unconfirmed.png"))
        var selected = Settings(calendarLevel: .edit)
        selected.calendarRules = ["work": .off, "school": .read]
        let picker = AppModel(showing: selected, agents: [], activity: ActivityLog())
        picker.calendarList = .loaded([
            CalendarInfo(id: "home", title: "Home", account: "iCloud", writable: true),
            CalendarInfo(id: "school", title: "School", account: "iCloud", writable: true),
            CalendarInfo(id: "work", title: "Work", account: "Google", writable: true),
            CalendarInfo(id: "holidays", title: "Holidays", account: "Subscribed", writable: false),
        ])
        render(PanelView(model: picker), dark: true, to: folder.appending(path: "calendars.png"))
        picker.calendarList = .loaded([
            CalendarInfo(id: "home", title: "Home", account: "iCloud", writable: true),
            CalendarInfo(id: "school", title: "School", account: "iCloud", writable: true),
            CalendarInfo(id: "family", title: "Family", account: "iCloud", writable: true),
            CalendarInfo(id: "work", title: "Work", account: "Office", writable: true),
            CalendarInfo(id: "holidays", title: "Holidays in United States", account: "Office", writable: false),
            CalendarInfo(id: "team", title: "Team calendar", account: "Office", writable: true),
            CalendarInfo(id: "sub", title: "Academic calendar", account: "Subscribed", writable: false),
            CalendarInfo(id: "sport", title: "Soccer practice", account: "Subscribed", writable: false),
        ])
        for dark in [true, false] {
            render(PanelView(model: picker), dark: dark, to: folder.appending(path: "chooser-\(dark ? "dark" : "light").png"))
        }
        picker.settings.calendarLevel = .read
        render(PanelView(model: picker), dark: true, to: folder.appending(path: "chooser-read.png"))
        var cloudSettings = Settings(calendarLevel: .edit)
        cloudSettings.cloudMail = true
        let direct = AppModel(showing: cloudSettings, agents: agents, activity: activity)
        direct.cloudMail = .saved(address: "you@icloud.com")
        render(PanelView(model: direct), dark: true, to: folder.appending(path: "cloud-main.png"))
        direct.calendarList = .loaded(["Home", "Work", "Family"].map {
            CalendarInfo(id: "/icloud/\($0)", title: $0, account: "iCloud", writable: true)
        })
        for dark in [true, false] {
            render(PanelView(model: direct), dark: dark, to: folder.appending(path: "direct-\(dark ? "dark" : "light").png"))
        }
        let sending = Settings(mailLevel: .send, messagesLevel: .send, mailApproval: false)
        var paused = Settings()
        paused.paused = true
        let states: [(String, DoormanCore.Settings, AppModel.Risk?)] = [
            ("default", Settings(), nil),
            ("pending", paused, nil),
            ("updating", Settings(), nil),
            ("sending", sending, nil),
            (
                "warning", sending,
                AppModel.Risk(
                    id: "sending texts", title: "Let your agent decide?",
                    detail:
                        "Doorman won’t ask before sending texts. A tricked agent could send anything to anyone.",
                    keep: "Keep Approving", allow: "Let Agent Decide", apply: {})
            ),
        ]
        let disabled = AppModel(showing: Settings(mail: false, calendar: false), agents: agents, activity: activity)
        disabled.cloudMail = .saved(address: "you@icloud.com")
        render(PanelView(model: disabled), dark: false, to: folder.appending(path: "cloud-disabled.png"))
        let failed = AppModel(showing: Settings(), agents: agents, activity: activity)
        failed.cloudMail = .failed("iCloud refused the password.")
        failed.cloudSetup = AppModel.CloudSetup(address: "you@icloud.com", password: "abcd-efgh-ijkl-mnop")
        for dark in [false, true] {
            let suffix = dark ? "dark" : "light"
            render(
                PanelView(model: failed), dark: dark, to: folder.appending(path: "cloud-setup-\(suffix).png")
            )
        }
        var cloudOnly = Settings()
        cloudOnly.cloudMail = true
        let missing = AppModel(showing: cloudOnly, agents: agents, activity: activity)
        missing.cloudMail = .none
        render(PanelView(model: missing), dark: false, to: folder.appending(path: "cloud-missing.png"))
        let recovery = AppModel(showing: Settings(), agents: agents, activity: activity)
        recovery.cloudMail = .uncertain
        recovery.cloudProblem = CloudVerification.retryMessage(.absent)
        render(PanelView(model: recovery), dark: false, to: folder.appending(path: "cloud-recovery.png"))
        render(PanelView(model: recovery), dark: true, to: folder.appending(path: "cloud-recovery-dark.png"))
        for (name, state) in [("saved", AppModel.CloudMail.removalFailed), ("unknown", .removalUnknown), ("waiting", .waitingForConnector)] {
            recovery.cloudMail = state
            for dark in [false, true] {
                render(PanelView(model: recovery), dark: dark,
                    to: folder.appending(path: "removal-\(name)-\(dark ? "dark" : "light").png"))
            }
        }
        let checking = AppModel(showing: Settings(), agents: agents, activity: activity)
        checking.cloudMail = .checking
        checking.cloudPhase = .outgoing
        for dark in [false, true] {
            render(PanelView(model: checking), dark: dark,
                to: folder.appending(path: "cloud-check-\(dark ? "dark" : "light").png"))
        }
        let saved = AppModel(showing: Settings(), agents: agents, activity: activity)
        saved.cloudMail = .saved(address: "you@icloud.com")
        for dark in [false, true] {
            render(
                PanelView(model: saved), dark: dark,
                to: folder.appending(path: "cloud-saved-\(dark ? "dark" : "light").png"))
        }
        for (name, settings, risk) in states {
            let model = AppModel(
                showing: settings, agents: agents, activity: activity, settingsPending: name == "pending" || name == "updating")
            model.risk = risk
            for dark in [false, true] {
                render(
                    PanelView(model: model), dark: dark,
                    to: folder.appending(path: "\(name)-\(dark ? "dark" : "light").png"))
            }
        }
    }

    private static func render(_ view: some View, dark: Bool, to file: URL) {
        let host = NSHostingView(rootView: view)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 340, height: 100), styleMask: .borderless,
            backing: .buffered,
            defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        window.setContentSize(host.fittingSize)
        host.layoutSubtreeIfNeeded()
        guard let image = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: image)
        try? image.representation(using: .png, properties: [:])?.write(to: file)
    }

    private static let agents = [
        AgentSummary(
            id: "1", name: "Claude", kind: .signin, detail: "claude.ai", created: .now,
            lastActive: .now.addingTimeInterval(-900))
    ]

    private static var activity: ActivityLog {
        var log = ActivityLog()
        let actions: [(Activity.Action, TimeInterval)] = [
            (.sent, 3_600), (.sentWithoutAsking, 3_000), (.searchedMail, 900), (.hidSensitive, 900),
            (.sentWithoutAsking, 880),
        ]
        for (action, ago) in actions { log.record(action, by: "Claude", at: .now.addingTimeInterval(-ago)) }
        return log
    }
}
