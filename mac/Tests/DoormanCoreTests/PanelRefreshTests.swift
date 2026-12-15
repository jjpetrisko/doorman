import Foundation
import Testing

@testable import DoormanCore

@MainActor @Test func panelShowsCachedStatusDuringSlowPermissionChecks() async {
    let refresh = PanelRefresh()
    let release = DispatchSemaphore(value: 0)
    var status = "cached"
    let first = refresh.start {
        #expect(!Thread.isMainThread)
        #expect(release.wait(timeout: .now() + 3) == .success)
        return "updated"
    } apply: { status = $0 }
    let duplicate = refresh.start { "duplicate" } apply: { status = $0 }
    #expect(first == duplicate)
    #expect(status == "cached")
    release.signal()
    await first.value
    #expect(status == "updated")
    await refresh.start { "reopened" } apply: { status = $0 }.value
    #expect(status == "reopened")
}

@MainActor @Test func oldPermissionCheckCannotOverwritePromptResult() async {
    let refresh = PanelRefresh()
    var allowed = false
    let stale = refresh.start { false } apply: { allowed = $0 }
    refresh.invalidate()
    allowed = true
    await stale.value
    #expect(allowed)
}
