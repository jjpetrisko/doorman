import Foundation
import Security
import Synchronization
import Testing

@testable import DoormanCore

@Test func credentialsUseOnlyThePrivateDeviceKeychain() {
    let query = Keychain.item("doorman.cloudflare-token")
    #expect(query[kSecUseDataProtectionKeychain] as? Bool == true)
    #expect(query[kSecAttrSynchronizable] as? Bool == false)
}

private let wranglerConfig = URL(filePath: #filePath)
    .deletingLastPathComponent().appending(path: "../../../worker/wrangler.jsonc").standardized

private func metadata(deployedTag: String?, secret: String? = nil) throws -> [String: Any] {
    let bundle = try WorkerBundle(
        script: Data("export default {}".utf8), config: Data(contentsOf: wranglerConfig))
    let upload = UploadMetadata(
        config: bundle.config, module: "index.js", kvNamespaces: ["OAUTH_KV": "kv1"],
        origin: URL(string: "https://doorman.owner.workers.dev")!, devicePublicKey: "BPK",
        deployedTag: deployedTag, cloudSecret: secret)
    return try JSONSerialization.jsonObject(with: JSONEncoder.snakeCase.encode(upload)) as! [String: Any]
}

@Test func uploadsEveryBindingTheWranglerConfigDeclares() throws {
    let first = try metadata(deployedTag: nil)
    let bindings = (first["bindings"] as! [[String: Any]]).map { "\($0["type"]!) \($0["name"]!)" }
    #expect(
        Set(bindings) == [
            "durable_object_namespace HUB", "kv_namespace OAUTH_KV", "ratelimit REGISTRATIONS",
            "plain_text ORIGIN", "secret_text DEVICE_PUBLIC_KEY",
        ])
    #expect(first["main_module"] as? String == "index.js")
    // Ordinary app upgrades preserve the stored password.
    #expect(first["keep_bindings"] as? [String] == ["secret_text"])
    let migrations = first["migrations"] as! [String: Any]
    #expect(migrations["old_tag"] == nil)
    #expect(migrations["new_tag"] as? String == "v1")
    #expect((migrations["steps"] as! [[String: Any]]).first?["new_sqlite_classes"] as? [String] == ["Hub"])
}

@Test func everyConnectorUploadAppliesBindingChangesImmediately() throws {
    for secret in [nil, "synthetic"] {
        let upload = try metadata(deployedTag: "v1", secret: secret)
        #expect(upload["code_update_strategy"] as? [String: String] == ["mode": "immediate"])
        #expect(upload["keep_bindings"] as? [String] == ["secret_text"])
    }
}

@Test func sendsNoMigrationTheWorkerAlreadyHas() throws {
    #expect(try metadata(deployedTag: "v1")["migrations"] == nil)
}

@Test func tokenPageAsksOnlyForWhatADeployNeeds() throws {
    let query = URLComponents(url: CloudflareDeployer.tokenPage, resolvingAgainstBaseURL: false)!.queryItems!
    let permissions =
        try JSONSerialization.jsonObject(
            with: Data(query.first { $0.name == "permissionGroupKeys" }!.value!.utf8)) as! [[String: String]]
    #expect(
        Set(permissions.map { "\($0["key"]!):\($0["type"]!)" }) == [
            "workers_scripts:edit", "workers_kv_storage:edit", "account_settings:read",
        ])
    #expect(CloudflareDeployer.tokenPage.absoluteString.contains("permissionGroupKeys=%5B"))
}

@Test func onlyReusesStorageBoundToAnExistingConnector() throws {
    typealias Settings = CloudflareDeployer.DeployedSettings
    let bindings = [
        Settings.Binding(type: "durable_object_namespace", name: "HUB", namespaceId: nil),
        Settings.Binding(type: "secret_text", name: "DEVICE_PUBLIC_KEY", namespaceId: nil),
        Settings.Binding(type: "kv_namespace", name: "OAUTH_KV", namespaceId: "original"),
    ]
    #expect(try Settings(bindings: bindings).oauthNamespace() == "original")
    for index in bindings.indices {
        var unrelated = bindings
        unrelated.remove(at: index)
        #expect(throws: CloudflareError.self) {
            try Settings(bindings: unrelated).oauthNamespace()
        }
    }
}

