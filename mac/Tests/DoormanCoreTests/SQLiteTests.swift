import Foundation
import Testing

@testable import DoormanCore

@Test func failedDatabaseOpensLeaveConcurrentReadersIntact() async throws {
    let mail = try FakeMail()
    defer { try? FileManager.default.removeItem(at: mail.root) }
    let index = mail.root.appending(path: "V10/MailData/Envelope Index").path
    let missing = mail.root.appending(path: "missing").path
    try await withThrowingTaskGroup(of: Void.self) { group in
        for _ in 0..<4 {
            group.addTask {
                for _ in 0..<25 {
                    #expect(throws: ReadOnlyDatabase.Failure.self) { try ReadOnlyDatabase(path: missing) }
                    let db = try ReadOnlyDatabase(path: index)
                    var count: Int64?
                    try db.query("SELECT COUNT(*) FROM mailboxes") { count = $0.int(0) }
                    #expect(count == 3)
                }
            }
        }
        try await group.waitForAll()
    }
    #expect(!FileManager.default.fileExists(atPath: missing))
}
