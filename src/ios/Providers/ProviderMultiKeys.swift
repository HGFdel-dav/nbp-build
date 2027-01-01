import Foundation
import Security
import CryptoKit

/// Backup failures are explicit and carry no credential material.
enum ProviderMultiKeyBackupError: Error, Equatable, Sendable {
    case cancelled
    case keychainUnreadable
    case keychainCorrupted
}

/// Request-local identity. Do not print a lease: it contains a credential.
struct ProviderKeyLease: Sendable {
    let id: String
    let key: String
    // A late success must not reactivate a key parked by a newer request.
    var startedAt: Date = Date()
}

/// Final successful request identity only. No raw credential in notifications.
struct ProviderQuotaSuccess: Sendable {
    let instanceId: String
    let rowId: String
    let credentialIdentity: String
    let succeededAt: Date
    // nil preserves compatibility for existing internal/manual events. New
    // request paths bind the quota epoch BEFORE sending, not at completion.
    var requestEpoch: UUID? = nil
    static func identity(_ key: String) -> String {
        let value = key.trimmingCharacters(in: .whitespacesAndNewlines)
        return SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// Success-only observation of a credential already frozen by a factory.
/// Carries no raw key, never leases/retries, and leaves identity revalidation
/// to the quota service. Call only at the final successful request boundary.
struct ProviderConsumptionReporter: Sendable {
    let instanceId: String
    let rowId: String
    let credentialIdentity: String
    private var requestEpoch: UUID?

    init?(instanceId: String, mainAPIKey: String) {
        let key = mainAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return nil }
        self.instanceId = instanceId
        rowId = "main"
        credentialIdentity = ProviderQuotaSuccess.identity(key)
        requestEpoch = nil
    }

    /// Call immediately before the provider sends. Reusable providers receive
    /// a fresh request-local epoch each time; no key lookup/selection occurs.
    func started() -> Self {
        var request = self
        request.requestEpoch = ProviderQuotaService.shared.consumptionEpoch(for: instanceId)
        return request
    }

    func succeeded(at succeededAt: Date) {
        guard let requestEpoch else { return } // Construction is not a request.
        let event = ProviderQuotaSuccess(instanceId: instanceId, rowId: rowId,
            credentialIdentity: credentialIdentity, succeededAt: succeededAt, requestEpoch: requestEpoch)
        ProviderMultiKeyManager.shared.reportQuotaSuccess(event)
    }
}

enum MultiKeyFailureKind: Sendable {
    case credential, forbidden, identityRejected, quota, rateLimit, transient, gatewayTimeout, requestTooLarge, network, other
    case clientAdmissionDenied

    var mayTryAnotherKey: Bool {
        switch self {
        // A transport failure says nothing about the credential. Retrying the
        // same key after the path recovers avoids shuffling keys pointlessly.
        //
        // [T-codex-identity-selfheal] An identity-level 403 is about the
        // client's installation id, not the key: rotating keys cannot fix it
        // and every extra 403 feeds the relay's abuse scoring.
        case .network, .other, .requestTooLarge, .identityRejected: return false
        case .clientAdmissionDenied: return false
        default: return true
        }
    }

    /// Only these category summaries, never provider bodies, reach storage.
    fileprivate var summary: String {
        switch self {
        case .credential: return AppLocalized("Invalid API key")
        case .forbidden: return AppLocalized("Access denied")
        case .identityRejected: return AppLocalized("Access denied (client identity)")
        case .clientAdmissionDenied: return "站点不允许此客户端（client_not_allowed）"
        case .quota: return AppLocalized("Insufficient balance or quota")
        case .rateLimit: return AppLocalized("Rate limited")
        case .transient: return AppLocalized("Service temporarily unavailable")
        case .gatewayTimeout: return AppLocalized("Gateway timed out")
        case .requestTooLarge: return AppLocalized("Request too large")
        case .network: return AppLocalized("Network line failed")
        case .other: return AppLocalized("Request failed")
        }
    }

    static func classify(_ error: Error) -> MultiKeyFailureKind {
        guard !isCancellation(error) else { return .other }
        return classifyUncancelled(error, depth: 0)
    }

    private static func isCancellation(_ error: Error, depth: Int = 0) -> Bool {
        guard depth < 16 else { return false }
        if error is CancellationError { return true }
        if let llm = error as? LLMError {
            switch llm {
            case .cancelled: return true
            case .networkError(let e), .decodingError(let e):
                return isCancellation(e, depth: depth + 1)
            case .unknown(let e):
                if let e { return isCancellation(e, depth: depth + 1) }
            default: break
            }
        }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { return true }
        if let e = ns.userInfo[NSUnderlyingErrorKey] as? Error {
            return isCancellation(e, depth: depth + 1)
        }
        return false
    }

    private static func classifyUncancelled(_ error: Error, depth: Int) -> MultiKeyFailureKind {
        guard depth < 16 else { return .other }
        if error is ProviderClientAdmissionRejection { return .clientAdmissionDenied }
        if error is ProviderChatAPINoReplayFailure || error is ProviderChatAPIError { return .other }
        if let llm = error as? LLMError {
            switch llm {
            case .invalidAPIKey: return .credential
            case .rateLimited: return .rateLimit
            case .networkError: return .network
            case .transientError(let message, let statusCode):
                // Preserve the real HTTP status AND its service error payload.
                // A 503 model_not_found is routing, not a faulty credential.
                // Local/transport-generated transients have no HTTP evidence.
                guard let statusCode else { return .other }
                return classifyProviderMessage("HTTP \(statusCode): \(message)")
            case .providerError(let message): return classifyProviderMessage(message)
            case .unknown(let e):
                if let e { return classifyUncancelled(e, depth: depth + 1) }
                return .other
            case .cancelled, .decodingError: return .other
            }
        }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain { return .network }
        if let e = ns.userInfo[NSUnderlyingErrorKey] as? Error {
            return classifyUncancelled(e, depth: depth + 1)
        }
        return .other
    }

