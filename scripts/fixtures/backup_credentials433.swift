// Actual production declarations are inserted by test_backup_credentials433.py.
// All effects below are synthetic in-memory storage, never device Keychain/API.
import Foundation
import CoreFoundation
// Linux swiftc does not toll-free-convert Swift dictionaries to CFDictionary.
// The test stubs need only Foundation key/value behavior; production source
// remains unchanged and the fixture's casts resolve to the same dictionary.
#if os(Linux)
typealias CFDictionary = NSDictionary
#endif
/* ACTUAL_SECRET_TYPE */
/* ACTUAL_KEY_POLICY */
/* ACTUAL_KEY_TYPE */
/* ACTUAL_STRATEGY */
/* ACTUAL_BACKUP_ERROR */
struct AppLogger: Sendable { init(category: String = "fixture") {}; func error(_ s: String) {}; func info(_ s: String) {} }
let logger = AppLogger()
enum ProviderType: String, Sendable { case openAI, anthropic, workBuddy
    var isDomesticSubscription: Bool { self == .workBuddy }
}
struct ProviderInstance: Sendable { let id: String; var label: String = "Fixture"; let providerType: ProviderType }
struct SubscriptionTokenStorage: Codable, Sendable { let token: String }
@MainActor final class ProviderConfigStore {
    static let shared = ProviderConfigStore()
    var instances = [ProviderInstance(id: "p", providerType: .openAI)]
    func instance(for id: String) -> ProviderInstance? { instances.first { $0.id == id } }
}
enum BackupSubscriptionAccounts {
    static func decoded(_ s: BackupSecrets.ProviderSecret, parent: ProviderInstance,
                        instances: [ProviderInstance]) throws -> [(slot: String, token: SubscriptionTokenStorage)] { [] }
}
@MainActor final class SubscriptionOAuthManager { static let shared = SubscriptionOAuthManager(); func adoptExternalCredential(instanceId: String) {} }
final class ProviderMultiKeyManager: @unchecked Sendable {
    static let shared = ProviderMultiKeyManager()
    let lock = NSLock(), storageLock = NSLock()
    let enabledPrefix = "provider.multikey.enabled.", strategyPrefix = "provider.multikey.strategy."
    var keySnapshots: [String: [ProviderAPIKey]] = [:]
    var enabledSnapshots: [String: Bool] = [:], strategySnapshots: [String: MultiKeyStrategy] = [:]
    var credentialRevisions: [String: UUID] = [:], loaded = Set<String>()
    enum Dirty: Hashable { case ring, enabled, strategy }
    var dirty: [String: Set<Dirty>] = [:], dirtyVersions: [String: [Dirty: Int]] = [:]
    var disk: [String: Data] = [:], unreadable = false, failWrite = false, failReadback = false, writes = 0
    var notifications: [String] = [], invalidated: [String] = [], scheduled = 0
    var onRead: (() -> Void)?
    let suite = "Backup433Fixture." + UUID().uuidString
    var defaults: UserDefaults { UserDefaults(suiteName: suite)! }
    func reset() {
        keySnapshots = [:]; enabledSnapshots = [:]; strategySnapshots = [:]; credentialRevisions = [:]; loaded = []
        dirty = [:]; dirtyVersions = [:]; disk = [:]; unreadable = false; failWrite = false; failReadback = false
        writes = 0; notifications = []; invalidated = []; scheduled = 0; onRead = nil
        defaults.removePersistentDomain(forName: suite)
    }
    func invalidatePrimaryKey(for id: String) { lock.lock(); invalidated.append(id); lock.unlock() }
    func notifyChange(_ id: String) { notifications.append(id) }
    func bump(_ id: String, _ domain: Dirty) { dirty[id, default: []].insert(domain); dirtyVersions[id, default: [:]][domain, default: 0] += 1 }
    func credentialMembers(_ keys: [ProviderAPIKey]) -> Set<String> { Set(keys.filter { $0.isEnabled && $0.status != .disabled }.map { $0.key }) }
    func schedulePersistence(for id: String) { scheduled += 1 }
    func setDefault(_ value: Any, key: String) -> Bool { defaults.set(value, forKey: key); return defaults.synchronize() }
    func readBlob(for id: String) -> (data: Data?, readable: Bool) {
        if let action = onRead { onRead = nil; action() }
        if unreadable || (failReadback && writes > 0) { return (nil, false) }
        return (disk[id], true)
    }
    func writeBlob(_ data: Data, for id: String) -> Bool { writes += 1; if failWrite { return false }; disk[id] = data; return true }
/* ACTUAL_MANAGER_BACKUP */
}
@MainActor enum ProviderKeychainHelper {
    static var keys: [String: String] = [:], oauth: [String: String] = [:], raw: [String: Data] = [:]
    static var writes = 0, reads = 0, dropSave = false, failReadback = false, unreadable = false, needsReauth = false
    private static let account = "api-key"
    static func loadAPIKey(instanceId: String) -> String? { reads += 1; return unreadable || (failReadback && writes > 0) ? nil : keys[instanceId] }
    static func stampAPIKeySavedAt(_ date: Date, instanceId: String) {}
    static func notifyAuthChanged(instanceId: String) {}
/* ACTUAL_UPSERT */
    static func loadOAuthString(instanceId: String, account: String) -> String? { oauth[instanceId + account] }
    static func saveOAuthString(_ v: String, instanceId: String, account: String) { if !dropSave { oauth[instanceId + account] = v } }
    static func loadRawOAuthToken(instanceId: String) -> Data? { raw[instanceId] }
    static func saveRawOAuthToken(_ v: Data, instanceId: String) { if !dropSave { raw[instanceId] = v } }
    static func oauthNeedsReauth(instanceId: String) -> Bool { needsReauth }
    static func hasOAuthTokenItemOrReadFailure(instanceId: String) -> Bool { raw[instanceId] != nil }
    static func restoreSubscriptionOAuthTokenIfAbsent(_ t: SubscriptionTokenStorage, instanceId: String) throws -> Bool { false }
    static func reset(_ local: String? = nil) {
        keys = local.map { ["p": $0] } ?? [:]; oauth = [:]; raw = [:]; writes = 0; reads = 0
        dropSave = false; failReadback = false; unreadable = false; needsReauth = false
        ProviderConfigStore.shared.instances = [ProviderInstance(id: "p", providerType: .openAI)]
        EnvVarStore.values = [:]; MCPOAuthController.saved = [:]; MCPOAuthController.secrets = [:]
    }
}
let kSecClass = "class", kSecClassGenericPassword = "generic-password", kSecAttrService = "service", kSecAttrAccount = "account", kSecAttrSynchronizable = "sync"
let kSecValueData = "data", kSecAttrAccessible = "accessible", kSecAttrAccessibleAfterFirstUnlock = "unlocked"
let errSecSuccess: Int32 = 0, errSecItemNotFound: Int32 = -25300, errSecDuplicateItem: Int32 = -25299
typealias OSStatus = Int32
@MainActor func SecItemCopyMatching(_ query: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> Int32 {
    if ProviderKeychainHelper.unreadable { return -25308 }
    if (query as NSDictionary)[kSecAttrSynchronizable] as? Bool != true { return errSecItemNotFound }
    return ProviderKeychainHelper.keys["p"] == nil ? errSecItemNotFound : errSecSuccess
}
@MainActor func SecItemUpdate(_ query: CFDictionary, _ attributes: CFDictionary) -> Int32 {
    ProviderKeychainHelper.writes += 1
    if ProviderKeychainHelper.dropSave { return -50 }
    let data = (attributes as NSDictionary)[kSecValueData] as! Data
    ProviderKeychainHelper.keys["p"] = String(data: data, encoding: .utf8); return errSecSuccess
}
@MainActor func SecItemAdd(_ query: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> Int32 { SecItemUpdate(query, query) }
@MainActor enum EnvVarStore {
    static var values: [String: String] = [:]
    static func loadValueSync(forKey key: String) -> String? { values[key] }
    static func saveValueSync(_ v: String, forKey key: String) { values[key] = v }
}
@MainActor enum MCPOAuthController {
    struct StoredTokens: Codable, Sendable { let token: String }
    static var saved: [String: StoredTokens] = [:], secrets: [String: String] = [:]
    static func tokens(server: String) -> StoredTokens? { saved[server] }
    static func restoreTokens(_ t: StoredTokens, server: String) { saved[server] = t }
    static func clientSecret(server: String) -> String? { secrets[server] }
    static func setClientSecret(_ s: String, server: String) { secrets[server] = s }
}
enum BackupSecretsCollector {
    // Primary collector dependency boundary; its production primary-key read is
    // checked separately. This native fixture exercises the real ring adapter.
    @MainActor static func collect(instances: [ProviderInstance]) -> BackupSecrets {
        var s = BackupSecrets()
        for p in instances {
            if let key = ProviderKeychainHelper.loadAPIKey(instanceId: p.id) {
                var row = BackupSecrets.ProviderSecret(instanceId: p.id, label: p.label, providerType: p.providerType.rawValue)
                row.apiKey = Data(key.utf8).base64EncodedString(); s.providers.append(row)
            }
        }
        return s
    }
    @MainActor
/* ACTUAL_COLLECT_RING */
}
/* ACTUAL_IMPORTER */
@MainActor @main struct Backup433Fixture {
    static var checks = 0
    static func check(_ value: @autoclosure () -> Bool, _ label: String, line: Int = #line) {
        checks += 1
        if !value() { fputs("BACKUP433_FAILURE line=\(line) label=\(label)\n", stderr); exit(2) }
    }
    static func key(_ id: String, _ value: String, enabled: Bool = true, status: ProviderAPIKey.Status = .active) throws -> ProviderAPIKey {
        var k = ProviderAPIKey(key: value); k.isEnabled = enabled; k.status = status
        var obj = try JSONSerialization.jsonObject(with: JSONEncoder().encode(k)) as! [String: Any]
        obj["id"] = id
        return try JSONDecoder().decode(ProviderAPIKey.self, from: JSONSerialization.data(withJSONObject: obj))
    }
    static func root(_ payload: BackupSecrets) throws -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        try JSONEncoder().encode(payload).write(to: u.appendingPathComponent("secrets.json")); return u
    }
    static func main() async throws {
        let m = ProviderMultiKeyManager.shared
        defer { m.reset() }
        let a = try key("a", "synthetic-A"), b = try key("b", "synthetic-B")
        m.reset(); ProviderKeychainHelper.reset("synthetic-primary")
        m.disk["p"] = try JSONEncoder().encode([a,b]); m.defaults.set(true, forKey: m.enabledPrefix + "p")
        let package = try await BackupSecretsCollector.collectForBackup(instances: ProviderConfigStore.shared.instances)
        check(package.providers.count == 1 && package.providers[0].apiKeyRing != nil, "primary and ring collected")
        check(package.providers[0].apiKey != nil, "primary retained in envelope")
        let url = try root(package); defer { try? FileManager.default.removeItem(at: url) }
        m.reset(); ProviderKeychainHelper.reset()
        let report = try await BackupSecretsImporter.restoreForBackup(from: url)!
        check(report.apiKeysRestored == 3 && report.apiKeysFailed == 0, "primary plus ring restored")
        check(report.providersRestored == 1, "one provider counted once")
        check(ProviderKeychainHelper.keys["p"] == "synthetic-primary", "primary actual readback")
        let restored = try JSONDecoder().decode([ProviderAPIKey].self, from: m.disk["p"]!)
        check(restored == [a,b] && m.enabledSnapshots["p"] == true, "ring storage and runtime cache match")
        check(m.notifications == ["p"], "only restored provider notified")
        let again = try await BackupSecretsImporter.restoreForBackup(from: url)!
        check(again.apiKeysRestored == 0 && again.apiKeysKept == 3, "same backup no duplicate writes")
        m.reset(); ProviderKeychainHelper.reset()
        m.disk["p"] = try JSONEncoder().encode([a,b])
        let onlyRing = try await BackupSecretsCollector.collectForBackup(instances: ProviderConfigStore.shared.instances)
        check(onlyRing.providers.count == 1 && onlyRing.providers[0].apiKey == nil, "ring-only provider still exported")
        m.reset(); m.unreadable = true
        do { _ = try await m.backupSnapshot(for: "p"); check(false, "unreadable export must throw") } catch { check(true, "unreadable export rejected") }
        m.reset(); m.disk["p"] = Data("broken".utf8)
        do { _ = try await m.backupSnapshot(for: "p"); check(false, "corrupt export must throw") } catch { check(true, "corrupt export rejected") }
        let snap = ProviderMultiKeyManager.BackupSnapshot(keys: [a,b], enabled: true, strategy: .priority)
        for failedReadback in [false,true] {
            m.reset(); m.failWrite = !failedReadback; m.failReadback = failedReadback
            let out = try await m.restoreBackupSnapshot(snap, for: "p")
            check(out.status == .failed && out.restored == 0, "storage failure is not successful restore")
        }
        m.reset(); m.disk["p"] = try JSONEncoder().encode([try key("a", "synthetic-local", enabled: false, status: .disabled)])
        m.defaults.set(false, forKey: m.enabledPrefix + "p")
        let disabled = try await m.restoreBackupSnapshot(snap, for: "p")
        check(disabled.status == .restored, "disabled destination restore completes")
        check(m.keySnapshots["p"]?.first?.isEnabled == false && m.keySnapshots["p"]?.first?.status == .disabled, "explicit per-key disable retained")
        check(m.enabledSnapshots["p"] == false, "explicit ring disable retained")
        m.reset(); m.disk["p"] = try JSONEncoder().encode([try key("a", "synthetic-B")])
        _ = try await m.restoreBackupSnapshot(snap, for: "p")
        check(Set((m.keySnapshots["p"] ?? []).map(\.id)).count == m.keySnapshots["p"]?.count, "crossed ID/value has no duplicate ID")
        check(Set((m.keySnapshots["p"] ?? []).map(\.key)) == Set([a.key,b.key]), "crossed ID/value preserves both values")
        m.reset(); let invalid = ProviderMultiKeyManager.BackupSnapshot(keys: [a,a], enabled: true, strategy: .random)
        let rejected = try await m.restoreBackupSnapshot(invalid, for: "p")
        check(rejected.status == .rejected && m.writes == 0, "duplicate IDs rejected before writes")
        m.reset(); m.onRead = { m.keySnapshots["p"] = [b] }
        _ = try await m.restoreBackupSnapshot(ProviderMultiKeyManager.BackupSnapshot(keys: [a], enabled: true, strategy: .priority), for: "p")
        check(m.keySnapshots["p"]?.first == b && m.keySnapshots["p"]?.last == a, "concurrent local edit wins and backup-only entry appended")
        m.reset(); ProviderKeychainHelper.reset("")
        var primary = BackupSecrets(); var p = BackupSecrets.ProviderSecret(instanceId: "p", label: nil, providerType: "openAI")
        p.apiKey = Data("synthetic-backup".utf8).base64EncodedString(); primary.providers = [p]
        let pu = try root(primary); defer { try? FileManager.default.removeItem(at: pu) }
        let filled = try await BackupSecretsImporter.restoreForBackup(from: pu)!
        check(filled.apiKeysRestored == 1 && ProviderKeychainHelper.keys["p"] == "synthetic-backup", "empty local primary no longer blocks official restore")
        print("BACKUP433_NATIVE_PASS checks=\(checks)")
    }
}
