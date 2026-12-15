import Foundation
import Sparkle

/// Keeps the app current from signed releases: checks daily, downloads in the background, and
/// relaunches into the new version once nothing is waiting on the owner. The connector follows on
/// that launch. Only release builds carry a feed and key, so development builds never update.
@MainActor
final class Updates: NSObject, @MainActor SPUUpdaterDelegate {
    private var controller: SPUStandardUpdaterController?
    /// Installs a downloaded update and relaunches; held until the app is idle.
    private var installNow: (() -> Void)?
    private let isIdle: () -> Bool

    init(isIdle: @escaping () -> Bool) {
        self.isIdle = isIdle
        super.init()
        let info = Bundle.main.infoDictionary ?? [:]
        guard info["SUFeedURL"] != nil, info["SUPublicEDKey"] != nil else { return }
        controller = SPUStandardUpdaterController(
            startingUpdater: true, updaterDelegate: self, userDriverDelegate: nil)
    }

    var canCheck: Bool { controller != nil }

    func check() {
        controller?.checkForUpdates(nil)
    }

    // A menu bar app rarely quits, so an update that waited for quit could wait for weeks.
    func updater(
        _ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
        immediateInstallationBlock: @escaping () -> Void
    ) -> Bool {
        installNow = immediateInstallationBlock
        installWhenIdle()
        return true
    }

    private func installWhenIdle() {
        guard let install = installNow else { return }
        guard isIdle() else {
            Task {
                try? await Task.sleep(for: .seconds(60))
                installWhenIdle()
            }
            return
        }
        installNow = nil
        install()
    }
}