    private static func classifyProviderMessage(_ text: String) -> MultiKeyFailureKind {
        // Only a leading HTTP status / [status] is evidence, not numbers in a
        // body or a provider's symbolic error code. Keep the rest as service
        // detail so a 429 cannot hide an explicit exhausted-credit error.
        var status: Int?
        var body = text
        let pattern = #"(?i)^\s*(?:HTTP\s+(?:\[\s*(\d{3})\s*\]|(\d{3}))|\[\s*(\d{3})\s*\])(?=$|[\s:;,\.\-])"#
        if let regex = try? NSRegularExpression(pattern: pattern),
           let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let whole = Range(match.range, in: text) {
            status = (1..<match.numberOfRanges).compactMap { index -> Int? in
                guard let range = Range(match.range(at: index), in: text) else { return nil }
                return Int(text[range])
            }.first
            body = String(text[whole.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n:;,.\u{002D}"))
        }
        // Status-first exceptions: these concern transport or request size,
        // regardless of any quota wording the body happens to contain.
        if status == 403, ProviderClientAdmissionRejection.matches(status: 403, body: body) { return .clientAdmissionDenied }
        if status == 408 { return .network }
        if status == 413 { return .requestTooLarge }
        if let status, (520...523).contains(status) { return .other }
        let message = ProviderServiceError.detail(from: body).lowercased()
        if ["context length", "context_length", "maximum context", "invalid schema",
            "invalid_schema", "content policy", "content_policy", "content_filter",
            "model not found", "model_not_found", "no available channel", "无可用渠道"].contains(where: { message.contains($0) }) { return .other }
        switch status {
        case 401: return .credential
        case 403:
            // `[403] identity rejected:` is emitted by the Codex mask path when
            // the relay refuses this installation id.
            if message.contains("identity rejected") { return .identityRejected }
            return .forbidden
        case 402: return .quota
        case 524: return .gatewayTimeout
        case .some(500...599): return .transient
        default: break
        }
        // Explicit billing/account exhaustion wins even when the envelope says
        // rate_limit_exceeded (several OpenAI-compatible relays do exactly that).
        if ["insufficient balance", "insufficient_balance", "insufficientbalance", "balance_not_enough",
            "insufficient quota", "insufficient_quota", "insufficient_user_quota", "insufficient funds",
            "insufficient_funds", "billing_hard_limit_reached", "billing_limit_reached",
            "you exceeded your current quota", "exceeded your current quota", "payment_required",
            "balance exhausted", "insufficient credits", "credit balance too low", "credits exhausted",
            "余额不足", "余额耗尽", "余额已耗尽", "余额用完", "余额已用完", "余额为零",
            "额度耗尽", "额度已耗尽", "额度不足", "额度用尽", "额度已用完",
            "配额不足", "配额耗尽", "配额已耗尽", "配额用尽", "配额已用完",
            "欠费", "积分不足", "点数不足", "arrearage"].contains(where: { message.contains($0) }) { return .quota }
        // Per-minute/second token/request quotas are throttling, not debt.
        // Do not infer exhaustion merely from RESOURCE_EXHAUSTED or "quota".
        let shortWindow = ["per minute", "per-minute", "per_minute", "perminute",
                           "per second", "per-second", "per_second", "persecond", "每分钟", "每秒"]
            .contains(where: { message.contains($0) })
        if !shortWindow, ["quota exhausted", "quota_exhausted", "quotaexhausted", "quota exceeded", "quota_exceeded",
                          "token quota", "token_quota", "not enough quota", "usage_limit_reached"]
            .contains(where: { message.contains($0) }) { return .quota }
        if status == 429 { return .rateLimit }
        if ["invalid api key", "invalid_api_key", "incorrect api key", "authentication_error",
            "authentication failed", "unauthorized", "api_key_invalid", "expired api key", "revoked api key"]
            .contains(where: { message.contains($0) }) { return .credential }
        if ["permission denied", "permission_denied", "insufficient permissions", "does not have permission", "access denied"]
            .contains(where: { message.contains($0) }) { return .forbidden }
        if ["rate limit", "rate_limit", "too many requests", "concurrency limit", "resource_exhausted",
            "concurrent request", "requests-per-minute", "requests per minute",
            "request per minute", "限流", "请求过于频繁", "并发超限"]
            .contains(where: { message.contains($0) }) { return .rateLimit }
        if shortWindow, message.contains("quota") { return .rateLimit }
        return .other
    }
}

/// Service-error decoding shared by HTTP and SSE entry points. It only reads
/// error-envelope fields, never generated text/tool arguments, and never turns
/// a symbolic/numeric JSON `code` into an invented HTTP status. No bodies are
/// logged or stored here; MultiKey records category summaries only.
enum ProviderServiceError {
    static func detail(from body: String) -> String {
        guard let data = body.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return String(body.prefix(2048))
        }
        return detail(fromError: json)
    }

    private static func detail(fromError value: Any, depth: Int = 0) -> String {
        guard depth < 6 else { return "Provider error" }
        if let text = value as? String { return String(text.prefix(2048)) }
        guard let object = value as? [String: Any] else { return "Provider error" }
        if let error = object["error"], !(error is NSNull) {
            return detail(fromError: error, depth: depth + 1)
        }
        if let response = object["response"] as? [String: Any], let error = response["error"], !(error is NSNull) {
            return detail(fromError: error, depth: depth + 1)
        }
        // Put short machine-readable reasons first; a long message must not
        // truncate away billing_hard_limit_reached / insufficient_quota.
        let tags = ["code", "type", "status", "reason"].compactMap { name -> String? in
            if let text = object[name] as? String { return "\(name)=\(text.prefix(160))" }
            if let number = object[name] as? Int { return "\(name)=\(number)" }
            return nil
        }
        let message = (object["message"] as? String) ?? "Provider returned an error without a message"
        return (tags + [String(message.prefix(2048))]).joined(separator: ": ")
    }

    static func httpError(statusCode: Int, body: String) -> LLMError {
        let message = "HTTP \(statusCode): \(detail(from: body))"
        let error = LLMError.providerError(message: message)
        if statusCode == 401 { return .invalidAPIKey(detail: message) }
        // Preserve ordinary .rateLimited behavior, but never discard an
        // explicit billing reason hidden inside a 429 response.
        if statusCode == 429, MultiKeyFailureKind.classify(error) == .rateLimit { return .rateLimited }
        let transientStatuses: Set<Int> = [408, 500, 502, 503, 504, 520, 521, 522, 523, 524, 529]
        if transientStatuses.contains(statusCode) {
            let kind = MultiKeyFailureKind.classify(error)
            // Keep origin-unreachable 520–523 on the existing transient path;
            // the key classifier still forbids rotation. Routing/context
            // errors, in contrast, are permanent request/provider failures.
            if kind != .other || (520...523).contains(statusCode) {
                return .transientError(message: message, statusCode: statusCode)
            }
        }
        return error
    }

    static func streamError(in event: [String: Any]) -> LLMError? {
        let response = event["response"] as? [String: Any]
        let candidate = event["error"] ?? response?["error"]
        let error = candidate.flatMap { $0 is NSNull ? nil : $0 }
        let type = event["type"] as? String
        let status = (event["status"] as? String) ?? (response?["status"] as? String)
        guard error != nil || type == "error" || type == "response.failed" || status == "failed" else { return nil }
        let message = "Stream error: \(detail(fromError: error ?? event))"
        let result = LLMError.providerError(message: message)
        let kind = MultiKeyFailureKind.classify(result)
        // An explicit billing/account problem must keep its real kind so the
        // caller can move to the next key instead of throttling-retrying.
        if kind == .quota || kind == .credential { return result }
        // Retain the existing server/overload countdown without inventing an
        // HTTP code. `rate_limit_exceeded` used to take this path too: it is a
        // same-model retry, NOT a reason to fall back through the model group,
        // so it must stay transient unless its wording was billing (above).
        if let object = error as? [String: Any] {
            let code = object["code"] as? String
            let errorType = object["type"] as? String
            if code == "server_error" || code == "rate_limit_exceeded"
                || errorType == "overloaded_error" || errorType == "server_error" {
                return .transientError(message: message)
            }
        }
        if kind == .rateLimit { return .rateLimited }
        return result
    }
}

/// [T-multikey] One API key under a provider, plus the bookkeeping needed to
/// route around it when it starts failing.
///
/// Modelled on Kelivo's `ApiKeyConfig` (Chevey339/kelivo, AGPL-3.0): the same
/// four-state lifecycle, the same consecutive-failure rule. Reimplemented in
/// Swift — their Dart is read for design only, nothing is copied.
struct ProviderAPIKey: Codable, Identifiable, Hashable, Sendable {

    enum Status: String, Codable, Sendable {
        /// Usable.
        case active
        /// Turned off by the user; never selected.
        case disabled
        /// Failed `maxConsecutiveFailures` times in a row. Skipped until the
        /// cooldown expires, then it gets another chance on its own.
        case error
    }

    let id: String
    var key: String
    /// Optional label so two keys from the same site are distinguishable.
    var name: String?
    var isEnabled: Bool
    var status: Status
    var successCount: Int
    var failureCount: Int
    var consecutiveFailures: Int
    var lastUsed: Date?
    var lastError: String?
    var updatedAt: Date
    /// Optional for old Keychain blobs; rate limits can recover sooner than 5 min.
    var unavailableUntil: Date? = nil

    init(key: String, name: String? = nil) {
        self.id = UUID().uuidString
        self.key = key
        self.name = name
        self.isEnabled = true
        self.status = .active
        self.successCount = 0
        self.failureCount = 0
        self.consecutiveFailures = 0
        self.lastUsed = nil
        self.lastError = nil
        self.updatedAt = Date()
    }

    /// Never show a full key in the UI — only the head and tail.
    var masked: String {
        guard key.count > 14 else { return String(repeating: "•", count: 10) }
        return key.prefix(6) + "…" + key.suffix(4)
    }

    /// True when the key is currently selectable. `error` keys come back once
    /// `recoveryInterval` has passed since they were marked.
    func isSelectable(recoveryInterval: TimeInterval, now: Date = Date()) -> Bool {
        guard isEnabled, !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        if let until = unavailableUntil, now < until { return false }
        switch status {
        case .active:
            return true
        case .disabled:
            return false
        case .error:
            return now >= (unavailableUntil ?? updatedAt.addingTimeInterval(recoveryInterval))
        }
    }
}

/// [T-multikey] How to pick the next key.
enum MultiKeyStrategy: String, Codable, CaseIterable, Sendable {
    case roundRobin
    case priority
    case random
    case leastUsed

    var displayName: String {
        switch self {
        case .roundRobin: return "轮询"
        case .priority:   return "顺序优先"
        case .random:     return "随机"
        case .leastUsed:  return "最少使用"
        }
    }

    var explanation: String {
        switch self {
        case .roundRobin: return "依次使用每个 Key，用完最后一个再回到第一个。最均衡，推荐。"
        case .priority:   return "固定用主 Key；主 Key 报错或被停用后，才按列表顺序用轮询 1、2、3。"
        case .random:     return "每次随机挑一个。分散得最开，但不好预期。"
        case .leastUsed:  return "优先选累计用得最少的那个。长期最省。"
        }
    }
}

/// [T-multikey] Per-provider key ring.
///
/// Storage split:
///   - the keys themselves → Keychain, one JSON blob per provider, **not**
///     iCloud-synchronised (same reasoning as the dashboard access token:
///     credentials stay on this device)
///   - the switch, strategy and round-robin cursor → UserDefaults, since they
///     are preferences rather than secrets
final class ProviderMultiKeyManager: @unchecked Sendable {

    static let shared = ProviderMultiKeyManager()
    /// [T-multikey-log] Rotation and parking decisions reach the log file.
    static let logger = AppLogger(category: "MultiKey")
    private init() {}

    /// After this long, an `error` key is retried once on its own.
    static let recoveryInterval: TimeInterval = 5 * 60
    /// Consecutive failures before a key is parked.
    static let maxConsecutiveFailures = 3

    private let servicePrefix = "com.openminis.app.provider.multikeys"
    private let enabledPrefix = "provider.multikey.enabled."
    private let strategyPrefix = "provider.multikey.strategy."
    private let cursorPrefix = "provider.multikey.cursor."
    // [T-multikey-freeze-20261101] This mutex protects MEMORY ONLY. No
    // Security/UserDefaults call, JSON codec, queue wait or callback may run
    // while it is held. A blocked storage daemon must never block UI readers.
    // This lock protects memory snapshots only. Storage has a different lock;
    // readers/lease reservations NEVER wait for a Keychain/defaults operation.
    private let lock = NSLock()
    private let storageLock = NSLock()
    private var keySnapshots: [String: [ProviderAPIKey]] = [:]
    // Synchronous request-identity epoch, separate from persisted dirty
    // versions (which also track counters/cooldowns and may be cleared).
    private var credentialRevisions: [String: UUID] = [:]
    // Auth UI refreshes (including check-in) are not primary key writes.
    private var primaryKeyEpochs: [String: UUID] = [:]
    private var primaryStamps: [String: String] = [:]
    private var syncGeneration = UUID()
    private var checkedGeneration: [String: UUID] = [:]
    private var primarySyncScheduled = false

