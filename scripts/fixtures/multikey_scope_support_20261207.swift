import Foundation
import CryptoKit

// IO/config/model substitutes ONLY. The generator inserts real configure,
// validation, status, identity and lease selection without changing their bodies.
// Shadow Foundation.UserDefaults at TYPE level: production declarations remain
// byte-exact. Every call goes to a fresh suite, never .standard or app defaults.
final class UserDefaults: @unchecked Sendable {
    static let standard = UserDefaults()
    let suite = "com.openminis.multikey-scope-fixture." + UUID().uuidString
    let backing: Foundation.UserDefaults
    init() { backing = Foundation.UserDefaults(suiteName: suite)! }
    func data(forKey key: String) -> Data? { backing.data(forKey: key) }
    func integer(forKey key: String) -> Int { backing.integer(forKey: key) }
    func set(_ value: Any?, forKey key: String) { backing.set(value, forKey: key) }
}

// A blocking fake-Keychain read is the suspension seam, not a replacement for
// any validation closure. The production Task.detached is still exercised.
final class ScopeReadGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var arrived = false
    private var released = false
    func hold() {
        condition.lock(); arrived = true; condition.broadcast()
        while !released { condition.wait() }
        condition.unlock()
    }
    func release() { condition.lock(); released = true; condition.broadcast(); condition.unlock() }
    func didArrive() -> Bool { condition.lock(); defer { condition.unlock() }; return arrived }
    func waitForArrival() async {
        for _ in 0..<10_000 {
            if didArrive() { return }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        fatalError("synthetic Keychain read never arrived")
    }
}
// Pure scheduling adapter: unlike the Keychain read gate, this continuation
// suspends AFTER the real production helper completed. No validation, token
// mutation, cancellation decision or credential read is implemented here.
actor ScopeReturnGate {
    private var arrived = false
    private var released = false
    private var produced = false
    private var waiter: CheckedContinuation<Void, Never>?
    func hold(producedSnapshot: Bool) async {
        produced = producedSnapshot
        arrived = true
        if released { return }
        await withCheckedContinuation { waiter = $0 }
    }
    func release() { released = true; waiter?.resume(); waiter = nil }
    func producedSnapshot() -> Bool { produced }
    func waitForArrival() async {
        for _ in 0..<10_000 {
            if arrived { return }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        fatalError("production snapshot helper never returned to scheduling adapter")
    }
}
final class ScopeReturnGates: @unchecked Sendable {
    static let shared = ScopeReturnGates()
    private let lock = NSLock()
    private var gates: [String: ScopeReturnGate] = [:]
    func arm(_ gate: ScopeReturnGate, id: String) {
        lock.lock(); gates[id] = gate; lock.unlock()
    }
    func take(_ id: String) -> ScopeReturnGate? {
        lock.lock(); defer { lock.unlock() }; return gates.removeValue(forKey: id)
    }
}
final class ProviderKeychainHelper: @unchecked Sendable {
    static let shared = ProviderKeychainHelper()
    private let lock = NSLock()
    private var values: [String: String] = [:]
    private var syntheticEditDates: [String: String] = [:]
    static func primaryEditStamp(instanceId id: String) -> String? {
        shared.lock.lock(); defer { shared.lock.unlock() }
        return shared.syntheticEditDates[id] ?? "initial"
    }
    static func changeStamp(_ id: String) {
        shared.lock.lock(); defer { shared.lock.unlock() }
        shared.syntheticEditDates[id] = UUID().uuidString
    }
    private var gates: [String: ScopeReadGate] = [:]
    private var reads = 0
    private var mainReads = 0
    static func store(_ value: String?, id: String) {
        shared.lock.lock(); shared.values[id] = value; shared.lock.unlock()
    }
    static func arm(_ gate: ScopeReadGate, id: String) {
        shared.lock.lock(); shared.gates[id] = gate; shared.lock.unlock()
    }
    static func loadAPIKey(instanceId id: String) -> String? {
        shared.lock.lock()
        let value = shared.values[id]
        let gate = shared.gates.removeValue(forKey: id)
        shared.reads += 1
        if Thread.isMainThread { shared.mainReads += 1 }
        shared.lock.unlock()
        gate?.hold()
        return value
    }
    static func counts() -> (reads: Int, mainReads: Int) {
        shared.lock.lock(); defer { shared.lock.unlock() }
        return (shared.reads, shared.mainReads)
    }
}
func AppLocalized(_ value: String) -> String { value }
enum ProviderType: String, Sendable { case openAI, openAIResponses, openRouter, xAI, kimiCode, anthropic, gemini, antigravity, githubCopilot, workBuddy, traeCN, unsupported }
struct ProviderInstance: Equatable, Sendable {
    enum CredentialType: String, Sendable { case apiKey, oauth }
    let id: String
    var providerType: ProviderType = .openAI
    var credentialType: CredentialType = .apiKey
    var customBaseURL: String? = "https://multikey-scope.invalid/v1"
    var appendV1Suffix = false
    var chatAPIFormatMode: ProviderChatAPIMode? = .automatic
    var effectiveCustomUserAgent: String? = nil
    var azureMode = false
    var codexClientMask = false
    var isOpenCodeChannel = false
    var isEnabled = true
    var effectiveCustomBaseURL: String? { customBaseURL }
}
struct ModelEntry: Equatable, Sendable {
    struct Overrides: Codable, Equatable, Sendable {
        var label = "synthetic"
        var temperature: Double? = nil
    }
    let id: String
    var overrides = Overrides()
    func hasSameRequestConfiguration(as current: ModelEntry?) -> Bool {
        guard let current, id == current.id else { return false }
        return overrides.temperature == current.overrides.temperature
    }
}
struct ScopeModality: OptionSet, Sendable {
    let rawValue: Int
    static let textInput = ScopeModality(rawValue: 1)
    static let textOutput = ScopeModality(rawValue: 2)
    static let textOnly: ScopeModality = [.textInput, .textOutput]
}
struct ScopeModel: Sendable {
    var id = "synthetic-model"
    var modalityOverride: ScopeModality? = nil
}
@MainActor final class ProviderConfigStore {
    static let shared = ProviderConfigStore()
    var instances: [String: ProviderInstance] = [:]
    var entries: [String: ModelEntry] = [:]
    var authRevision: UInt = 0
    func instance(for id: String) -> ProviderInstance? { instances[id] }
    func entry(for id: String) -> ModelEntry? { entries[id] }
}
final class OpenAIProvider: @unchecked Sendable {
    enum Auth: Sendable { case apiKey(String), oauth }
    let authMode: Auth
    var model = ScopeModel()
    var customBaseURL: String?
    var appendV1Suffix = false
    var forceResponsesAPI = false
    var codexClientMask = false
    var perRequestHeaders: [String: String]? = nil
    var extraHeaders: [String: String] = [:]
    var overrideExtraBody: [String: String] = [:]
    var chatAPIContext: ProviderChatAPIContext?
    var turnCompactionContext: ProviderTurnContext?
    var credentialResourceIdentity: String? {
        switch authMode {
        case .apiKey(let raw):
            let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        case .oauth: return nil
        }
    }
    init(key: String, instance: ProviderInstance) {
        authMode = .apiKey(key); customBaseURL = instance.customBaseURL
        appendV1Suffix = instance.appendV1Suffix
    }
}
// Minimal carrier ONLY: the actual closure and confirm guard are generated
// from the whole production ProviderTurnCompaction enum, not implemented here.
final class ProviderTurnContext: @unchecked Sendable {
    let seed: String
    let entryId: String?
    let confirm: @MainActor () -> Bool
    let validate: @MainActor () async -> Bool
    let summaryRoute: @Sendable (Bool) -> ProviderTurnRun.SummaryRoute?
    let recoveredFormat: @MainActor (Bool, Bool) async -> Void
    init(seed: String, entryId: String?, confirm: @escaping @MainActor () -> Bool = { true },
         summaryRoute: @escaping @Sendable (Bool) -> ProviderTurnRun.SummaryRoute? = { _ in nil },
         recoveredFormat: @escaping @MainActor (Bool, Bool) async -> Void = { _, _ in },
         validate: @escaping @MainActor () async -> Bool) {
        self.summaryRoute = summaryRoute; self.recoveredFormat = recoveredFormat
        self.seed = seed; self.entryId = entryId; self.confirm = confirm; self.validate = validate
    }
}

// Synthetic IO/storage adapters. Real production CRUD, readiness, snapshot
// epochs, identity, async helper and lease selection are inserted unchanged.
final class ProviderMultiKeyManager: @unchecked Sendable {
    static let shared = ProviderMultiKeyManager()
    static let recoveryInterval: TimeInterval = 300
    private let lock = NSLock()
    private let cursorPrefix = "scope.synthetic.cursor."
    private var keySnapshots: [String: [ProviderAPIKey]] = [:]
    private var credentialRevisions: [String: UUID] = [:]
    private var primaryKeyEpochs: [String: UUID] = [:]
    private var primaryStamps: [String: String] = [:]
    private var syncGeneration = UUID()
    private var checkedGeneration: [String: UUID] = [:]
    private var primarySyncScheduled = false
    private var mainSnapshots: [String: MainState] = [:]
    private var cursorSnapshots: [String: Int] = [:]
    private var enabledSnapshots: [String: Bool] = [:]
    private var strategySnapshots: [String: MultiKeyStrategy] = [:]
    private var keyReads: [String: Int] = [:]
    private var mutationCounts: [String: Int] = [:]
    enum Dirty { case ring, main, cursor, enabled, strategy }
    // Test setup and legacy cases go through the extracted production writers;
    // no fixture CRUD model can silently supply the missing token behavior.
    func put(_ ring: [ProviderAPIKey], id: String, enabled: Bool = true, strategy: MultiKeyStrategy = .roundRobin) {
        save(ring, for: id)
        setEnabled(enabled, for: id)
        setStrategy(strategy, for: id)
    }
    func keys(for id: String) -> [ProviderAPIKey] {
        lock.lock(); defer { lock.unlock() }
        keyReads[id, default: 0] += 1
        return keySnapshots[id] ?? []
    }
    func storedEnabled(for id: String) -> Bool {
        lock.lock(); defer { lock.unlock() }; return enabledSnapshots[id] ?? false
    }
    func strategy(for id: String) -> MultiKeyStrategy {
        lock.lock(); defer { lock.unlock() }; return strategySnapshots[id] ?? .roundRobin
    }
    func bump(_ id: String, _ domain: Dirty) { mutationCounts[id, default: 0] += 1 }
    func schedulePersistence(for id: String) {}
    // Persistence/notification effects are isolated so real history is not
    // invalidated by synthetic configuration notifications in race assertions.
    func notifyChange(_ id: String, quotaCredentialsUnchanged: Bool = false) {}
    func currentCredentialSnapshotAsync(for instanceId: String) async -> CredentialSnapshot? {
        let snapshot = await productionCurrentCredentialSnapshotAsync(for: instanceId)
        if let gate = ScopeReturnGates.shared.take(instanceId) {
            await gate.hold(producedSnapshot: snapshot != nil)
        }
        return snapshot
    }
    func warm(_ id: String) { fatalError("lease attempted on main thread") }
    func parkMain(_ key: String, id: String) {
        lock.lock(); defer { lock.unlock() }
        var state = MainState(fingerprint: fingerprint(key))
        state.unavailableUntil = Date().addingTimeInterval(3600); mainSnapshots[id] = state
    }
    func state(_ id: String) -> String {
        lock.lock(); defer { lock.unlock() }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let main = mainSnapshots[id].flatMap { try? encoder.encode($0) } ?? Data()
        let ring = (keySnapshots[id] ?? []).map { "\($0.id):\($0.successCount):\($0.failureCount)" }.joined(separator: "|")
        return "\(cursorSnapshots[id] ?? -1)|\(mutationCounts[id] ?? 0)|\(main.base64EncodedString())|\(ring)"
    }
    func ringReads(_ id: String) -> Int {
        lock.lock(); defer { lock.unlock() }; return keyReads[id] ?? 0
    }
    // PRODUCTION MEMBERS
}
