import AppKit
import ServiceManagement

/// What this Mac must have for Doorman to work, and the one click that fixes each.
@MainActor
enum MacSetup {
    nonisolated static let mail = "com.apple.mail"
    nonisolated static let messages = "com.apple.MobileSMS"

    /// macOS has no API to ask, so this opens what Doorman reads. With neither store present
    /// there is nothing to grant.
    nonisolated static var hasFullDiskAccess: Bool {
        let library = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library")
        let messages = library.appending(path: "Messages/chat.db")
        let mail = library.appending(path: "Mail")
        if (try? FileHandle(forReadingFrom: messages)).map({ try? $0.close() }) != nil { return true }
        if (try? FileManager.default.contentsOfDirectory(atPath: mail.path)) != nil { return true }
        return !FileManager.default.fileExists(atPath: messages.path)
            && !FileManager.default.fileExists(atPath: mail.path)
    }

    static func openFullDiskAccess() {
        if let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")
        {
            NSWorkspace.shared.open(url)
        }
    }

    static func openCalendarSettings() {
        if let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars")
        {
            NSWorkspace.shared.open(url)
        }
    }

    /// Whether macOS lets Doorman control `app` (Mail to save drafts and send, Messages to send).
    /// With `ask`, macOS shows its one-time prompt if the owner hasn't answered yet; that needs the
    /// app running.
    nonisolated static func mayControl(_ app: String, ask: Bool) -> Bool? {
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: app).isEmpty else { return nil }
        let target = NSAppleEventDescriptor(bundleIdentifier: app)
        let status = AEDeterminePermissionToAutomateTarget(
            target.aeDesc, typeWildCard, typeWildCard, ask)
        switch status {
        case noErr: return true
        case OSStatus(errAEEventNotPermitted): return false
        default: return nil
        }
    }

    static func openAutomationSettings() {
        if let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")
        {
            NSWorkspace.shared.open(url)
        }
    }

    /// Scripting an app that isn't running launches it in front with its window open, so it is
    /// started hidden first. Waits up to 10 seconds for it to finish launching.
    @concurrent nonisolated static func startHidden(_ app: String) async -> Bool {
        guard !Task.isCancelled else { return false }
        if NSRunningApplication.runningApplications(withBundleIdentifier: app).isEmpty {
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app) else { return false }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            configuration.hides = true
            NSWorkspace.shared.openApplication(at: url, configuration: configuration, completionHandler: nil)
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !isReady(app), !Task.isCancelled, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
        return isReady(app)
    }

    nonisolated static func isReady(_ app: String) -> Bool {
        NSRunningApplication.runningApplications(withBundleIdentifier: app).contains { $0.isFinishedLaunching && !$0.isTerminated }
    }

    static var opensAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set { try? newValue ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister() }
    }

    /// Doorman only helps while it runs, so it starts at login unless the owner turns that off.
    static func openAtLoginOnFirstLaunch() {
        guard !UserDefaults.standard.bool(forKey: "loginItemSet") else { return }
        UserDefaults.standard.set(true, forKey: "loginItemSet")
        opensAtLogin = true
    }
}
