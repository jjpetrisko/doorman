import CryptoKit
import Foundation

/// The Worker as the app carries it: the built script and the Wrangler config it was built from,
/// so deploying from the app and from Wrangler yield the same Worker.
public struct WorkerBundle: Sendable {
    public let script: Data
    public let config: WorkerConfig
    /// Changes whenever the script or its config does; a deployed Worker with another is stale.
    public let version: String

    /// A secret-only change needs a distinct module so the running hub reloads its bindings.
    func scriptForDeployment(cloudChange: Bool) -> Data {
        guard cloudChange else { return script }
        return script + Data("\n// Deployment \(UUID().uuidString)\n".utf8)
    }

    public init(script: Data, config: Data) throws {
        self.script = script
        self.config = try JSONDecoder.snakeCase.decode(WorkerConfig.self, from: config)
        version = SHA256.hash(data: script + config).prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

/// The parts of `wrangler.jsonc` a deploy needs.
public struct WorkerConfig: Decodable, Sendable {
    public struct DurableObject: Decodable, Sendable { let name: String, className: String }
    public struct DurableObjects: Decodable, Sendable {
        let bindings: [DurableObject]
        let codeUpdateStrategy: CodeUpdateStrategy
    }
    struct CodeUpdateStrategy: Codable, Equatable, Sendable {
        enum Mode: String, Codable, Sendable { case immediate }
        let mode: Mode
    }
    public struct Migration: Decodable, Sendable { let tag: String, newSqliteClasses: [String]? }
    public struct KVNamespace: Decodable, Sendable { let binding: String }
    public struct Limit: Codable, Equatable, Sendable { let limit: Int, period: Int }
    public struct RateLimit: Decodable, Sendable { let name: String, namespaceId: String, simple: Limit }
    public struct Observability: Codable, Equatable, Sendable { let enabled: Bool }

    public let name: String
    let compatibilityDate: String
    let compatibilityFlags: [String]
    let durableObjects: DurableObjects
    let migrations: [Migration]
    let kvNamespaces: [KVNamespace]
    let ratelimits: [RateLimit]
    let observability: Observability?
}

/// What Cloudflare's script upload takes besides the script itself.
struct UploadMetadata: Encodable, Equatable {
    struct Binding: Encodable, Equatable {
        let type: String
        let name: String
        var className: String?
        var namespaceId: String?
        var text: String?
        var simple: WorkerConfig.Limit?
    }
    struct Migrations: Encodable, Equatable {
        struct Step: Encodable, Equatable { let newSqliteClasses: [String] }
        let oldTag: String?
        let newTag: String
        let steps: [Step]
    }

    let mainModule: String
    let compatibilityDate: String
    let compatibilityFlags: [String]
    private(set) var bindings: [Binding]
    let migrations: Migrations?
    let observability: WorkerConfig.Observability?
    // A live Hub can keep the previous secret for five minutes if a deployment omits this.
    let codeUpdateStrategy: WorkerConfig.CodeUpdateStrategy
    let keepBindings = ["secret_text"]

    /// `deployedTag` is the Worker's current migration tag: only later migrations are sent, and
    /// Cloudflare rejects the upload if the tag has moved since.
    init(
        config: WorkerConfig, module: String, kvNamespaces: [String: String], origin: URL,
        devicePublicKey: String, deployedTag: String?, cloudSecret: String? = nil
    ) {
        mainModule = module
        codeUpdateStrategy = config.durableObjects.codeUpdateStrategy
        compatibilityDate = config.compatibilityDate
        compatibilityFlags = config.compatibilityFlags
        observability = config.observability
        bindings =
            config.durableObjects.bindings.map {
                Binding(type: "durable_object_namespace", name: $0.name, className: $0.className)
            }
            + config.kvNamespaces.map {
                Binding(type: "kv_namespace", name: $0.binding, namespaceId: kvNamespaces[$0.binding])
            }
            + config.ratelimits.map {
                Binding(type: "ratelimit", name: $0.name, namespaceId: $0.namespaceId, simple: $0.simple)
            }
            + [
                Binding(type: "plain_text", name: "ORIGIN", text: origin.absoluteString),
                Binding(type: "secret_text", name: "DEVICE_PUBLIC_KEY", text: devicePublicKey),
            ]
        if let cloudSecret {
            bindings.append(Binding(type: "secret_text", name: "ICLOUD_ACCOUNT", text: cloudSecret))
        }
        let applied = config.migrations.firstIndex { $0.tag == deployedTag }.map { $0 + 1 } ?? 0
        let pending = config.migrations[applied...]
        migrations = pending.last.map { last in
            Migrations(
                oldTag: deployedTag, newTag: last.tag,
                steps: pending.map { Migrations.Step(newSqliteClasses: $0.newSqliteClasses ?? []) })
        }
    }
}

public struct CloudflareError: LocalizedError, Equatable {
    public let message: String
    public var errorDescription: String? { message }

    public let accessDenied: Bool

    package let responseStatus: Int?
    package let providerCode: Int?
    public init(message: String, accessDenied: Bool = false, responseStatus: Int? = nil, providerCode: Int? = nil) {
        self.responseStatus = responseStatus
        self.providerCode = providerCode
        self.accessDenied = accessDenied
        self.message = message
    }

    static let secureConnectionFailed = CloudflareError(
        message: "Couldn’t establish a secure connection to Cloudflare. Try again.")

    public static let wrongTarget = CloudflareError(
        message: "This account or Worker doesn’t match this Mac’s connector. Use the original account and workers.dev address.")

    static func denied(status: Int, method: String, url: URL, data: Data) -> Self {
        struct Response: Decodable {
            struct Problem: Decodable { let code: Int }
            let errors: [Problem]
        }
        let operation = switch (method, url.lastPathComponent) {
        case (_, "accounts"): "listing accounts"
        case (_, "settings"): "reading Worker settings"
        case (_, "scripts"): "listing Workers"
        case (_, "namespaces"): "creating KV storage"
        case ("GET", "subdomain"): "reading the workers.dev address"
        case ("PUT", "subdomain"): "creating the workers.dev address"
        case ("POST", "subdomain"): "enabling the Worker"
        case ("PATCH", "secrets-bulk"), ("DELETE", "ICLOUD_ACCOUNT"): "removing the iCloud password"
        default: "uploading the Worker"
        }
        let code = (try? JSONDecoder().decode(Response.self, from: data))?.errors.first?.code
        let detail = code.map { ", code \($0)" } ?? ""
        let hint = status == 401
            ? "Check that you pasted the complete API token."
            : "Check the token’s account, permissions and restrictions."
        return Self(
            message: "Cloudflare denied access while \(operation) (HTTP \(status)\(detail)). \(hint)",
            accessDenied: true)
    }
}

/// Puts the bundled Worker into the owner's Cloudflare account with their API token: the same
/// steps `wrangler deploy` takes, over Cloudflare's REST API.
public struct CloudflareDeployer: Sendable {
    private let token: String
    private let session: URLSession
    private static let api = URL(string: "https://api.cloudflare.com/client/v4/")!

    /// The token page, pre-filled with exactly the permissions a deploy needs.
    public static let tokenPage: URL = {
        let permissions =
            #"[{"key":"workers_scripts","type":"edit"},{"key":"workers_kv_storage","type":"edit"},{"key":"account_settings","type":"read"}]"#
        var page = URLComponents(string: "https://dash.cloudflare.com/")!
        page.queryItems = [
            URLQueryItem(name: "to", value: "/:account/api-tokens"),
            URLQueryItem(name: "permissionGroupKeys", value: permissions),
            URLQueryItem(name: "name", value: "Doorman"),
        ]
        return page.url!
    }()

    public init(token: String, session: URLSession = .shared) {
        self.token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        self.session = session
    }

    /// Checks account visibility without changing the connector.
    public func verify() async throws {
        _ = try await accountID()
    }

    /// Confirm only the binding's presence. Never request the password value.
    public func hasCloudPassword(_ bundle: WorkerBundle, installation: Installation) async throws -> Bool {
        try await passwordTarget(bundle, installation: installation).present
    }

    private func passwordTarget(_ bundle: WorkerBundle, installation: Installation) async throws
        -> (origin: URL, path: String, present: Bool)
    {
        guard case .existing(_, .some) = installation else { throw CloudflareError.wrongTarget }
        let id = try await accountID()
        let account = "accounts/\(id)"
        let name = bundle.config.name
        guard let domain = try await workersSubdomain(account),
            let origin = URL(string: "https://\(name).\(domain).workers.dev")
        else { throw CloudflareError.wrongTarget }
        try installation.check(origin: origin)
        let settings: DeployedSettings = try await call("GET", "\(account)/workers/scripts/\(name)/settings")
        try installation.check(account: id, deployedNamespace: settings.oauthNamespace())
        return (origin, "\(account)/workers/scripts/\(name)", settings.hasPassword)
    }

    private struct SecretFailure: Decodable {
        struct Problem: Decodable { let code: Int }
        let errors: [Problem]
    }

    private struct SecretServiceError: Error {
        let status: Int
        let code: Int?
    }

    private func removePassword(_ bundle: WorkerBundle, installation: Installation) async throws -> URL {
        let delays = [0, 1, 4, 10]
        for (index, delay) in delays.enumerated() {
            if delay > 0 { try await Task.sleep(for: .seconds(delay)) }
            try Task.checkCancellation()
            // An error can follow a committed write. Recheck the actual binding and pinned
            // installation before every attempt, including the single-secret fallback.
            let target = try await passwordTarget(bundle, installation: installation)
            guard target.present else { return target.origin }
            try Task.checkCancellation()
            do {
                try await deleteCloudSecret(script: target.path, individual: index >= 2)
                return target.origin
            } catch let error as SecretServiceError {
                if index == delays.count - 1 {
                    throw CloudflareError(message: "Cloudflare couldn’t remove the password (HTTP \(error.status)).",
                        responseStatus: error.status, providerCode: error.code)
                }
            }
        }
        throw CloudflareError.wrongTarget
    }

    private func deleteCloudSecret(script: String, individual: Bool) async throws {
        // Keep writes off the pooled connection used by the settings checks.
        let isolated = URLSession(configuration: session === URLSession.shared ? .ephemeral : session.configuration)
        defer { isolated.finishTasksAndInvalidate() }
        let client = CloudflareDeployer(token: token, session: isolated)
        if individual {
            let _: Empty = try await client.call("DELETE", "\(script)/secrets/ICLOUD_ACCOUNT")
        } else {
            let _: Empty = try await client.send("PATCH", "\(script)/secrets-bulk",
                body: Data(#"{"secrets":{"ICLOUD_ACCOUNT":null}}"#.utf8),
                contentType: "application/merge-patch+json")
        }
    }

    public struct Target: Codable, Sendable {
        let origin: URL
        let accountID: String
        let namespace: String

        public func save() throws {
            try ProtectedPreferences.save(JSONEncoder().encode(self), "connectorTarget")
        }
    }

    public enum Installation: Sendable {
        case fresh, pending(Target), existing(URL, Target?)

        public static func load(configured: Bool) throws -> Self {
            let saved = try ProtectedPreferences.data("connectorTarget").map {
                try JSONDecoder().decode(Target.self, from: $0)
            }
            let origin = try ProtectedPreferences.data("origin")
            guard configured == (origin != nil) else {
                throw CloudflareError(message: "Unlock your Mac and reopen Doorman to check its setup.")
            }
            guard let origin else { return saved.map(Self.pending) ?? .fresh }
            guard let url = URL(string: String(decoding: origin, as: UTF8.self)),
                saved == nil || saved?.origin == url
            else { throw CloudflareError.wrongTarget }
            return .existing(url, saved)
        }

        func check(account: String, deployedNamespace: String?) throws {
            switch self {
            case .fresh:
                guard deployedNamespace == nil else {
                    throw CloudflareError(message:
                        "This account already has a Doorman connector. Use the original Mac to manage it or choose a separate account for this Mac.")
                }
            case .pending(let target):
                guard target.accountID == account,
                    deployedNamespace == nil || target.namespace == deployedNamespace
                else { throw CloudflareError.wrongTarget }
            case .existing(_, let target):
                guard let deployedNamespace else { throw CloudflareError.wrongTarget }
                if let target, target.accountID != account || target.namespace != deployedNamespace {
                    throw CloudflareError.wrongTarget
                }
            }
        }

        func check(origin: URL) throws {
            switch self {
            case .fresh: return
            case .pending(let target):
                guard target.origin == origin else { throw CloudflareError.wrongTarget }
            case .existing(let expected, _):
                guard expected == origin else { throw CloudflareError.wrongTarget }
            }
        }
    }

    public enum CloudAccountChange: Sendable { case set(String), remove, reloadAfterRemoval }

    static func checkAccess<Value>(
        retrying: (@Sendable (Bool) async -> Void)?,
        now: () -> ContinuousClock.Instant = { .now },
        sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        check: () async throws -> Value
    ) async throws -> Value {
        guard let retrying else { return try await check() }
        var deadline: ContinuousClock.Instant?
        while true {
            try Task.checkCancellation()
            do {
                let result = try await check()
                if deadline != nil { await retrying(false) }
                return result
            } catch let error as CloudflareError where error.accessDenied {
                let end = deadline ?? now().advanced(by: .seconds(15))
                if deadline == nil {
                    deadline = end
                    await retrying(true)
                }
                let remaining = now().duration(to: end)
                guard remaining > .zero else { throw error }
                try await sleep(min(.seconds(3), remaining))
                guard now() <= end.advanced(by: .milliseconds(250)) else { throw error }
            }
        }
    }

    public func deploy(
        _ bundle: WorkerBundle, devicePublicKey: String, installation: Installation,
        cloudAccount: CloudAccountChange? = nil,
        remember: @Sendable (Target) throws -> Void = { try $0.save() },
        retrying: (@Sendable (Bool) async -> Void)? = nil
    ) async throws -> URL {
        let name = bundle.config.name
        if case .remove = cloudAccount {
            return try await removePassword(bundle, installation: installation)
        }
        // Only repeat reads. A failed write may already have changed the account.
        let (id, deployed, current) = try await Self.checkAccess(retrying: retrying) {
            let id = try await accountID()
            let account = "accounts/\(id)"
            let deployed = try await deployedScript(account, name: name)
            try installation.check(account: id, deployedNamespace: deployed.kvNamespaces["OAUTH_KV"])
            if cloudAccount != nil {
                guard case .existing = installation else { throw CloudflareError.wrongTarget }
            }
            if case .reloadAfterRemoval = cloudAccount {
                guard case .existing(_, .some) = installation, !deployed.hasPassword else {
                    throw CloudflareError.wrongTarget
                }
            }
            return (id, deployed, try await workersSubdomain(account))
        }
        try Task.checkCancellation()
        let account = "accounts/\(id)"
        let subdomain: String
        if let current {
            subdomain = current
        } else {
            guard case .fresh = installation else { throw CloudflareError.wrongTarget }
            subdomain = try await createWorkersSubdomain(account)
        }
        guard let origin = URL(string: "https://\(name).\(subdomain).workers.dev") else {
            throw CloudflareError(message: "Cloudflare returned an unusable workers.dev name.")
        }
        try installation.check(origin: origin)
        var kv = deployed.kvNamespaces
        if case .pending(let target) = installation { kv["OAUTH_KV"] = target.namespace }
        for binding in bundle.config.kvNamespaces where kv[binding.binding] == nil {
            kv[binding.binding] = try await kvNamespace(
                account, title: "\(name)-\(binding.binding.lowercased())")
        }
        guard let oauth = kv["OAUTH_KV"] else { throw CloudflareError.wrongTarget }
        // Save before upload so a failed activation can resume only with the same namespace.
        try remember(Target(origin: origin, accountID: id, namespace: oauth))
        // Send the password with the verified bundle so a failed upload cannot install it separately.
        let secret: String? = if case .set(let value) = cloudAccount { value } else { nil }
        let metadata = UploadMetadata(
            config: bundle.config, module: "index.js", kvNamespaces: kv, origin: origin,
            devicePublicKey: devicePublicKey, deployedTag: deployed.migrationTag, cloudSecret: secret)
        let script = bundle.scriptForDeployment(cloudChange: cloudAccount != nil)
        do {
            try await upload(account, name: name, metadata: metadata, script: script)
        } catch let failure as CloudflareError where failure == .secureConnectionFailed && secret != nil && !deployed.hasPassword {
            // Only repeat a first save after rechecking both the pinned target and the binding.
            try await Task.sleep(for: .seconds(1))
            if try await !hasCloudPassword(bundle, installation: installation) {
                try Task.checkCancellation()
                try await upload(account, name: name, metadata: metadata, script: script)
            }
        }
        if case .reloadAfterRemoval = cloudAccount { return origin }
        let _: Empty = try await call(
            "POST", "\(account)/workers/scripts/\(name)/subdomain",
            json: ["enabled": true, "previews_enabled": false])
        return origin
    }

    // An account token belongs to exactly one account, which the owner picked when creating it.
    private func accountID() async throws -> String {
        struct Account: Decodable { let id: String }
        let accounts: [Account] = try await call("GET", "accounts")
        guard accounts.count == 1, let account = accounts.first else {
            throw CloudflareError(
                message:
                    "That token must work for exactly one Cloudflare account. Create it again for one account."
            )
        }
        return account.id
    }

    // A new account has no workers.dev name yet; it gets one the owner can change in Cloudflare.
    private struct Subdomain: Decodable { let subdomain: String }

    private func workersSubdomain(_ account: String) async throws -> String? {
        do {
            let found: Subdomain = try await call("GET", "\(account)/workers/subdomain")
            return found.subdomain
        } catch is Missing {
            return nil
        }
    }

    private func createWorkersSubdomain(_ account: String) async throws -> String {
        let chosen = "doorman-" + UUID().uuidString.prefix(8).lowercased()
        let created: Subdomain = try await call(
            "PUT", "\(account)/workers/subdomain", json: ["subdomain": chosen])
        return created.subdomain
    }

    struct DeployedSettings: Decodable {
        struct Binding: Decodable {
            let type: String, name: String, namespaceId: String?
        }
        private(set) var bindings: [Binding]
        var hasPassword: Bool {
            bindings.contains { $0.name == "ICLOUD_ACCOUNT" && $0.type == "secret_text" }
        }

        func oauthNamespace() throws -> String {
            guard bindings.contains(where: { $0.type == "durable_object_namespace" && $0.name == "HUB" }),
                bindings.contains(where: { $0.type == "secret_text" && $0.name == "DEVICE_PUBLIC_KEY" }),
                let id = bindings.first(where: { $0.type == "kv_namespace" && $0.name == "OAUTH_KV" })?.namespaceId,
                !id.isEmpty
            else {
                throw CloudflareError(message: "A different Worker already uses the name doorman. Choose another Cloudflare account.")
            }
            return id
        }
    }

    private func deployedScript(
        _ account: String, name: String
    ) async throws -> (migrationTag: String?, kvNamespaces: [String: String], hasPassword: Bool) {
        struct Script: Decodable { let id: String, migrationTag: String? }
        let settings: DeployedSettings
        do {
            settings = try await call("GET", "\(account)/workers/scripts/\(name)/settings")
        } catch is Missing {
            return (nil, [:], false)
        }
        let namespace = try settings.oauthNamespace()
        let scripts: [Script] = try await call("GET", "\(account)/workers/scripts")
        guard let script = scripts.first(where: { $0.id == name }) else {
            throw CloudflareError(message: "Couldn’t verify the existing connector. Try again later.")
        }
        return (script.migrationTag, ["OAUTH_KV": namespace], settings.hasPassword)
    }

    private func kvNamespace(_ account: String, title: String) async throws -> String {
        struct Namespace: Decodable { let id: String }
        let created: Namespace = try await call(
            "POST", "\(account)/storage/kv/namespaces", json: ["title": "\(title)-\(UUID().uuidString)"])
        return created.id
    }

    private func upload(_ account: String, name: String, metadata: UploadMetadata, script: Data) async throws
    {
        let boundary = "doorman-\(UUID().uuidString)"
        var body = Data()
        func part(_ name: String, filename: String? = nil, type: String, data: Data) {
            body += Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"".utf8)
            if let filename { body += Data("; filename=\"\(filename)\"".utf8) }
            body += Data("\r\nContent-Type: \(type)\r\n\r\n".utf8) + data + Data("\r\n".utf8)
        }
        part("metadata", type: "application/json", data: try JSONEncoder.snakeCase.encode(metadata))
        part(
            metadata.mainModule, filename: metadata.mainModule, type: "application/javascript+module",
            data: script)
        body += Data("--\(boundary)--\r\n".utf8)
        let _: Empty = try await send(
            "PUT", "\(account)/workers/scripts/\(name)", body: body,
            contentType: "multipart/form-data; boundary=\(boundary)")
    }

    // MARK: Requests

    private struct Empty: Decodable {}
    private struct Missing: Error {}
    private struct Envelope<Result: Decodable>: Decodable {
        struct Problem: Decodable { let message: String }
        let success: Bool
        let errors: [Problem]
        let result: Result?
    }

    private func call<Result: Decodable>(
        _ method: String, _ path: String, json: [String: any Sendable]? = nil
    ) async throws -> Result {
        try await send(
            method, path, body: try json.map { try JSONSerialization.data(withJSONObject: $0) },
            contentType: "application/json")
    }

    private func send<Result: Decodable>(
        _ method: String, _ path: String, body: Data?, contentType: String
    ) async throws -> Result {
        guard let url = URL(string: path, relativeTo: Self.api) else {
            throw CloudflareError(message: "Doorman built a bad Cloudflare address.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let data: Data
        let response: URLResponse
        do {
            if method == "PUT", let body {
                // Keep the multipart upload off the pooled connection used for preflight reads.
                let upload = URLSession(configuration: session === URLSession.shared ? .ephemeral : session.configuration)
                defer { upload.finishTasksAndInvalidate() }
                (data, response) = try await upload.upload(for: request, from: body)
            } else {
                request.httpBody = body
                do {
                    (data, response) = try await session.data(for: request)
                } catch let error as URLError where method == "GET" && error.code == .secureConnectionFailed {
                    try await Task.sleep(for: .milliseconds(500))
                    let fresh = URLSession(configuration: session === URLSession.shared ? .ephemeral : session.configuration)
                    defer { fresh.finishTasksAndInvalidate() }
                    (data, response) = try await fresh.data(for: request)
                }
            }
        } catch let error as URLError where error.code == .secureConnectionFailed {
            throw CloudflareError.secureConnectionFailed
        } catch let error as URLError where error.code == .networkConnectionLost {
            throw CloudflareError(message: "The connection dropped before Cloudflare replied.")
        } catch {
            throw CloudflareError(
                message: "Doorman couldn’t reach Cloudflare. Check your internet connection.")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 || status == 403 {
            throw CloudflareError.denied(status: status, method: method, url: url, data: data)
        }
        if status == 404 { throw Missing() }
        if method == "PUT", contentType.hasPrefix("multipart/form-data"), status >= 400 {
            let failure = try? JSONDecoder().decode(SecretFailure.self, from: data)
            throw CloudflareError(message: "Cloudflare rejected the connector upload (HTTP \(status)).",
                responseStatus: status, providerCode: failure?.errors.first?.code)
        }
        if method == "PATCH" || method == "DELETE", (500...599).contains(status) {
            let failure = try? JSONDecoder().decode(SecretFailure.self, from: data)
            throw SecretServiceError(status: status, code: failure?.errors.first?.code)
        }
        let envelope = try? JSONDecoder.snakeCase.decode(Envelope<Result>.self, from: data)
        guard let envelope, envelope.success else {
            throw CloudflareError(
                message: "Cloudflare: \(envelope?.errors.first?.message ?? "HTTP \(status)")")
        }
        if let result = envelope.result { return result }
        if let empty = Empty() as? Result { return empty }
        throw CloudflareError(message: "Cloudflare sent an empty answer.")
    }
}

extension JSONDecoder {
    static let snakeCase: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }()
}

extension JSONEncoder {
    static let snakeCase: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = .sortedKeys
        return encoder
    }()
}

/// The owner's Cloudflare API token, kept so Doorman can update their Worker with each new
/// version. The token can edit Workers and KV and read account settings.
public enum CloudflareToken {
    private static let service = "doorman.cloudflare-token"

    public static func load() -> String? {
        (try? Keychain.read(service: service)).flatMap { String(data: $0, encoding: .utf8) }
    }

    public static func save(_ token: String) throws {
        try Keychain.write(Data(token.utf8), service: service)
    }
}

/// An interrupted save may be verified again, but only the active Turn On request can grant access.
package struct CloudVerification {
    package enum Intent: Equatable {
        case recover
        case enable(address: String, attempt: UUID?)
    }

    package enum Decision: Equatable {
        case wait, reconnect, retry(String), verified(String, enable: Bool)
    }

    package let intent: Intent
    private var staleReplies = 0

    private mutating func staleReply() -> Decision {
        staleReplies += 1
        return [2, 5, 10, 15, 20].contains(staleReplies) ? .reconnect : .wait
    }

    package init(_ intent: Intent) { self.intent = intent }

    package mutating func receive(address: String?, attempt: UUID?, error: String?, phase: CloudCheckPhase?) -> Decision {
        guard let address else {
            if phase == .malformed || phase == .incomplete {
                return .retry("The connector couldn’t read the saved account. Replace the password to reconnect.")
            }
            return staleReply()
        }
        if case .enable(let expected, let id) = intent {
            guard address == expected, id == nil || id == attempt else { return staleReply() }
        }
        if let error {
            if error == "iCloud refused the password." {
                return .retry("iCloud rejected the sign-in. Check your email address and replace the app-specific password.")
            }
            return .retry(Self.retryMessage(phase))
        }
        return .verified(address, enable: intent != .recover)
    }

    package static func retryMessage(_ phase: CloudCheckPhase?) -> String {
        switch phase {
        case .incoming: "Password saved. Couldn’t verify incoming iCloud mail."
        case .outgoing: "Password saved. Incoming mail works, but outgoing mail didn’t connect."
        case .absent: "Your connector hasn’t loaded the saved password yet."
        default: "The connector hasn’t confirmed sign-in yet."
        }
    }
}

package enum PasswordRemoval: Equatable, Sendable {
    case removed, stillSaved, unknown

    // The deployed settings can change before the running connector sees the new binding.
    @MainActor package static func waitForConnector(
        sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        reconnect: () async -> Void, present: () async -> Bool?,
        refreshStale: (() async -> Void)? = nil
    ) async -> Bool {
        var refreshed = false
        for delay in [3, 5, 8, 12, 16, 20, 20, 8] {
            guard !Task.isCancelled else { return false }
            await reconnect()
            for _ in 0..<delay {
                do { try await sleep(.seconds(1)) } catch { return false }
                guard let bound = await present() else { continue }
                if !bound { return true }
                if !refreshed, let refreshStale {
                    refreshed = true
                    await refreshStale()
                    break
                }
            }
        }
        return false
    }

    // A lost upload response is ambiguous. Retry only reads and never authorize another write.
    @MainActor package static func confirm(
        sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        present: () async throws -> Bool
    ) async -> Self {
        for delay in [0, 1, 3] {
            do {
                try Task.checkCancellation()
                if delay > 0 { try await sleep(.seconds(delay)) }
                if try await !present() { return .removed }
                if delay == 3 { return .stillSaved }
            } catch is CancellationError { return .unknown }
            catch { continue }
        }
        return .unknown
    }
}