private final class ConnectorFixture: URLProtocol, @unchecked Sendable {
    static let tlsWrites = Mutex<[String: Int]>([:])
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let result: String
        var status = 200
        let token = request.value(forHTTPHeaderField: "Authorization")
        let fresh = token == "Bearer first-install" || token == "Bearer denied-write"
        let key = token ?? ""
        let retry = key.hasPrefix("Bearer tls-")
        if retry && request.httpMethod == "PUT" {
            let count = Self.tlsWrites.withLock { attempts in
                attempts[key, default: 0] += 1
                return attempts[key]
            }
            if count == 1 || key == "Bearer tls-persistent" {
                client?.urlProtocol(self, didFailWithError: URLError(.secureConnectionFailed))
                return
            }
        }
        switch (request.httpMethod, url.lastPathComponent) {
        case ("GET", "accounts") where token == "Bearer invalid":
            status = 401
            result = "null"
        case ("GET", "settings") where token == "Bearer limited":
            status = 403
            result = "null"
        case ("GET", "settings") where fresh:
            status = 404
            result = "null"
        case ("POST", "namespaces") where token == "Bearer denied-write":
            status = 403
            result = "null"
        case ("POST", "namespaces") where fresh:
            result = #"{"id":"new-storage"}"#
        case ("PUT", "doorman"), ("POST", "subdomain"):
            if !fresh && !retry && token != "Bearer upgrade" && token != "Bearer refresh" {
                Issue.record("Unexpected deployment")
            }
            result = "{}"
        case ("GET", "accounts"):
            result = #"[{"id":"owner"}]"#
        case ("GET", "settings") where token == "Bearer saved" || token == "Bearer refresh" || key == "Bearer tls-existing" || (key == "Bearer tls-committed" && Self.tlsWrites.withLock { $0[key] != nil }):
            result = #"""
                {"bindings":[
                    {"type":"durable_object_namespace","name":"HUB"},
                    {"type":"secret_text","name":"DEVICE_PUBLIC_KEY"},
                    {"type":"secret_text","name":"ICLOUD_ACCOUNT"},
                    {"type":"kv_namespace","name":"OAUTH_KV","namespace_id":"original"}
                ]}
                """#
        case ("GET", "settings"):
            result = #"""
                {"bindings":[
                    {"type":"durable_object_namespace","name":"HUB"},
                    {"type":"secret_text","name":"DEVICE_PUBLIC_KEY"},
                    {"type":"kv_namespace","name":"OAUTH_KV","namespace_id":"original"}
                ]}
                """#
        case ("GET", "scripts"):
            result = #"[{"id":"doorman","migration_tag":"v1"}]"#
        case ("GET", "subdomain"):
            result = #"{"subdomain":"owner"}"#
        default:
            Issue.record("Unexpected connector write or unrecognized request")
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let body = status == 403
            ? #"{"errors":[{"code":10000,"message":"private detail"}],"success":false}"#
            : "{\"success\":true,\"errors\":[],\"result\":\(result)}"
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Test func rejectsWrongConnectorBeforeAnyWrite() async throws {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [ConnectorFixture.self]
    let deployer = CloudflareDeployer(token: "fixture", session: URLSession(configuration: config))
    let bundle = try WorkerBundle(script: Data(), config: Data(contentsOf: wranglerConfig))
    let origin = URL(string: "https://doorman.owner.workers.dev")!
    let other = URL(string: "https://doorman.other.workers.dev")!
    let account = CloudflareDeployer.Target(origin: origin, accountID: "other", namespace: "original")
    let replaced = CloudflareDeployer.Target(origin: origin, accountID: "owner", namespace: "changed")
    let attempts: [(CloudflareDeployer.Installation, CloudflareDeployer.CloudAccountChange?)] = [
        (.fresh, nil), (.existing(other, nil), nil), (.existing(origin, account), .set("fixture")),
        (.existing(origin, replaced), .remove), (.pending(replaced), nil),
    ]
    for (installation, change) in attempts {
        await #expect(throws: CloudflareError.self) {
            _ = try await deployer.deploy(
                bundle, devicePublicKey: "fixture", installation: installation, cloudAccount: change,
                remember: { _ in Issue.record("Unexpected target change") })
        }
    }
}

@Test func retriesOnlyTheInstallationThatStartedHere() throws {
    typealias Installation = CloudflareDeployer.Installation
    let origin = URL(string: "https://doorman.owner.workers.dev")!
    let target = CloudflareDeployer.Target(origin: origin, accountID: "owner", namespace: "original")
    try Installation.fresh.check(account: "owner", deployedNamespace: nil)
    try Installation.pending(target).check(account: "owner", deployedNamespace: nil)
    try Installation.pending(target).check(account: "owner", deployedNamespace: "original")
    try Installation.existing(origin, target).check(account: "owner", deployedNamespace: "original")
    #expect(throws: CloudflareError.wrongTarget) {
        try Installation.existing(origin, target).check(account: "owner", deployedNamespace: nil)
    }
}

@Test func passwordTravelsOnlyInTheRequestedBundleUpload() throws {
    let upload = try metadata(deployedTag: "v1", secret: "synthetic")
    let bindings = try #require(upload["bindings"] as? [[String: Any]])
    let account = bindings.filter { $0["name"] as? String == "ICLOUD_ACCOUNT" }
    #expect(account.count == 1)
    #expect(account.first?["type"] as? String == "secret_text")
    #expect(account.first?["text"] as? String == "synthetic")
    let upgrade = try metadata(deployedTag: "v1")
    let next = try #require(upgrade["bindings"] as? [[String: Any]])
    #expect(!next.contains { $0["name"] as? String == "ICLOUD_ACCOUNT" })
}

@Test(arguments: [true, false])
func deploysToNewAndExistingConnectors(fresh: Bool) async throws {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [ConnectorFixture.self]
    let deployer = CloudflareDeployer(
        token: fresh ? "first-install" : "upgrade", session: URLSession(configuration: config))
    let bundle = try WorkerBundle(script: Data("export default {}".utf8), config: Data(contentsOf: wranglerConfig))
    let origin = URL(string: "https://doorman.owner.workers.dev")!
    let target = CloudflareDeployer.Target(origin: origin, accountID: "owner", namespace: "original")
    let deployed = try await deployer.deploy(
        bundle, devicePublicKey: "fixture", installation: fresh ? .fresh : .existing(origin, target)
    ) { saved in
        #expect(saved.accountID == "owner")
        #expect(saved.namespace == (fresh ? "new-storage" : "original"))
        #expect(saved.origin == origin)
    }
    #expect(deployed == origin)
}

@Test func reportsCloudflareFailureStageWithoutResponseText() async throws {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [ConnectorFixture.self]
    let bundle = try WorkerBundle(script: Data(), config: Data(contentsOf: wranglerConfig))
    for (token, detail) in [
        ("invalid", "listing accounts (HTTP 401)"),
        ("limited", "reading Worker settings (HTTP 403, code 10000)"),
    ] {
        let deployer = CloudflareDeployer(token: token, session: URLSession(configuration: config))
        do {
            _ = try await deployer.deploy(
                bundle, devicePublicKey: "fixture", installation: .fresh,
                remember: { _ in Issue.record("Unexpected write") })
            Issue.record("Access denial ignored")
        } catch let error as CloudflareError {
            #expect(error.accessDenied)
            #expect(error.localizedDescription.contains(detail))
            #expect(!error.localizedDescription.contains("private detail"))
        }
    }
}

private actor RetryProgress {
    var states: [Bool] = []
    func record(_ value: Bool) { states.append(value) }
}

@Test func setupRecoversFromTemporaryDenial() async throws {
    let progress = RetryProgress()
    var attempts = 0
    let account = try await CloudflareDeployer.checkAccess(
        retrying: { await progress.record($0) }, sleep: { duration in
            #expect(duration == .seconds(3))
        }
    ) {
        attempts += 1
        if attempts < 3 { throw CloudflareError(message: "waiting", accessDenied: true) }
        return "owner"
    }
    #expect(account == "owner")
    #expect(await progress.states == [true, false])
}

@Test func setupStopsAtDeadlineWithLatestDenial() async {
    let start = ContinuousClock.now
    var time = start
    var attempts = 0
    do {
        try await CloudflareDeployer.checkAccess(
            retrying: { _ in }, now: { time }, sleep: { time = time.advanced(by: $0) }
        ) { () -> Void in
            attempts += 1
            throw CloudflareError(message: "denied at \(attempts)", accessDenied: true)
        }
        Issue.record("Expected denial")
    } catch {
        #expect(error.localizedDescription == "denied at 6")
        #expect(start.duration(to: time) == .seconds(15))
    }
}

@Test func cancelledSetupSkipsNextCheck() async {
    var attempts = 0
    do {
        try await CloudflareDeployer.checkAccess(
            retrying: { _ in }, sleep: { _ in throw CancellationError() }
        ) { () -> Void in
            attempts += 1
            throw CloudflareError(message: "denied", accessDenied: true)
        }
    } catch {
        #expect(error is CancellationError)
    }
    #expect(attempts == 1)
}

@Test func setupNeverRetriesWritesOrWrongTargets() async throws {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [ConnectorFixture.self]
    let bundle = try WorkerBundle(script: Data(), config: Data(contentsOf: wranglerConfig))
    for token in ["denied-write", "upgrade"] {
        let deployer = CloudflareDeployer(token: token, session: URLSession(configuration: config))
        do {
            _ = try await deployer.deploy(
                bundle, devicePublicKey: "fixture", installation: .fresh,
                remember: { _ in Issue.record("Unexpected target change") },
                retrying: { _ in Issue.record("Unexpected retry") })
            Issue.record("Unexpected success")
        } catch let error as CloudflareError {
            #expect(error.accessDenied == (token == "denied-write"))
            if error.accessDenied { #expect(error.message.contains("creating KV storage")) }
        }
    }
}

@Test(arguments: [true, false])
func checksInterruptedUploadWithoutWriting(saved: Bool) async throws {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [ConnectorFixture.self]
    let deployer = CloudflareDeployer(
        token: saved ? "saved" : "absent", session: URLSession(configuration: config))
    let bundle = try WorkerBundle(script: Data(), config: Data(contentsOf: wranglerConfig))
    let origin = URL(string: "https://doorman.owner.workers.dev")!
    let target = CloudflareDeployer.Target(origin: origin, accountID: "owner", namespace: "original")
    let found = try await deployer.hasCloudPassword(bundle, installation: .existing(origin, target))
    #expect(found == saved)
    let wrong = CloudflareDeployer.Target(origin: origin, accountID: "owner", namespace: "other")
    await #expect(throws: CloudflareError.wrongTarget) {
        _ = try await deployer.hasCloudPassword(bundle, installation: .existing(origin, wrong))
    }
    await #expect(throws: CloudflareError.wrongTarget) {
        _ = try await deployer.hasCloudPassword(bundle, installation: .fresh)
    }
}

@Test func changingCloudAccessRefreshesTheModuleWithoutEmbeddingAccountData() throws {
    let script = Data("export default {}".utf8)
    let bundle = try WorkerBundle(script: script, config: Data(contentsOf: wranglerConfig))
    #expect(bundle.scriptForDeployment(cloudChange: false) == script)
    let first = bundle.scriptForDeployment(cloudChange: true)
    #expect(first.starts(with: script))
    #expect(first != bundle.scriptForDeployment(cloudChange: true))
}

@Test func staleAccountReconnectsAndHonorsOnlyTheOriginalTurnOn() {
    let id = UUID()
    let address = "owner@example.com"
    var check = CloudVerification(.enable(address: address, attempt: id))
    #expect(check.receive(address: nil, attempt: nil, error: nil, phase: .absent) == .wait)
    #expect(check.receive(address: nil, attempt: nil, error: nil, phase: .absent) == .reconnect)
    #expect(check.receive(address: nil, attempt: nil, error: nil, phase: .absent) == .wait)
    #expect(check.receive(address: address, attempt: UUID(), error: nil, phase: nil) == .wait)
    #expect(check.receive(address: "other@example.com", attempt: id, error: nil, phase: nil) == .reconnect)
    #expect(check.receive(address: address, attempt: id, error: nil, phase: .outgoing) == .verified(address, enable: true))
}

@Test func recoveringCloudAccessDoesNotGrantPermission() {
    let address = "owner@example.com"
    var check = CloudVerification(.recover)
    #expect(check.receive(address: address, attempt: UUID(), error: nil, phase: .outgoing) == .verified(address, enable: false))
    var enable = CloudVerification(.enable(address: address, attempt: nil))
    #expect(enable.receive(address: address, attempt: UUID(), error: nil, phase: .outgoing) == .verified(address, enable: true))
}

@Test func interruptedSignInKeepsThePasswordAndIdentifiesTheFailedStep() {
    var check = CloudVerification(.recover)
    for (phase, label) in [(CloudCheckPhase.incoming, "incoming"), (.outgoing, "outgoing")] {
        guard case .retry(let message) = check.receive(address: "owner@example.com", attempt: nil, error: "Timeout", phase: phase)
        else { Issue.record("Unverified credentials were accepted."); return }
        #expect(message.contains(label))
        #expect(message.contains("Password saved"))
    }
    guard case .retry(let message) = check.receive(address: "owner@example.com", attempt: nil, error: "iCloud refused the password.", phase: .incoming)
    else { Issue.record("Rejected credentials were accepted."); return }
    #expect(message.contains("rejected"))
    #expect(check.receive(address: nil, attempt: nil, error: nil, phase: .malformed) ==
        .retry("The connector couldn’t read the saved account. Replace the password to reconnect."))
}

@Test func immediateReloadRejectsAReplacementPassword() async throws {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [ConnectorFixture.self]
    let bundle = try WorkerBundle(script: Data(), config: Data(contentsOf: wranglerConfig))
    let origin = URL(string: "https://doorman.owner.workers.dev")!
    let target = CloudflareDeployer.Target(origin: origin, accountID: "owner", namespace: "original")
    let installation = CloudflareDeployer.Installation.existing(origin, target)
    let present = CloudflareDeployer(token: "saved", session: URLSession(configuration: config))
    await #expect(throws: CloudflareError.wrongTarget) {
        _ = try await present.deploy(bundle, devicePublicKey: "fixture", installation: installation,
            cloudAccount: .reloadAfterRemoval, remember: { _ in Issue.record("Unexpected deployment") })
    }
    let cleared = CloudflareDeployer(token: "upgrade", session: URLSession(configuration: config))
    let result = try await cleared.deploy(bundle, devicePublicKey: "fixture", installation: installation,
        cloudAccount: .reloadAfterRemoval, remember: { _ in })
    #expect(result == origin)
}

@MainActor @Test func staleRemovalReloadsOnceAndRequiresFreshConfirmation() async {
    var connections = 0
    var reloads = 0
    let result = await PasswordRemoval.waitForConnector(
        sleep: { _ in }, reconnect: { connections += 1 },
        present: { connections == 1 ? nil : connections < 4 },
        refreshStale: {
            #expect(connections == 2)
            reloads += 1
        })
    #expect(result && connections == 4 && reloads == 1)
}

@MainActor @Test func verifiesRemovalAcrossStaleAndUnavailableConnections() async {
    var connections = 0
    let cleared = await PasswordRemoval.waitForConnector(sleep: { _ in }, reconnect: {
        connections += 1
    }, present: { connections < 3 ? true : connections == 3 ? nil : false })
    #expect(cleared)
    #expect(connections == 4)
    let unknown = await PasswordRemoval.waitForConnector(sleep: { _ in }, reconnect: {}, present: { nil })
    #expect(!unknown)
    let stale = await PasswordRemoval.waitForConnector(sleep: { _ in }, reconnect: {}, present: { true })
    #expect(!stale)
}

@MainActor @Test func connectorPropagationOutlastsTheFirstMinute() async {
    var seconds = 0
    var cached = true
    let result = await PasswordRemoval.waitForConnector(
        sleep: { _ in seconds += 1 },
        reconnect: { cached = seconds < 60 },
        present: { cached })
    #expect(result)
    #expect(seconds > 60)
}

@Test func persistentMissingBindingReconnectsOnAScheduleWithoutEnablingAccess() {
    var check = CloudVerification(.recover)
    for count in 1...24 {
        let decision = check.receive(address: nil, attempt: nil, error: nil, phase: .absent)
        #expect(decision == ([2, 5, 10, 15, 20].contains(count) ? .reconnect : .wait))
    }
    #expect(check.receive(address: "me@example.com", attempt: nil, error: nil, phase: .outgoing)
        == .verified("me@example.com", enable: false))
}

private final class RemovalFixture: URLProtocol, @unchecked Sendable {
    struct State {
        var present = true
        var deletes = 0
        var writes = 0
    }

    static let states = Mutex<[String: State]>([:])
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        let mode = request.value(forHTTPHeaderField: "Authorization")!
        var status = 200
        let result: String
        switch (request.httpMethod, url.lastPathComponent) {
        case ("GET", "accounts"): result = #"[{"id":"owner"}]"#
        case ("GET", "subdomain"): result = #"{"subdomain":"owner"}"#
        case ("GET", "settings"):
            let state = Self.states.withLock { $0[mode] ?? State() }
            let secret = state.present ? #",{"type":"secret_text","name":"ICLOUD_ACCOUNT"}"# : ""
            let namespace = mode == "Bearer switched" && state.writes == 2 ? "changed" : "original"
            result = """
                {"bindings":[
                    {"type":"durable_object_namespace","name":"HUB"},
                    {"type":"secret_text","name":"DEVICE_PUBLIC_KEY"},
                    {"type":"secret_text","name":"OTHER"},
                    {"type":"kv_namespace","name":"OAUTH_KV","namespace_id":"\(namespace)"}\(secret)
                ]}
                """
        case ("DELETE", "ICLOUD_ACCOUNT"):
            #expect(url.path == "/client/v4/accounts/owner/workers/scripts/doorman/secrets/ICLOUD_ACCOUNT")
            #expect(request.httpBody == nil)
            status = Self.states.withLock { states in
                states[mode, default: State()].deletes += 1
                if mode == "Bearer down" { return 503 }
                states[mode]?.present = false
                return mode == "Bearer lost" ? 500 : 200
            }
            result = "{}"
        case ("PATCH", "secrets-bulk"):
            #expect(url.path == "/client/v4/accounts/owner/workers/scripts/doorman/secrets-bulk")
            #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/merge-patch+json")
            var payload = request.httpBody ?? Data()
            if let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: 128)
                while true {
                    let count = stream.read(&buffer, maxLength: 128)
                    if count <= 0 { break }
                    payload.append(contentsOf: buffer.prefix(count))
                }
            }
            #expect(payload == Data(#"{"secrets":{"ICLOUD_ACCOUNT":null}}"#.utf8))
            status = Self.states.withLock { states in
                states[mode, default: State()].writes += 1
                let first = states[mode]?.writes == 1
                if mode == "Bearer denied" { return 403 }
                if ["Bearer down", "Bearer fallback", "Bearer lost", "Bearer switched"].contains(mode) || (mode == "Bearer transient" && first) { return 500 }
                states[mode]?.present = false
                return mode == "Bearer committed" ? 500 : 200
            }
            result = "{}"
        default:
            Issue.record("Unexpected Worker upload or other request")
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let errors = status == 503 ? #"[{"code":10013,"message":"private fixture"}]"# : status == 500 ? #"[{"code":10001,"message":"private fixture"}]"# : "[]"
        let body = "{\"success\":\(status == 200),\"errors\":\(errors),\"result\":\(result)}"
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor @Test(arguments: ["transient", "committed", "fallback", "lost", "switched", "down", "denied", "success", "absent"])
func removesJustTheCloudPasswordAfterCheckingTheOriginalInstallation(_ mode: String) async throws {
    let key = "Bearer " + mode
    RemovalFixture.states.withLock { $0[key] = .init(present: mode != "absent") }
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [RemovalFixture.self]
    let deployer = CloudflareDeployer(token: mode, session: URLSession(configuration: config))
    let bundle = try WorkerBundle(script: Data(), config: Data(contentsOf: wranglerConfig))
    let origin = URL(string: "https://doorman.owner.workers.dev")!
    let target = CloudflareDeployer.Target(origin: origin, accountID: "owner", namespace: "original")
    let install = CloudflareDeployer.Installation.existing(origin, target)
    let failed = ["down", "denied", "switched"].contains(mode)
    do {
        _ = try await deployer.deploy(bundle, devicePublicKey: "fixture", installation: install,
            cloudAccount: .remove, remember: { _ in Issue.record("Unexpected deployment") })
        #expect(!failed)
    } catch let error as CloudflareError {
        #expect(failed)
        #expect(error.accessDenied == (mode == "denied"))
        if mode == "down" {
            #expect(error.responseStatus == 503)
            #expect(error.providerCode == 10013)
            #expect(!error.message.contains("private fixture"))
        }
    }
    if mode == "switched" {
        #expect(RemovalFixture.states.withLock { $0[key]?.deletes } == 0)
        return
    }
    let checked = await PasswordRemoval.confirm(sleep: { _ in }) {
        try await deployer.hasCloudPassword(bundle, installation: install)
    }
    #expect(checked == (failed ? .stillSaved : .removed))
    let expected = mode == "absent" ? 0 : ["transient", "down", "fallback", "lost"].contains(mode) ? 2 : 1
    let writes = RemovalFixture.states.withLock { $0[key]?.writes }
    #expect(writes == expected)
    let deletes = RemovalFixture.states.withLock { $0[key]?.deletes }
    #expect(deletes == (["fallback", "lost"].contains(mode) ? 1 : mode == "down" ? 2 : 0))
}

@MainActor @Test func removalChecksActualStateAfterAnAmbiguousResponse() async {
    var replies: [Bool?] = [nil, true, false]
    let removed = await PasswordRemoval.confirm(sleep: { _ in }) {
        guard let present = replies.removeFirst() else { throw URLError(.networkConnectionLost) }
        return present
    }
    #expect(removed == .removed)
    let saved = await PasswordRemoval.confirm(sleep: { _ in }) { true }
    #expect(saved == .stillSaved)
    let unknown = await PasswordRemoval.confirm(sleep: { _ in }) { throw URLError(.timedOut) }
    #expect(unknown == .unknown)
}

@Test(arguments: ["retry", "persistent", "committed", "existing"])
func firstSaveRechecksBeforeRetryingATLSFailure(_ mode: String) async throws {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [ConnectorFixture.self]
    let bundle = try WorkerBundle(script: Data(), config: Data(contentsOf: wranglerConfig))
    let origin = URL(string: "https://doorman.owner.workers.dev")!
    let target = CloudflareDeployer.Target(origin: origin, accountID: "owner", namespace: "original")
    let deployer = CloudflareDeployer(token: "tls-" + mode, session: URLSession(configuration: config))
    do {
        _ = try await deployer.deploy(bundle, devicePublicKey: "fixture", installation: .existing(origin, target),
            cloudAccount: .set("synthetic"), remember: { _ in })
        #expect(mode == "retry" || mode == "committed")
    } catch let error as CloudflareError {
        #expect(error == .secureConnectionFailed)
        #expect(mode == "persistent" || mode == "existing")
    }
    let writes = ConnectorFixture.tlsWrites.withLock { $0["Bearer tls-" + mode] }
    #expect(writes == (mode == "committed" || mode == "existing" ? 1 : 2))
}
