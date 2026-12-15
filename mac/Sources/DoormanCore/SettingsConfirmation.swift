import Observation

/// Several edits can be in flight. Only the latest confirmation ends the wait.
@MainActor @Observable
package final class SettingsConfirmation {
    package private(set) var pending = false
    package private(set) var delayed = false
    private var revision = 0
    @ObservationIgnored private(set) var timer: Task<Void, Never>?

    package init() {}

    package func begin(_ revision: Int) {
        self.revision = revision
        guard !pending else { return }
        pending = true
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(1500))
        timer = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard !Task.isCancelled else { return }
            self?.delayed = true
        }
    }

    package func applied(_ revision: Int) {
        guard self.revision == revision else { return }
        timer?.cancel()
        timer = nil
        pending = false
        delayed = false
    }
}