    func primaryKeyEpoch(for instanceId: String) -> UUID {
        lock.lock(); defer { lock.unlock() }
        if let current = primaryKeyEpochs[instanceId] { return current }
        let initial = UUID()
        primaryKeyEpochs[instanceId] = initial
        return initial
    }

    func invalidatePrimaryKey(for instanceId: String) {
        lock.lock(); defer { lock.unlock() }
        primaryStamps.removeValue(forKey: instanceId)
        checkedGeneration.removeValue(forKey: instanceId)
        primaryKeyEpochs[instanceId] = UUID()
        credentialRevisions[instanceId] = UUID()
    }
    // The notification identifies no provider. Coalesce bursts and compare
    // metadata only for previously checked instances, outside the memory lock.
    func notePrimarySync() {
        lock.lock()
        syncGeneration = UUID()
        let schedule = !primarySyncScheduled
        primarySyncScheduled = true
        lock.unlock()
        guard schedule else { return }
        DispatchQueue.global(qos: .utility).async { [self] in
            lock.lock()
            let ids = Array(primaryStamps.keys)
            primarySyncScheduled = false
            lock.unlock()
            for id in ids { refreshPrimaryStamp(for: id) }
        }
    }

    private func refreshPrimaryStamp(for instanceId: String) {
        lock.lock()
        let generation = syncGeneration
        let epoch = primaryKeyEpochs[instanceId]
        let needsRead = checkedGeneration[instanceId] != generation
        lock.unlock()
        guard needsRead, let stamp = ProviderKeychainHelper.primaryEditStamp(instanceId: instanceId) else { return }
        lock.lock(); defer { lock.unlock() }
        guard generation == syncGeneration, primaryKeyEpochs[instanceId] == epoch,
              checkedGeneration[instanceId] != generation else { return }
        if let old = primaryStamps[instanceId], old != stamp {
            primaryKeyEpochs[instanceId] = UUID()
            credentialRevisions[instanceId] = UUID()
        }
        primaryStamps[instanceId] = stamp
        checkedGeneration[instanceId] = generation
    }

    private var mainSnapshots: [String: MainState] = [:]
    private var cursorSnapshots: [String: Int] = [:]
    private var enabledSnapshots: [String: Bool] = [:]
    private var strategySnapshots: [String: MultiKeyStrategy] = [:]
    private var loaded: Set<String> = []
    private enum Dirty: Hashable { case ring, main, cursor, enabled, strategy }
    private var dirty: [String: Set<Dirty>] = [:]
    private var dirtyVersions: [String: [Dirty: UInt64]] = [:]
    private var persistenceErrors: Set<String> = []
    private var writers: [String: DispatchQueue] = [:]
    private var scheduledWriters: Set<String> = []
    private var loading: Set<String> = []

    static let didChange = Notification.Name("ProviderMultiKeyManager.didChange")
    static let didSucceed = Notification.Name("ProviderMultiKeyManager.didSucceed")

    private func notifyChange(_ instanceId: String, quotaCredentialsUnchanged: Bool = false) {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Self.didChange, object: instanceId,
                userInfo: ["quotaCredentialsUnchanged": quotaCredentialsUnchanged])
        }
    }
    func notifyQuotaSuccess(lease: ProviderKeyLease, for instanceId: String, succeededAt: Date, requestEpoch: UUID, credentialIdentity: String) {
        let current = lease.id == "main" ? ProviderKeychainHelper.loadAPIKey(instanceId: instanceId)
            : keys(for: instanceId).first { $0.id == lease.id && $0.isEnabled && $0.status != .disabled }?.key
        guard current?.trimmingCharacters(in: .whitespacesAndNewlines) == lease.key else { return }
        let event = ProviderQuotaSuccess(instanceId: instanceId, rowId: lease.id,
            credentialIdentity: credentialIdentity, succeededAt: succeededAt, requestEpoch: requestEpoch)
        reportQuotaSuccess(event)
    }

    func reportQuotaSuccess(_ event: ProviderQuotaSuccess) {
        // Ensure the service observes the FIRST successful request too. The
        // identical event is posted asynchronously: do not resample its time.
        // consumed's existing same-origin/time dedup handles didSucceed replay.
        ProviderQuotaService.shared.consumed(event)
        DispatchQueue.main.async { NotificationCenter.default.post(name: Self.didSucceed, object: event) }
    }

    /// Enqueue one writer per provider. The writer always snapshots the latest
    /// dirty domains and persists OUTSIDE the mutex. Concurrent edits cannot
    /// lose increments or enqueue a stale snapshot after a newer one.
    private func schedulePersistence(for instanceId: String) {
        lock.lock()
        guard !scheduledWriters.contains(instanceId) else { lock.unlock(); return }
        let queue = writers[instanceId] ?? DispatchQueue(label: "com.openminis.multikey.persist.\(instanceId)", qos: .utility)
        writers[instanceId] = queue
        scheduledWriters.insert(instanceId)
        lock.unlock()
        queue.async { [self] in persistLatest(for: instanceId) }
    }

