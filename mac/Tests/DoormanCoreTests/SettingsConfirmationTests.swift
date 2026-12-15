import Testing

@testable import DoormanCore

@MainActor @Test func quickConfirmationNeverRaisesAWarning() async throws {
    let state = SettingsConfirmation()
    state.begin(1)
    #expect(state.pending && !state.delayed)
    let timer = try #require(state.timer)
    state.applied(1)
    #expect(!state.pending && !state.delayed)
    await timer.value
    #expect(!state.delayed)
}

@MainActor @Test func repeatedEditsKeepTheOriginalWaitAndRequireTheLatestConfirmation() async throws {
    let state = SettingsConfirmation()
    state.begin(1)
    let timer = try #require(state.timer)
    state.begin(2)
    state.applied(1)
    #expect(state.pending)
    #expect(state.timer == timer)
    await timer.value
    #expect(state.delayed)
    state.begin(3)
    state.applied(2)
    #expect(state.pending && state.delayed)
    state.applied(3)
    #expect(!state.pending && !state.delayed)
    state.begin(4)
    #expect(state.pending && !state.delayed)
    state.applied(4)
}