    private func persistLatest(for instanceId: String) {
        storageLock.lock()
        defer { storageLock.unlock() }
        while true {
            lock.lock()
            let domains = dirty[instanceId] ?? []
            let versions = dirtyVersions[instanceId] ?? [:]
            let ring = keySnapshots[instanceId]
            let main = mainSnapshots[instanceId]
            let cursor = cursorSnapshots[instanceId]
            let enabled = enabledSnapshots[instanceId]
            let strategy = strategySnapshots[instanceId]
            if domains.isEmpty {
                scheduledWriters.remove(instanceId)
                persistenceErrors.remove(instanceId)
                lock.unlock()
                return
            }
            lock.unlock()

            var persisted = Set<Dirty>()
            if domains.contains(.ring), let ring, persistRing(ring, instanceId: instanceId) { persisted.insert(.ring) }
            if domains.contains(.main), let main, persistMain(main, instanceId: instanceId) { persisted.insert(.main) }
            if domains.contains(.cursor), let cursor, setDefault(cursor, key: cursorPrefix + instanceId) { persisted.insert(.cursor) }
            if domains.contains(.enabled), let enabled, setDefault(enabled, key: enabledPrefix + instanceId) { persisted.insert(.enabled) }
            if domains.contains(.strategy), let strategy, setDefault(strategy.rawValue, key: strategyPrefix + instanceId) { persisted.insert(.strategy) }

            lock.lock()
            for domain in persisted where dirtyVersions[instanceId]?[domain] == versions[domain] {
                dirty[instanceId]?.remove(domain)
                dirtyVersions[instanceId]?.removeValue(forKey: domain)
            }
            let failed = !(dirty[instanceId] ?? []).subtracting(persisted).isEmpty
            if failed {
                persistenceErrors.insert(instanceId)
                scheduledWriters.remove(instanceId)
                lock.unlock()
                notifyChange(instanceId)
                let queue = writers[instanceId]
                queue?.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                    self?.schedulePersistence(for: instanceId)
                }
                return
            }
            lock.unlock()
            // A newer mutation bumps its version while storage was writing;
            // its dirty bit remains and the loop takes a fresh snapshot.
        }
    }

    private func setDefault(_ value: Any, key: String) -> Bool {
        UserDefaults.standard.set(value, forKey: key)
        return UserDefaults.standard.synchronize()
    }

    // MARK: - Keychain

    private func service(for instanceId: String) -> String {
        "\(servicePrefix).\(instanceId)"
    }

    private func readBlob(for instanceId: String) -> (data: Data?, readable: Bool) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service(for: instanceId),
            kSecAttrAccount as String: "keys",
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        if status == errSecItemNotFound { return (nil, true) }
        guard status == errSecSuccess, let data = out as? Data else { return (nil, false) }
        return (data, true)
    }

    private func writeBlob(_ data: Data, for instanceId: String) -> Bool {
        let svc = service(for: instanceId)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: svc,
            kSecAttrAccount as String: "keys",
        ]
        let attrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrSynchronizable as String: false,
        ]
        let update = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
        if update == errSecSuccess { return true }
        guard update == errSecItemNotFound else { return false }
        var add = query
        add.merge(attrs) { _, new in new }
        let status = SecItemAdd(add as CFDictionary, nil)
        if status == errSecSuccess { return true }
        // Another writer/process may have inserted it after the first lookup.
        if status == errSecDuplicateItem {
            return SecItemUpdate(query as CFDictionary, attrs as CFDictionary) == errSecSuccess
        }
        return false
    }

    // MARK: - Read

    private func bump(_ instanceId: String, _ domain: Dirty) {
        var versions = dirtyVersions[instanceId] ?? [:]
        versions[domain, default: 0] &+= 1
        dirtyVersions[instanceId] = versions
        dirty[instanceId, default: []].insert(domain)
    }

    private func markLoaded(_ instanceId: String) {
        lock.lock(); loaded.insert(instanceId); lock.unlock()
    }

    func persistenceFailed(for instanceId: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return persistenceErrors.contains(instanceId)
    }

    private func persistRing(_ keys: [ProviderAPIKey], instanceId: String) -> Bool {
        guard let data = try? JSONEncoder().encode(keys) else { return false }
        return writeBlob(data, for: instanceId)
    }

    private func persistMain(_ state: MainState, instanceId: String) -> Bool {
        guard let data = try? JSONEncoder().encode(state) else { return false }
        UserDefaults.standard.set(data, forKey: "provider.multikey.mainState." + instanceId)
        return UserDefaults.standard.synchronize()
    }

    func keys(for instanceId: String) -> [ProviderAPIKey] {
        lock.lock()
        let cached = keySnapshots[instanceId]
        lock.unlock()
        if let cached { return cached }
        // Never touch Keychain from SwiftUI. An unloaded UI snapshot is unknown,
        // not an empty key ring; the management screen waits for keysReady.
        if Thread.isMainThread { warm(instanceId); return [] }
        // A cold load reads Keychain without waiting for the persistence writer.
        // Any concurrent edit publishes its new snapshot first; the publish check
        // below therefore wins over this potentially stale read.
        let blob = readBlob(for: instanceId)
        guard blob.readable else { return [] }
        let list: [ProviderAPIKey]
        if let data = blob.data {
            guard let decoded = try? JSONDecoder().decode([ProviderAPIKey].self, from: data) else { return [] }
            list = decoded
        } else { list = [] }
        lock.lock()
        // The loader must not publish a stale storage read over a mutation that
        // arrived during Keychain XPC. Treat a transient read failure separately
        // from the legitimate (successfully read) empty ring.
        let result = keySnapshots[instanceId] ?? list
        if keySnapshots[instanceId] == nil {
            keySnapshots[instanceId] = result
            loaded.insert(instanceId)
        }
        lock.unlock()
        notifyChange(instanceId)
        return result
    }

    func keysReady(for instanceId: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return keySnapshots[instanceId] != nil
    }

    private func warm(_ instanceId: String) {
        lock.lock()
        guard loading.insert(instanceId).inserted else { lock.unlock(); return }
        lock.unlock()
        DispatchQueue.global(qos: .utility).async { [self] in
            _ = keys(for: instanceId)
            _ = storedEnabled(for: instanceId)
            _ = strategy(for: instanceId)
            lock.lock(); loading.remove(instanceId); lock.unlock()
            notifyChange(instanceId)
        }
    }

    func keysAsync(for instanceId: String) async -> [ProviderAPIKey] {
        await Task.detached(priority: .userInitiated) {
            _ = self.storedEnabled(for: instanceId)
            _ = self.strategy(for: instanceId)
            return self.keys(for: instanceId)
        }.value
    }
    func isActiveAsync(for instanceId: String) async -> Bool {
        await Task.detached(priority: .userInitiated) { self.isActive(for: instanceId) }.value
    }
    func primaryKeyAsync(for instanceId: String) async -> String? {
        await Task.detached(priority: .userInitiated) {
            ProviderKeychainHelper.loadAPIKey(instanceId: instanceId)
        }.value
    }
    // Identity of credentials that may own an in-flight request, not a new
    // selection. Keep the main key even with a non-empty/fully parked ring:
    // lease(for:) can legitimately select or fall back to it in those cases.
    // Cooldown is selection policy; it must not invalidate another request
    // already using the same credential. Explicit disable/removal still does.
    private func currentCredentialKeys(for instanceId: String) -> Set<String> {
        let main = ProviderKeychainHelper.loadAPIKey(instanceId: instanceId)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var result = Set<String>()
        if !main.isEmpty { result.insert(main) }
        guard storedEnabled(for: instanceId) else { return result }
        let ring = keys(for: instanceId)
        for entry in ring where entry.isEnabled && entry.status != .disabled {
            let key = entry.key.trimmingCharacters(in: .whitespacesAndNewlines)
            if !key.isEmpty { result.insert(key) }
        }
        return result
    }

    struct CredentialSnapshot: Sendable {
        let instanceId: String
        let keys: Set<String>
        fileprivate let revision: UUID
    }

    // Pure credential membership only; caller may hold the memory lock.
    // Names, order, duplicates, counters and temporary parking are not revocation.
    private func credentialMembers(_ keys: [ProviderAPIKey]) -> Set<String> {
        Set(keys.filter { $0.isEnabled && $0.status != .disabled }
            .map { $0.key.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty })
    }

    private func credentialRevision(for instanceId: String) -> UUID {
        lock.lock(); defer { lock.unlock() }
        if let revision = credentialRevisions[instanceId] { return revision }
        let revision = UUID(); credentialRevisions[instanceId] = revision
        return revision
    }

    func isCurrentCredentialSnapshot(_ snapshot: CredentialSnapshot, for instanceId: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return snapshot.instanceId == instanceId && credentialRevisions[instanceId] == snapshot.revision
    }

    private func currentCredentialSnapshot(for instanceId: String) -> CredentialSnapshot? {
        refreshPrimaryStamp(for: instanceId)
        let revision = credentialRevision(for: instanceId)
        let keys = currentCredentialKeys(for: instanceId)
        // An external edit may have arrived during the membership read.
        refreshPrimaryStamp(for: instanceId)
        let snapshot = CredentialSnapshot(instanceId: instanceId, keys: keys, revision: revision)
        // A change during the storage read invalidates even A -> B -> A.
        return isCurrentCredentialSnapshot(snapshot, for: instanceId) ? snapshot : nil
    }

    func currentCredentialSnapshotAsync(for instanceId: String) async -> CredentialSnapshot? {
        guard !Task.isCancelled else { return nil }
        let snapshot = await Task.detached(priority: .userInitiated) {
            self.currentCredentialSnapshot(for: instanceId)
        }.value
        guard !Task.isCancelled else { return nil }
        // The consumer must synchronously recheck after its await too: an edit
        // can land between this return and resuming the MainActor caller.
        return snapshot
    }

    func effectiveKeyAsync(for instanceId: String) async -> String? {
        await Task.detached(priority: .userInitiated) { self.effectiveKey(for: instanceId) }.value
    }
    func leaseAsync(for instanceId: String, excluding: Set<String> = []) async -> ProviderKeyLease? {
        await Task.detached(priority: .userInitiated) { self.lease(for: instanceId, excluding: excluding) }.value
    }

    /// Reuse a transport-failed credential without advancing the cursor.
    /// Revalidate current selection off-main: deleted/replaced/disabled keys
    /// never survive into another attempt just because a wrapper retained it.
    func validatedRetryLeaseAsync(_ lease: ProviderKeyLease, for instanceId: String) async -> ProviderKeyLease? {
        await Task.detached(priority: .utility) { [self] in
            let main = ProviderKeychainHelper.loadAPIKey(instanceId: instanceId)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if lease.id == "main" {
                guard !main.isEmpty, main == lease.key else { return nil }
                if storedEnabled(for: instanceId),
                   mainState(main, instanceId: instanceId).unavailableUntil.map({ $0 > Date() }) == true { return nil }
                return ProviderKeyLease(id: lease.id, key: main, startedAt: Date())
            }
            guard storedEnabled(for: instanceId),
                  let entry = keys(for: instanceId).first(where: { $0.id == lease.id }),
                  entry.key.trimmingCharacters(in: .whitespacesAndNewlines) == lease.key,
                  entry.isSelectable(recoveryInterval: Self.recoveryInterval) else { return nil }
            return ProviderKeyLease(id: lease.id, key: lease.key, startedAt: Date())
        }.value
    }

    private func storedEnabled(for instanceId: String) -> Bool {
        lock.lock(); let cached = enabledSnapshots[instanceId]; lock.unlock()
        if let cached { return cached }
        if Thread.isMainThread { warm(instanceId); return false }
        let stored = UserDefaults.standard.bool(forKey: enabledPrefix + instanceId)
        lock.lock()
        let result = enabledSnapshots[instanceId] ?? stored
        enabledSnapshots[instanceId] = result
        lock.unlock()
        return result
    }

    /// The persisted switch, and only that. Cheap enough for a view body; it
    /// must never read the Keychain there.
    func isEnabled(for instanceId: String) -> Bool {
        storedEnabled(for: instanceId)
    }

    /// Rotation really takes over only when the switch is on AND the ring has
    /// a key. [T-multikey-empty-ring] A latched-on switch with an empty ring
    /// used to keep wrapping requests: one failure parked the single saved
    /// credential, and every message until the cooldown then reported "no
    /// usable Key" although the user had merely deleted their extra keys.
    /// Request paths call this; view bodies use `isEnabled` or cached state.
    func isActive(for instanceId: String) -> Bool {
        guard storedEnabled(for: instanceId) else { return false }
        return !keys(for: instanceId).isEmpty
    }

    func strategy(for instanceId: String) -> MultiKeyStrategy {
        lock.lock(); let cached = strategySnapshots[instanceId]; lock.unlock()
        if let cached { return cached }
        if Thread.isMainThread { warm(instanceId); return .roundRobin }
        let stored = UserDefaults.standard.string(forKey: strategyPrefix + instanceId)
            .flatMap(MultiKeyStrategy.init(rawValue:)) ?? .roundRobin
        lock.lock()
        let result = strategySnapshots[instanceId] ?? stored
        strategySnapshots[instanceId] = result
        lock.unlock()
        return result
    }

    /// Counts shown on the management screen.
    func summary(for instanceId: String) -> (total: Int, ok: Int, bad: Int) {
        let list = keys(for: instanceId)
        let ok = list.filter { $0.isSelectable(recoveryInterval: Self.recoveryInterval) }.count
        return (list.count, ok, list.count - ok)
    }

    // MARK: - Write

    func save(_ keys: [ProviderAPIKey], for instanceId: String) {
        lock.lock()
        if keySnapshots[instanceId].map({ credentialMembers($0) != credentialMembers(keys) }) ?? true {
            credentialRevisions[instanceId] = UUID()
        }
        keySnapshots[instanceId] = keys
        bump(instanceId, .ring)
        lock.unlock()
        schedulePersistence(for: instanceId)
        notifyChange(instanceId)
    }

    func setEnabled(_ on: Bool, for instanceId: String) {
        lock.lock()
        if enabledSnapshots[instanceId] != on {
            credentialRevisions[instanceId] = UUID()
        }
        enabledSnapshots[instanceId] = on
        bump(instanceId, .enabled)
        lock.unlock()
        schedulePersistence(for: instanceId)
        notifyChange(instanceId)
    }

    func setStrategy(_ s: MultiKeyStrategy, for instanceId: String) {
        lock.lock()
        strategySnapshots[instanceId] = s
        bump(instanceId, .strategy)
        lock.unlock()
        schedulePersistence(for: instanceId)
        notifyChange(instanceId)
    }

    // In-memory read/modify/write is atomic across CRUD and request outcomes.
    // Callers must have loaded the ring (management UI disables edits until it
    // is ready); an unavailable Keychain is NOT an empty ring to overwrite.
    private func mutateKeys(for instanceId: String, quotaCredentialsUnchanged: Bool = false,
                            _ change: (inout [ProviderAPIKey]) -> Void) {
        if !keysReady(for: instanceId) { _ = keys(for: instanceId) }
        lock.lock()
        guard var list = keySnapshots[instanceId] else { lock.unlock(); return }
        let members = credentialMembers(list)
        change(&list) // pure field edits only; never I/O or a manager callback
        if credentialMembers(list) != members {
            credentialRevisions[instanceId] = UUID()
        }
        keySnapshots[instanceId] = list
        bump(instanceId, .ring)
        lock.unlock()
        schedulePersistence(for: instanceId)
        notifyChange(instanceId, quotaCredentialsUnchanged: quotaCredentialsUnchanged)
    }

    func add(_ key: String, name: String? = nil, for instanceId: String) -> ProviderAPIKey {
        let fresh = ProviderAPIKey(key: key.trimmingCharacters(in: .whitespacesAndNewlines), name: name)
        mutateKeys(for: instanceId) { list in
            guard !list.contains(where: { $0.key.trimmingCharacters(in: .whitespacesAndNewlines) == fresh.key }) else { return }
            list.append(fresh)
        }
        return fresh
    }

    func remove(keyId: String, for instanceId: String) {
        mutateKeys(for: instanceId) { $0.removeAll { $0.id == keyId } }
    }

    func update(keyId: String, for instanceId: String, _ mutate: (inout ProviderAPIKey) -> Void) {
        mutateKeys(for: instanceId) { list in
            guard let idx = list.firstIndex(where: { $0.id == keyId }) else { return }
            mutate(&list[idx])
            list[idx].updatedAt = Date()
        }
    }

    /// Manual retry: clear the parked state without touching the counters.
    func reactivate(keyId: String, for instanceId: String) {
        update(keyId: keyId, for: instanceId) { k in
            k.status = .active
            k.consecutiveFailures = 0
            k.lastError = nil
            k.unavailableUntil = nil
        }
    }

    // MARK: - Request-scoped leases

    private struct MainState: Codable {
        let fingerprint: String
        var successCount = 0
        var failureCount = 0
        var consecutiveFailures = 0
        var unavailableUntil: Date?
        var lastFailureAt: Date?
    }

    private func fingerprint(_ key: String) -> String {
        SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func mainState(_ key: String, instanceId: String) -> MainState {
        let fp = fingerprint(key)
        lock.lock(); let cached = mainSnapshots[instanceId]; lock.unlock()
        if let cached, cached.fingerprint == fp { return cached }
        var stored = MainState(fingerprint: fp)
        if let data = UserDefaults.standard.data(forKey: "provider.multikey.mainState." + instanceId),
           let state = try? JSONDecoder().decode(MainState.self, from: data), state.fingerprint == fp {
            stored = state
        }
        lock.lock()
        let result = mainSnapshots[instanceId].flatMap { $0.fingerprint == fp ? $0 : nil } ?? stored
        mainSnapshots[instanceId] = result
        lock.unlock()
        return result
    }

    private func saveMainState(_ state: MainState, instanceId: String) {
        // Only a one-way fingerprint and counters. Credentials stay in Keychain.
        guard let data = try? JSONEncoder().encode(state) else { return }
        UserDefaults.standard.set(data, forKey: "provider.multikey.mainState." + instanceId)
    }

    private func unlockedKeys(_ instanceId: String) -> [ProviderAPIKey] {
        keys(for: instanceId)
    }

    /// The only round-robin reservation. Cursor read/advance is atomic in
    /// memory; the coalescing writer persists later without holding this mutex.
    private func reserveCursor(for instanceId: String, count: Int) -> Int {
        lock.lock(); let cached = cursorSnapshots[instanceId]; lock.unlock()
        let initial = cached ?? max(0, UserDefaults.standard.integer(forKey: cursorPrefix + instanceId))
        lock.lock()
        let cursor = cursorSnapshots[instanceId] ?? initial
        cursorSnapshots[instanceId] = cursor == Int.max ? 0 : cursor + 1
        bump(instanceId, .cursor)
        lock.unlock()
        schedulePersistence(for: instanceId)
        return cursor % max(1, count)
    }

    private func unlockedSave(_ list: [ProviderAPIKey], instanceId: String) {
        guard let data = try? JSONEncoder().encode(list) else { return }
        writeBlob(data, for: instanceId)
    }

    /// One atomic pick. The switch is the gate: OFF (or an empty ring) means the
    /// normal single main key; ON means main + added rotation keys all go
    /// through the selected strategy. The main key is also the last-resort
    /// fallback when every pooled key is parked.
    func lease(for instanceId: String, excluding: Set<String> = []) -> ProviderKeyLease? {
        // Synchronous compatibility entry is for utility/request workers only.
        // An accidental UI caller must not perform Keychain XPC on main.
        guard !Thread.isMainThread else { warm(instanceId); return nil }
        let main = ProviderKeychainHelper.loadAPIKey(instanceId: instanceId)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // Immutable ring snapshot. No reader/selection mutex spans storage I/O.
        let ring = unlockedKeys(instanceId)
        guard storedEnabled(for: instanceId), !ring.isEmpty else {
            return main.isEmpty || excluding.contains("main") ? nil : ProviderKeyLease(id: "main", key: main)
        }
        let now = Date()
        var pool: [(lease: ProviderKeyLease, uses: Int)] = []
        var seen = Set<String>()
        // [T-multikey-all-keys] When the switch is ON, every key in the pool
        // follows the selected strategy — the saved credential (主 Key) and
        // the added rotation keys alike. Switch OFF (or an empty ring) is the
        // normal single-key path and never reaches this block. The main key is
        // also the last-resort fallback when every pooled key is parked.
        if !main.isEmpty {
            seen.insert(main)
            let state = mainState(main, instanceId: instanceId)
            if !excluding.contains("main"), state.unavailableUntil.map({ $0 <= now }) ?? true {
                pool.append((ProviderKeyLease(id: "main", key: main), state.successCount + state.failureCount))
            }
        }
        for entry in ring {
            let key = entry.key.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty, seen.insert(key).inserted else { continue }
            guard !excluding.contains(entry.id), entry.isSelectable(recoveryInterval: Self.recoveryInterval, now: now) else { continue }
            pool.append((ProviderKeyLease(id: entry.id, key: key), entry.successCount + entry.failureCount))
        }
        guard !pool.isEmpty else {
            // [T-multikey-last-resort] Every ring key is parked or disabled.
            // The saved credential may still be the only funded key (the
            // reported 晨光 case: two empty ring keys plus one working main).
            // Reporting "no usable Key" without trying it made a good key look
            // broken for the whole cooldown. Try main once; a real provider
            // error is more useful than the synthetic one, and `excluding`
            // still prevents a same-request retry loop.
            guard !main.isEmpty, !excluding.contains("main") else { return nil }
            return ProviderKeyLease(id: "main", key: main)
        }
        switch strategy(for: instanceId) {
        case .priority:
            // The user's "first key" is the main credential, then the ring
            // keys in list order. Do not rotate on success; only a parked,
            // disabled or failed key is skipped.
            return pool[0].lease
        case .random: return pool.randomElement()?.lease
        case .leastUsed: return pool.min { $0.uses < $1.uses }?.lease
        case .roundRobin:
            let index = reserveCursor(for: instanceId, count: pool.count)
            return pool[index].lease
        }
    }

    private func increment(_ count: Int) -> Int { count < Int.max ? max(0, count) + 1 : Int.max }

    func recordSuccess(lease: ProviderKeyLease, for instanceId: String, succeededAt: Date, requestEpoch: UUID, credentialIdentity: String) {
        if Thread.isMainThread {
            DispatchQueue.global(qos: .utility).async { self.recordSuccess(lease: lease, for: instanceId, succeededAt: succeededAt, requestEpoch: requestEpoch, credentialIdentity: credentialIdentity) }
            return
        }
        if lease.id == "main" {
            guard ProviderKeychainHelper.loadAPIKey(instanceId: instanceId)?.trimmingCharacters(in: .whitespacesAndNewlines) == lease.key else { return }
            let seeded = mainState(lease.key, instanceId: instanceId) // storage outside lock
            lock.lock()
            guard var state = mainSnapshots[instanceId], state.fingerprint == seeded.fingerprint else { lock.unlock(); return }
            state.successCount = increment(state.successCount)
            if state.lastFailureAt.map({ $0 <= lease.startedAt }) ?? true {
                state.consecutiveFailures = 0; state.unavailableUntil = nil
            }
            mainSnapshots[instanceId] = state
            bump(instanceId, .main)
            lock.unlock()
            schedulePersistence(for: instanceId)
        } else {
            mutateKeys(for: instanceId, quotaCredentialsUnchanged: true) { list in
                guard let index = list.firstIndex(where: { $0.id == lease.id && $0.key.trimmingCharacters(in: .whitespacesAndNewlines) == lease.key }) else { return }
                list[index].successCount = increment(list[index].successCount)
                list[index].lastUsed = max(list[index].lastUsed ?? succeededAt, succeededAt)
                // A success older than a newer failure/manual edit cannot
                // reactivate or overwrite a parked/replaced key.
                if list[index].updatedAt <= lease.startedAt {
                    list[index].consecutiveFailures = 0; list[index].lastError = nil
                    list[index].unavailableUntil = nil
                    if list[index].isEnabled && list[index].status != .disabled { list[index].status = .active }
                }
            }
        }
        notifyQuotaSuccess(lease: lease, for: instanceId, succeededAt: succeededAt, requestEpoch: requestEpoch, credentialIdentity: credentialIdentity)
    }

    func recordFailure(lease: ProviderKeyLease, kind: MultiKeyFailureKind, for instanceId: String) {
        // Network failures do not rotate/park, but still need lastError and
        // counters in the Key UI. A 413 is about the request, not the key, and
        // is deliberately not recorded.
        // Network failure is diagnostic-only: do not increment a credential's
        // failure/cooldown counters or rotate it. The retry wrapper owns the
        // same-lease retry after a path change.
        guard kind != .network, kind.mayTryAnotherKey else { return }
        // [T-multikey-log] Key rotation/parking was silent, so "some Key stopped
        // working" and "every request rotated" left nothing to read afterwards.
        Self.logger.info("key failure instance=\(CompactLifecycleTrace.fingerprint(instanceId)) slot=\(ProviderLeaseTrace.tag(instanceId, lease)) kind=\(kind) cooldown=\(kind == .credential || kind == .quota ? "5m" : "-")")
        if Thread.isMainThread {
            DispatchQueue.global(qos: .utility).async { self.recordFailure(lease: lease, kind: kind, for: instanceId) }
            return
        }
        let now = Date()
        let summary = kind.summary // localization may read preferences; outside lock
        func cooldown(_ failures: Int) -> TimeInterval? {
            switch kind {
            case .credential, .quota: return Self.recoveryInterval
            case .forbidden, .clientAdmissionDenied: return nil
            // Nothing about the key is wrong, so do not park or cool it down.
            case .identityRejected: return nil
            case .rateLimit: return 60
            case .transient: return failures >= Self.maxConsecutiveFailures ? 30 : nil
            case .gatewayTimeout: return failures >= Self.maxConsecutiveFailures ? 30 : nil
            case .network, .requestTooLarge, .other: return nil
            }
        }
        if lease.id == "main" {
            guard ProviderKeychainHelper.loadAPIKey(instanceId: instanceId)?.trimmingCharacters(in: .whitespacesAndNewlines) == lease.key else { return }
            let seeded = mainState(lease.key, instanceId: instanceId)
            lock.lock()
            guard var state = mainSnapshots[instanceId], state.fingerprint == seeded.fingerprint else { lock.unlock(); return }
            state.failureCount = increment(state.failureCount)
            state.consecutiveFailures = increment(state.consecutiveFailures)
            state.lastFailureAt = now
            if let seconds = cooldown(state.consecutiveFailures) { state.unavailableUntil = now.addingTimeInterval(seconds) }
            mainSnapshots[instanceId] = state
            bump(instanceId, .main)
            lock.unlock()
            schedulePersistence(for: instanceId)
        } else {
            mutateKeys(for: instanceId) { list in
                guard let index = list.firstIndex(where: { $0.id == lease.id && $0.key.trimmingCharacters(in: .whitespacesAndNewlines) == lease.key }) else { return }
                list[index].failureCount = increment(list[index].failureCount)
                list[index].consecutiveFailures = increment(list[index].consecutiveFailures)
                list[index].lastUsed = max(list[index].lastUsed ?? now, now)
                list[index].updatedAt = now; list[index].lastError = summary
                if let seconds = cooldown(list[index].consecutiveFailures) {
                    list[index].unavailableUntil = now.addingTimeInterval(seconds)
                    if list[index].isEnabled && list[index].status != .disabled { list[index].status = .error }
                }
            }
        }
    }

    // MARK: - Selection

    /// [T-multikey] The key this request should actually use.
    ///
    /// Multi-key ON and a key is selectable → that key.
    /// Multi-key ON but every key is parked/disabled → fall back to the single
    ///   saved key (it may still work; failing silently with no key at all
    ///   would be worse than trying).
    /// Multi-key OFF → the single saved key, exactly as before.
    func effectiveKey(for instanceId: String) -> String? {
        lease(for: instanceId)?.key
    }


    /// Returns the key this request should use, or nil when the multi-key ring
    /// is off / empty — callers then fall back to the single saved key.
    ///
    /// Selection never mutates counters; `recordSuccess` / `recordFailure` do
    /// that once the request resolves. A nil return with a non-empty ring means
    /// every key is parked or disabled, and the caller should surface that
    /// rather than silently using a dead key.
    func nextKey(for instanceId: String) -> ProviderAPIKey? {
        guard isEnabled(for: instanceId) else { return nil }
        let list = keys(for: instanceId)
        guard !list.isEmpty else { return nil }

        let usable = list.filter { $0.isSelectable(recoveryInterval: Self.recoveryInterval) }
        guard !usable.isEmpty else { return nil }

        let chosen: ProviderAPIKey
        switch strategy(for: instanceId) {
        case .roundRobin:
            let idx = reserveCursor(for: instanceId, count: usable.count)
            chosen = usable[idx]
        case .priority:
            chosen = usable.first!
        case .random:
            chosen = usable.randomElement()!
        case .leastUsed:
            chosen = usable.min { a, b in
                (a.successCount + a.failureCount) < (b.successCount + b.failureCount)
            }!
        }
        return chosen
    }

    // MARK: - Outcome

    func recordSuccess(keyId: String, for instanceId: String) {
        update(keyId: keyId, for: instanceId) { k in
            k.successCount += 1
            k.consecutiveFailures = 0
            k.status = .active
            k.lastError = nil
            k.lastUsed = Date()
        }
    }

    /// Marks a failure. After `maxConsecutiveFailures` in a row the key is
    /// parked (`.error`) and skipped until the cooldown expires.
    func recordFailure(keyId: String, error: String, for instanceId: String) {
        update(keyId: keyId, for: instanceId) { k in
            k.failureCount += 1
            k.consecutiveFailures += 1
            k.lastError = error
            k.lastUsed = Date()
            if k.consecutiveFailures >= Self.maxConsecutiveFailures {
                k.status = .error
            }
        }
    }

    // MARK: - Backup snapshot / restore

    /// Complete secondary-key payload for one provider. `keys` deliberately
    /// retains every stored field (identity, key, label, enable/status, counters,
    /// dates and order), not just the credentials. Encoded as a whole by the
    /// backup package; no raw key is ever placed in UserDefaults.
    struct BackupSnapshot: Codable, Sendable {
        var keys: [ProviderAPIKey]
        var enabled: Bool
        var strategy: MultiKeyStrategy

        init(keys: [ProviderAPIKey], enabled: Bool, strategy: MultiKeyStrategy) {
            self.keys = keys
            self.enabled = enabled
            self.strategy = strategy
        }
    }

    enum BackupRestoreStatus: String, Codable, Sendable {
        /// At least one key or preference was written and read back.
        case restored
        /// The incoming snapshot changed nothing; existing storage is kept.
        case unchanged
        /// The incoming snapshot was invalid/ambiguous; nothing was written.
        case rejected
        /// Storage read, write or verification failed; no fake rollback.
        case failed
        /// Task was cancelled before commit; nothing was written.
        case cancelled
    }

    struct BackupRestoreResult: Sendable, Equatable {
        let status: BackupRestoreStatus
        /// Backup keys added/replaced and verified in storage.
        let restored: Int
        /// Existing local entries preserved, plus equal-value duplicates folded.
        let kept: Int
        /// Backup keys rejected or not verified (zero for a prefs-only failure).
        let failed: Int

        init(status: BackupRestoreStatus, restored: Int, kept: Int, failed: Int) {
            self.status = status
            self.restored = restored
            self.kept = kept
            self.failed = failed
        }
    }

    private struct ObservedBackupMemory: Sendable {
        let keys: [ProviderAPIKey]?
        let enabled: Bool?
        let strategy: MultiKeyStrategy?
    }

    private func observeBackupMemory(for instanceId: String) -> ObservedBackupMemory {
        lock.lock(); defer { lock.unlock() }
        return ObservedBackupMemory(keys: keySnapshots[instanceId],
            enabled: enabledSnapshots[instanceId], strategy: strategySnapshots[instanceId])
    }

    /// Strict export. Never uses the main-thread unknown `[]` from keys(for:).
    /// Storage is read under storageLock on a detached utility task; a pending
    /// in-memory edit wins over the older blob only after that blob was read and
    /// decoded successfully. Cancellation and storage faults throw explicitly.
    func backupSnapshot(for instanceId: String) async throws -> BackupSnapshot {
        if Task.isCancelled { throw ProviderMultiKeyBackupError.cancelled }
        let task = Task.detached(priority: .utility) { [self] in
            try self.backupSnapshotSync(for: instanceId)
        }
        return try await withTaskCancellationHandler(operation: {
            try await task.value
        }, onCancel: {
            task.cancel()
        })
    }

    private func backupSnapshotSync(for instanceId: String) throws -> BackupSnapshot {
        if Task.isCancelled { throw ProviderMultiKeyBackupError.cancelled }
        storageLock.lock()
        defer { storageLock.unlock() }
        if Task.isCancelled { throw ProviderMultiKeyBackupError.cancelled }

        // Strict read even when a cache exists: unreadable/corrupt storage must
        // abort export rather than silently export an empty/secondary value.
        let blob = readBlob(for: instanceId)
        guard blob.readable else { throw ProviderMultiKeyBackupError.keychainUnreadable }
        let storedKeys: [ProviderAPIKey]
        if let data = blob.data {
            do {
                storedKeys = try JSONDecoder().decode([ProviderAPIKey].self, from: data)
            } catch {
                throw ProviderMultiKeyBackupError.keychainCorrupted
            }
        } else {
            storedKeys = []
        }

        lock.lock()
        let cachedKeys = keySnapshots[instanceId]
        let cachedEnabled = enabledSnapshots[instanceId]
        let cachedStrategy = strategySnapshots[instanceId]
        lock.unlock()

        // If the ring is loaded, memory is the newest complete snapshot (it also
        // carries edits not flushed yet); otherwise use the strictly decoded blob.
        let keys = cachedKeys ?? storedKeys
        let enabled = cachedEnabled ?? UserDefaults.standard.bool(forKey: enabledPrefix + instanceId)
        let strategy = cachedStrategy
            ?? UserDefaults.standard.string(forKey: strategyPrefix + instanceId)
                .flatMap(MultiKeyStrategy.init(rawValue:)) ?? .roundRobin
        if Task.isCancelled { throw ProviderMultiKeyBackupError.cancelled }
        return BackupSnapshot(keys: keys, enabled: enabled, strategy: strategy)
    }

    /// Restore one provider's secondary keys/switch/strategy.
    ///
    /// Runs entirely on a detached utility task and serializes storage through
    /// the existing storageLock + versioned writer. The memory lock never spans
    /// Keychain/UserDefaults/JSON work. All key I/O is read back and decoded
    /// before any key is reported restored. Cancellation before commit writes
    /// nothing; once memory is committed the write/read-back finishes (no fake
    /// rollback). Invalid/ambiguous input is rejected before any write.
    func restoreBackupSnapshot(_ snapshot: BackupSnapshot, for instanceId: String) async throws -> BackupRestoreResult {
        let starting = observeBackupMemory(for: instanceId)
        if Task.isCancelled {
            return BackupRestoreResult(status: .cancelled, restored: 0, kept: starting.keys?.count ?? 0, failed: 0)
        }
        let task = Task.detached(priority: .utility) { [self] in
            self.restoreBackupSnapshotSync(snapshot, for: instanceId, starting: starting)
        }
        return await withTaskCancellationHandler(operation: {
            await task.value
        }, onCancel: {
            task.cancel()
        })
    }

    private func restoreBackupSnapshotSync(_ snapshot: BackupSnapshot, for instanceId: String,
                                           starting: ObservedBackupMemory) -> BackupRestoreResult {
        if Task.isCancelled {
            return BackupRestoreResult(status: .cancelled, restored: 0, kept: starting.keys?.count ?? 0, failed: 0)
        }
        storageLock.lock()
        defer { storageLock.unlock() }
        if Task.isCancelled {
            return BackupRestoreResult(status: .cancelled, restored: 0, kept: starting.keys?.count ?? 0, failed: 0)
        }

        lock.lock()
        let cachedKeys = keySnapshots[instanceId]
        let cachedEnabled = enabledSnapshots[instanceId]
        let cachedStrategy = strategySnapshots[instanceId]
        lock.unlock()

        // Strict local read. Missing is a legitimate empty ring; unreadable or
        // corrupt storage is never treated as empty and never overwritten.
        let blob = readBlob(for: instanceId)
        let localKnown = cachedKeys?.count ?? (blob.readable ? nil : 0)
        guard blob.readable else {
            return BackupRestoreResult(status: .failed, restored: 0, kept: cachedKeys?.count ?? 0,
                                       failed: snapshot.keys.count)
        }
        let diskKeys: [ProviderAPIKey]
        if let data = blob.data {
            do {
                diskKeys = try JSONDecoder().decode([ProviderAPIKey].self, from: data)
            } catch {
                return BackupRestoreResult(status: .failed, restored: 0, kept: cachedKeys?.count ?? 0,
                                           failed: snapshot.keys.count)
            }
        } else {
            diskKeys = []
        }
        if Task.isCancelled {
            return BackupRestoreResult(status: .cancelled, restored: 0, kept: cachedKeys?.count ?? localKnown ?? 0, failed: 0)
        }
        guard Self.validBackupKeys(snapshot.keys), Self.validBackupKeys(cachedKeys ?? diskKeys) else {
            return BackupRestoreResult(status: .rejected, restored: 0,
                                       kept: (cachedKeys ?? diskKeys).count, failed: snapshot.keys.count)
        }

        let hasEnabledPref = UserDefaults.standard.object(forKey: enabledPrefix + instanceId) != nil
        let hasStrategyPref = UserDefaults.standard.object(forKey: strategyPrefix + instanceId) != nil
        let storedEnabledValue = UserDefaults.standard.bool(forKey: enabledPrefix + instanceId)
        let storedStrategyRaw = UserDefaults.standard.string(forKey: strategyPrefix + instanceId)
        let storedStrategyValue = storedStrategyRaw.flatMap(MultiKeyStrategy.init(rawValue:))

        var baselineKeys = cachedKeys ?? diskKeys
        var baselineEnabled = cachedEnabled ?? storedEnabledValue
        var baselineStrategy = cachedStrategy ?? storedStrategyValue ?? .roundRobin
        var baselineCachedKeys = cachedKeys
        var baselineCachedEnabled = cachedEnabled
        var baselineCachedStrategy = cachedStrategy
        let hasExistingLocalState = !baselineKeys.isEmpty || hasEnabledPref || hasStrategyPref
        var preferLocal = false

        // Detect an edit/publish that happened between method entry and the
        // strict storage read. Identity changes and switches win over backup.
        if let startKeys = starting.keys {
            if !Self.sameBackupLocalIdentity(baselineKeys, startKeys) { preferLocal = true }
        } else if let cachedKeys, !Self.sameBackupLocalIdentity(cachedKeys, diskKeys) {
            preferLocal = true
        }
        if let startEnabled = starting.enabled {
            if let cachedEnabled, cachedEnabled != startEnabled { preferLocal = true }
        } else if let cachedEnabled, cachedEnabled != storedEnabledValue {
            preferLocal = true
        }
        if let startStrategy = starting.strategy {
            if let cachedStrategy, cachedStrategy != startStrategy { preferLocal = true }
        } else if let cachedStrategy, cachedStrategy != (storedStrategyValue ?? .roundRobin) {
            preferLocal = true
        }

        var attempts = 0
        while attempts < 16 {
            attempts += 1
            lock.lock()
            let nowCachedKeys = keySnapshots[instanceId]
            let nowCachedEnabled = enabledSnapshots[instanceId]
            let nowCachedStrategy = strategySnapshots[instanceId]
            lock.unlock()

            let nowKeys = nowCachedKeys ?? diskKeys
            let nowEnabled = nowCachedEnabled ?? baselineEnabled
            let nowStrategy = nowCachedStrategy ?? baselineStrategy
            if nowKeys != baselineKeys {
                if !Self.sameBackupLocalIdentity(nowKeys, baselineKeys) { preferLocal = true }
                baselineKeys = nowKeys
            }
            if nowEnabled != baselineEnabled {
                preferLocal = true
                baselineEnabled = nowEnabled
            }
            if nowStrategy != baselineStrategy {
                preferLocal = true
                baselineStrategy = nowStrategy
            }
            baselineCachedKeys = nowCachedKeys
            baselineCachedEnabled = nowCachedEnabled
            baselineCachedStrategy = nowCachedStrategy

            let merged = Self.mergeBackupKeys(snapshot.keys, into: baselineKeys, preferLocal: preferLocal)
            let keysChanged = merged.keys != baselineKeys
            let targetEnabled: Bool
            let targetStrategy: MultiKeyStrategy
            if preferLocal {
                // A concurrent local edit wins; only absent backup IDs are added.
                targetEnabled = baselineEnabled
                targetStrategy = baselineStrategy
            } else {
                // New target adopts backup switch/strategy. Existing target keeps
                // an explicit local disable; otherwise the backup switch applies.
                let explicitlyDisabled = hasExistingLocalState && !baselineEnabled
                targetEnabled = explicitlyDisabled ? false : snapshot.enabled
                targetStrategy = snapshot.strategy
            }
            let prefsChanged = targetEnabled != baselineEnabled || targetStrategy != baselineStrategy
            let shouldWrite = keysChanged || prefsChanged

            if !shouldWrite {
                // No persistence claim is made for unchanged. Still refresh empty
                // memory caches from the already strictly decoded/effective state.
                lock.lock()
                let stableKeys = baselineCachedKeys == nil
                    ? (keySnapshots[instanceId] == nil || keySnapshots[instanceId] == baselineKeys)
                    : keySnapshots[instanceId] == baselineCachedKeys
                let stableEnabled = baselineCachedEnabled == nil
                    ? (enabledSnapshots[instanceId] == nil || enabledSnapshots[instanceId] == baselineEnabled)
                    : enabledSnapshots[instanceId] == baselineCachedEnabled
                let stableStrategy = baselineCachedStrategy == nil
                    ? (strategySnapshots[instanceId] == nil || strategySnapshots[instanceId] == baselineStrategy)
                    : strategySnapshots[instanceId] == baselineCachedStrategy
                if stableKeys && stableEnabled && stableStrategy {
                    if keySnapshots[instanceId] == nil {
                        keySnapshots[instanceId] = baselineKeys
                        loaded.insert(instanceId)
                    }
                    if enabledSnapshots[instanceId] == nil { enabledSnapshots[instanceId] = baselineEnabled }
                    if strategySnapshots[instanceId] == nil { strategySnapshots[instanceId] = baselineStrategy }
                }
                lock.unlock()
                guard stableKeys && stableEnabled && stableStrategy else { continue }
                notifyChange(instanceId)
                return BackupRestoreResult(status: .unchanged, restored: 0, kept: merged.kept, failed: 0)
            }

            if Task.isCancelled {
                return BackupRestoreResult(status: .cancelled, restored: 0, kept: baselineKeys.count, failed: 0)
            }
            // Encode (JSON codec) outside the memory lock, before any mutation.
            guard let encoded = try? JSONEncoder().encode(merged.keys) else {
                return BackupRestoreResult(status: .failed, restored: 0, kept: merged.kept,
                                           failed: max(merged.restored, 0))
            }

            lock.lock()
            let stableKeys = baselineCachedKeys == nil
                ? (keySnapshots[instanceId] == nil || keySnapshots[instanceId] == baselineKeys)
                : keySnapshots[instanceId] == baselineCachedKeys
            let stableEnabled = baselineCachedEnabled == nil
                ? (enabledSnapshots[instanceId] == nil || enabledSnapshots[instanceId] == baselineEnabled)
                : enabledSnapshots[instanceId] == baselineCachedEnabled
            let stableStrategy = baselineCachedStrategy == nil
                ? (strategySnapshots[instanceId] == nil || strategySnapshots[instanceId] == baselineStrategy)
                : strategySnapshots[instanceId] == baselineCachedStrategy
            guard stableKeys && stableEnabled && stableStrategy else {
                lock.unlock()
                continue
            }

            // Commit to memory under the memory lock, bumping the existing dirty
            // versions so any queued writer (and any retry) captures this state.
            let oldMembers = credentialMembers(keySnapshots[instanceId] ?? baselineKeys)
            let newMembers = credentialMembers(merged.keys)
            var revisionChanged = oldMembers != newMembers
            if keysChanged {
                keySnapshots[instanceId] = merged.keys
                loaded.insert(instanceId)
                bump(instanceId, .ring)
            } else if keySnapshots[instanceId] == nil {
                keySnapshots[instanceId] = merged.keys
                loaded.insert(instanceId)
            }
            if targetEnabled != baselineEnabled {
                let oldEnabled = enabledSnapshots[instanceId] ?? baselineEnabled
                if oldEnabled != targetEnabled { revisionChanged = true }
                enabledSnapshots[instanceId] = targetEnabled
                bump(instanceId, .enabled)
            } else if enabledSnapshots[instanceId] == nil {
                enabledSnapshots[instanceId] = targetEnabled
            }
            if targetStrategy != baselineStrategy {
                strategySnapshots[instanceId] = targetStrategy
                bump(instanceId, .strategy)
            } else if strategySnapshots[instanceId] == nil {
                strategySnapshots[instanceId] = targetStrategy
            }
            if revisionChanged { credentialRevisions[instanceId] = UUID() }
            lock.unlock()

            // Storage writes are serialized by storageLock. A queued writer can
            // only run after this block and will snapshot the committed memory.
            let prefsSaved = setDefault(targetEnabled, key: enabledPrefix + instanceId)
                && setDefault(targetStrategy.rawValue, key: strategyPrefix + instanceId)
            guard prefsSaved, writeBlob(encoded, for: instanceId) else {
                schedulePersistence(for: instanceId)
                notifyChange(instanceId)
                return BackupRestoreResult(status: .failed, restored: 0, kept: merged.kept,
                                           failed: merged.restored)
            }

            // Never claim restored from the async memory save: read the blob back
            // and decode it (and verify both preferences) before reporting success.
            let check = readBlob(for: instanceId)
            var verified = false
            if check.readable, let data = check.data,
               let decoded = try? JSONDecoder().decode([ProviderAPIKey].self, from: data),
               decoded == merged.keys,
               UserDefaults.standard.bool(forKey: enabledPrefix + instanceId) == targetEnabled,
               UserDefaults.standard.string(forKey: strategyPrefix + instanceId) == targetStrategy.rawValue {
                verified = true
            }
            schedulePersistence(for: instanceId)
            notifyChange(instanceId)
            guard verified else {
                return BackupRestoreResult(status: .failed, restored: 0, kept: merged.kept,
                                           failed: merged.restored)
            }
            return BackupRestoreResult(status: .restored, restored: merged.restored,
                                       kept: merged.kept, failed: 0)
        }
        return BackupRestoreResult(status: .failed, restored: 0, kept: baselineKeys.count,
                                   failed: snapshot.keys.count)
    }

    private static func validBackupKeys(_ keys: [ProviderAPIKey]) -> Bool {
        var ids = Set<String>()
        for entry in keys {
            let id = entry.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, id == entry.id, ids.insert(id).inserted else { return false }
            guard !entry.key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        }
        return true
    }

    // Same key/id/name/enable/status/order is a local identity edit; counters,
    // timestamps and error text alone are runtime bookkeeping, not UI edits.
    private static func sameBackupLocalIdentity(_ lhs: [ProviderAPIKey], _ rhs: [ProviderAPIKey]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for index in lhs.indices {
            let a = lhs[index], b = rhs[index]
            if a.id != b.id || a.key != b.key || a.name != b.name
                || a.isEnabled != b.isEnabled || a.status != b.status { return false }
        }
        return true
    }

    /// Normal restore follows backup order and takes a same-ID backup entry when
    /// its value/counters changed; an equal value (same or another local ID) is
    /// not duplicated. Local-only entries follow in their original order.
    /// `preferLocal` is the concurrent-edit mode: current local entries/order win
    /// conflicts and backup-only keys are appended.
    private static func mergeBackupKeys(_ incoming: [ProviderAPIKey], into local: [ProviderAPIKey],
                                        preferLocal: Bool) -> (keys: [ProviderAPIKey], restored: Int, kept: Int) {
        func value(_ entry: ProviderAPIKey) -> String {
            entry.key.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func keepDisabled(_ entry: ProviderAPIKey, _ existing: ProviderAPIKey) -> ProviderAPIKey {
            var result = entry
            if !existing.isEnabled { result.isEnabled = false }
            if existing.status == .disabled { result.status = .disabled }
            return result
        }
        var result: [ProviderAPIKey] = []
        var seenValues = Set<String>(), usedIDs = Set<String>()
        let incomingIDs = Set(incoming.map(\.id))
        var restored = 0, kept = 0

        if preferLocal {
            // A concurrent edit wins. Local-only records are not counted as
            // backup keys kept; each incoming record contributes once.
            result = local
            seenValues = Set(local.map(value))
            usedIDs = Set(local.map(\.id))
            for entry in incoming {
                if seenValues.contains(value(entry)) || usedIDs.contains(entry.id) {
                    kept += 1
                } else {
                    result.append(entry)
                    seenValues.insert(value(entry))
                    usedIDs.insert(entry.id)
                    restored += 1
                }
            }
            return (result, restored, kept)
        }

        var usedLocal = Set<Int>()
        for entry in incoming {
            let v = value(entry)
            if seenValues.contains(v) { kept += 1; continue }
            var chosen = entry
            if let index = local.firstIndex(where: { $0.id == entry.id }) {
                usedLocal.insert(index)
                if value(local[index]) == v {
                    chosen = local[index]
                    kept += 1
                } else {
                    chosen = keepDisabled(entry, local[index])
                    restored += 1
                }
            } else if let index = local.firstIndex(where: {
                value($0) == v && !usedIDs.contains($0.id) && !incomingIDs.contains($0.id)
            }), !usedLocal.contains(index) {
                chosen = local[index]
                usedLocal.insert(index)
                kept += 1
            } else {
                restored += 1
            }
            // Incoming IDs are unique and an equal-value local ID is reused
            // only when it cannot collide with another incoming record.
            result.append(chosen)
            seenValues.insert(v)
            usedIDs.insert(chosen.id)
        }
        for (index, entry) in local.enumerated() where !usedLocal.contains(index) {
            guard !usedIDs.contains(entry.id), seenValues.insert(value(entry)).inserted else { continue }
            result.append(entry)
            usedIDs.insert(entry.id)
        }
        return (result, restored, kept)
    }
}


// BEGIN KEY_TRACE_439
enum ProviderLeaseTrace {
    private static let salt = UUID().uuidString
    private static let log = AppLogger(category: "KeyTrace")
    static func tag(_ instance: String, _ lease: ProviderKeyLease) -> String {
        let material = [salt, instance, lease.id, lease.key].map { "\($0.utf8.count):\($0)" }.joined()
        return CompactLifecycleTrace.fingerprint(material)
    }
    enum Phase: String { case selected, completed, cancelled, blocked, failed, unavailable }
    static func emit(_ phase: Phase, request: String, ordinal: Int, instance: String,
                     lease: ProviderKeyLease, reason: String) {
        let session = CompactLifecycleTrace.fingerprint(ProviderTurnRun.current?.sessionForTrace ?? "unknown")
        let site = CompactLifecycleTrace.fingerprint(instance)
        let slot = tag(instance, lease)
        log.info("session=\(session) provider=\(site) attempt=\(request) seq=\(ordinal) slot=\(slot) event=\(phase.rawValue) reason=\(reason)")
    }
}
// END KEY_TRACE_439
