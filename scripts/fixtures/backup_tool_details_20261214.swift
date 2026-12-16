// Actual code is inserted at ACTUAL slots. Everything else is an explicit
// synthetic boundary: this never reads a real Keychain or provider account.
import Foundation
import CoreFoundation

enum FixtureSettings {
    static let name = "BackupToolsFixture." + UUID().uuidString
    static var defaults: UserDefaults { UserDefaults(suiteName: name)! }
}
/* ACTUAL_TOOL_POLICY */
/* ACTUAL_KEY_POLICY */
/* ACTUAL_SECRETS_TYPE */
struct AppLogger: Sendable { init(category: String = "fixture") {} ; func error(_ text: String) {} ; func info(_ text: String) {} }
let logger = AppLogger()
enum ProviderType: String, Sendable { case openAI, anthropic, workBuddy
    var isDomesticSubscription: Bool { self == .workBuddy }
}
struct ProviderInstance: Sendable { let id: String; let providerType: ProviderType }
struct SubscriptionTokenStorage: Codable, Sendable { let token: String }
@MainActor final class ProviderConfigStore {
    static let shared = ProviderConfigStore()
    var instances = [ProviderInstance(id: "p", providerType: .openAI)]
    func instance(for id: String) -> ProviderInstance? { instances.first { $0.id == id } }
}
enum BackupSubscriptionAccounts {
    static func decoded(_ secret: BackupSecrets.ProviderSecret, parent: ProviderInstance,
                        instances: [ProviderInstance]) throws -> [(slot: String, token: SubscriptionTokenStorage)] { [] }
}
@MainActor final class SubscriptionOAuthManager {
    static let shared = SubscriptionOAuthManager()
    func adoptExternalCredential(instanceId: String) {}
}
@MainActor final class ProviderMultiKeyManager {
    static let shared = ProviderMultiKeyManager()
    var invalidated: [String] = []
    func invalidatePrimaryKey(for id: String) { invalidated.append(id) }
}
@MainActor enum ProviderKeychainHelper {
    static var keys: [String: String] = [:]
    static var oauth: [String: String] = [:]
    static var raw: [String: Data] = [:]
    static var writes = 0, reads = 0
    static var dropSave = false, failReadback = false
    static var unreadable = false, unreadableLegacy = false, raceAdd = false
    static var finalReadMismatch = false, hiddenOnInitialRead = false
    static func loadAPIKey(instanceId: String) -> String? {
        reads += 1
        if unreadable || (hiddenOnInitialRead && reads == 1) { return nil }
        if failReadback && writes > 0 { return nil }
        if finalReadMismatch && reads >= 4 { return "synthetic-stale" }
        return keys[instanceId]
    }
    static func saveAPIKey(_ value: String, instanceId: String) {
        writes += 1
        if !dropSave { keys[instanceId] = value }
    }
    private static let account = "api-key"
    static func stampAPIKeySavedAt(_ date: Date, instanceId: String) {}
    static func notifyAuthChanged(instanceId: String) {}
/* ACTUAL_KEYCHAIN_UPSERT */
    static func loadOAuthString(instanceId: String, account: String) -> String? { oauth[instanceId + account] }
    static func saveOAuthString(_ value: String, instanceId: String, account: String) { oauth[instanceId + account] = value }
    static func loadRawOAuthToken(instanceId: String) -> Data? { raw[instanceId] }
    static func saveRawOAuthToken(_ value: Data, instanceId: String) { raw[instanceId] = value }
    static func hasOAuthTokenItemOrReadFailure(instanceId: String) -> Bool { raw[instanceId] != nil }
    static func restoreSubscriptionOAuthTokenIfAbsent(_ value: SubscriptionTokenStorage, instanceId: String) throws -> Bool { false }
    static func reset(_ local: String? = nil) {
        ProviderMultiKeyManager.shared.invalidated.removeAll()
        keys = local.map { ["p":$0] } ?? [:]; oauth = [:]; raw = [:]
        writes = 0; reads = 0; dropSave = false; failReadback = false
        unreadable = false; unreadableLegacy = false; raceAdd = false
        hiddenOnInitialRead = false; finalReadMismatch = false
        ProviderConfigStore.shared.instances = [ProviderInstance(id: "p", providerType: .openAI)]
        EnvVarStore.values = [:]; MCPOAuthController.saved = [:]; MCPOAuthController.secrets = [:]
    }
}
let kSecClass = "class", kSecClassGenericPassword = "generic-password"
let kSecAttrService = "service", kSecAttrAccount = "account", kSecAttrSynchronizable = "sync"
let kSecValueData = "data", kSecAttrAccessible = "accessible", kSecAttrAccessibleAfterFirstUnlock = "unlocked"
let errSecSuccess: Int32 = 0, errSecItemNotFound: Int32 = -25300, errSecDuplicateItem: Int32 = -25299
// Explicit fake Security boundary. No Security framework import, storage or network.
typealias OSStatus = Int32
@MainActor func SecItemCopyMatching(_ query: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> Int32 {
    let sync = (query as NSDictionary)[kSecAttrSynchronizable] as? Bool == true
    if !sync { return ProviderKeychainHelper.unreadableLegacy ? -25308 : errSecItemNotFound }
    if ProviderKeychainHelper.unreadable { return -25308 }
    return ProviderKeychainHelper.keys["p"] == nil ? errSecItemNotFound : errSecSuccess
}
@MainActor func SecItemUpdate(_ query: CFDictionary, _ attributes: CFDictionary) -> Int32 {
    precondition(ProviderMultiKeyManager.shared.invalidated == ["p"], "must invalidate before write")
    ProviderKeychainHelper.writes += 1
    if ProviderKeychainHelper.dropSave { return -50 }
    guard ProviderKeychainHelper.keys["p"] != nil else { return errSecItemNotFound }
    let data = (attributes as NSDictionary)[kSecValueData] as! Data
    ProviderKeychainHelper.keys["p"] = String(data: data, encoding: .utf8)
    return errSecSuccess
}
@MainActor func SecItemAdd(_ query: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> Int32 {
    precondition(ProviderMultiKeyManager.shared.invalidated == ["p"], "must invalidate before write")
    ProviderKeychainHelper.writes += 1
    if ProviderKeychainHelper.dropSave { return -50 }
    if ProviderKeychainHelper.raceAdd { ProviderKeychainHelper.keys["p"] = "synthetic-concurrent" }
    guard ProviderKeychainHelper.keys["p"] == nil else { return errSecDuplicateItem }
    let data = (query as NSDictionary)[kSecValueData] as! Data
    ProviderKeychainHelper.keys["p"] = String(data: data, encoding: .utf8)
    return errSecSuccess
}
@MainActor enum EnvVarStore {
    static var values: [String: String] = [:]
    static func loadValueSync(forKey key: String) -> String? { values[key] }
    static func saveValueSync(_ value: String, forKey key: String) { values[key] = value }
}
@MainActor enum MCPOAuthController {
    struct StoredTokens: Codable, Sendable { let token: String }
    static var saved: [String: StoredTokens] = [:]
    static var secrets: [String: String] = [:]
    static func tokens(server id: String) -> StoredTokens? { saved[id] }
    static func restoreTokens(_ value: StoredTokens, server id: String) { saved[id] = value }
    static func clientSecret(server id: String) -> String? { secrets[id] }
    static func setClientSecret(_ value: String, server id: String) { secrets[id] = value }
}
enum BackupSecretsImporter {
/* ACTUAL_RESULT_TYPE */
    @MainActor
/* ACTUAL_RESTORE_METHOD */
    @MainActor
/* ACTUAL_SUBSCRIPTION_METHOD */
/* ACTUAL_DECODE_METHOD */
}

@MainActor @main struct NativeFixture {
    static var checks = 0, cases = 0
    static func check(_ value: @autoclosure () -> Bool, _ label: String) {
        checks += 1; precondition(value(), label)
    }
    static func b64(_ text: String) -> String { Data(text.utf8).base64EncodedString() }
    static func secret(_ text: String?, id: String = "p", type: String? = ProviderType.openAI.rawValue) -> BackupSecrets.ProviderSecret {
        var p = BackupSecrets.ProviderSecret(instanceId: id, label: nil, providerType: type)
        p.apiKey = text.map(b64); return p
    }
    static func restore(_ providers: [BackupSecrets.ProviderSecret], _ mode: BackupAPIKeyRestorePolicy,
                        env: [BackupSecrets.EnvVarSecret] = [], mcp: [BackupSecrets.MCPOAuthSecret] = []) throws -> BackupSecretsImporter.Result {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var payload = BackupSecrets(); payload.providers = providers; payload.envVars = env; payload.mcpOAuth = mcp
        try JSONEncoder().encode(payload).write(to: root.appendingPathComponent("secrets.json"))
        guard let result = BackupSecretsImporter.restore(from: root, apiKeyPolicy: mode) else { preconditionFailure("synthetic payload decode") }
        cases += 1; return result
    }
    static func main() throws {
        defer { FixtureSettings.defaults.removePersistentDomain(forName: FixtureSettings.name) }
        check(!ToolDetailsDisplayPolicy.isEnabled, "default compact")
        check(ToolDetailsDisplayPolicy.rowHeight() == 36, "old capsule height")
        check(ToolDetailsDisplayPolicy.rowHeight(isHelperCard: true) == 58, "old helper height")
            check(ToolDetailsDisplayPolicy.groupHeight() == 46, "old folded group height")
        FixtureSettings.defaults.set(true, forKey: ToolDetailsDisplayPolicy.settingsKey)
        check(ToolDetailsDisplayPolicy.isEnabled, "saved flag is consumed")
        check(ToolDetailsDisplayPolicy.rowHeight() == 112, "visible details height")
        check(ToolDetailsDisplayPolicy.rowHeight(isHelperCard: true) == 134, "helper details height")
        check(ToolDetailsDisplayPolicy.groupHeight() == 122, "folding and details both enabled")
        check(!ToolDetailsDisplayPolicy.cacheSuffix(isTool: true).isEmpty, "geometry identity changes")
        check(ToolDetailsDisplayPolicy.cacheSuffix(isTool: false).isEmpty, "text identity untouched")
        check(UserDefaults(suiteName: FixtureSettings.name)!.bool(forKey: ToolDetailsDisplayPolicy.settingsKey), "new defaults instance reads choice")
        let raw = String(repeating: "synthetic 多字节\n", count: 50000)
        let preview = ToolDetailsDisplayPolicy.preview(raw)!
        check(preview.utf8.count <= ToolDetailsDisplayPolicy.previewBytes + 3 && !preview.contains("\n"), "bounded plain preview")
        check(ToolDetailsDisplayPolicy.preview(nil) == nil && ToolDetailsDisplayPolicy.preview(" \n") == nil, "no fabricated content")
        FixtureSettings.defaults.set(false, forKey: ToolDetailsDisplayPolicy.settingsKey)
        check(ToolDetailsDisplayPolicy.rowHeight() == 36 && ToolDetailsDisplayPolicy.groupHeight() == 46 && ToolDetailsDisplayPolicy.cacheSuffix(isTool: true).isEmpty, "close returns exact legacy geometry")

        for mode in BackupAPIKeyRestorePolicy.allCases {
            ProviderKeychainHelper.reset()
            var r = try restore([secret("synthetic-backup")], mode)
            check(r.apiKeysRestored == 1 && r.apiKeysFailed == 0 && ProviderKeychainHelper.keys["p"] == "synthetic-backup", "missing key restored and read back")
            precondition(ProviderMultiKeyManager.shared.invalidated == ["p", "p"])
            ProviderKeychainHelper.reset("synthetic-local")
            r = try restore([secret(nil)], mode)
            check(r.apiKeysInBackup == 0 && ProviderKeychainHelper.reads == 0 && ProviderKeychainHelper.writes == 0, "no incoming key has no effects")
            ProviderKeychainHelper.reset("synthetic-same")
            r = try restore([secret("synthetic-same")], mode)
            check(r.apiKeysKept == 1 && r.apiKeysRestored == 0 && ProviderKeychainHelper.writes == 0, "same no write")
            precondition(ProviderMultiKeyManager.shared.invalidated == [])
            ProviderKeychainHelper.reset("synthetic-local")
            r = try restore([secret("synthetic-backup")], mode)
            check(mode == .keepCurrent ? r.apiKeysKept == 1 && ProviderKeychainHelper.keys["p"] == "synthetic-local" : r.apiKeysRestored == 1 && ProviderKeychainHelper.keys["p"] == "synthetic-backup", "explicit choice reaches actual writer")
            for invalid in ["", " \n\t"] {
                ProviderKeychainHelper.reset("synthetic-local")
                r = try restore([secret(invalid)], mode)
                check(r.apiKeysFailed == 1 && r.apiKeysRestored == 0 && ProviderKeychainHelper.reads == 0 && ProviderKeychainHelper.writes == 0, "blank rejected before effects")
            }
            ProviderKeychainHelper.reset("synthetic-local")
            var broken = secret(nil); broken.apiKey = "not-base64!!"
            r = try restore([broken], mode)
            check(r.apiKeysFailed == 1 && ProviderKeychainHelper.keys["p"] == "synthetic-local" && ProviderKeychainHelper.writes == 0, "invalid encoding cannot erase")
        }
        ProviderKeychainHelper.reset("synthetic-local"); ProviderKeychainHelper.dropSave = true
        var r = try restore([secret("synthetic-backup")], .useBackup)
        check(r.apiKeysFailed == 1 && r.apiKeysRestored == 0 && r.providersRestored == 0, "silent save failure not success")
        precondition(ProviderMultiKeyManager.shared.invalidated == ["p", "p"])
        ProviderKeychainHelper.reset("synthetic-local"); ProviderKeychainHelper.failReadback = true
        r = try restore([secret("synthetic-backup")], .useBackup)
        check(r.apiKeysFailed == 1 && r.apiKeysRestored == 0, "readback failure not success")
        precondition(ProviderMultiKeyManager.shared.invalidated == ["p", "p"])
        ProviderKeychainHelper.reset("synthetic-local")
        r = try restore([secret("synthetic-one"),secret("synthetic-two")], .useBackup)
        check(r.apiKeysFailed == 2 && ProviderKeychainHelper.writes == 0, "duplicate secret ownership rejected")
        ProviderKeychainHelper.reset("synthetic-local")
        ProviderConfigStore.shared.instances.append(ProviderInstance(id: "p", providerType: .anthropic))
        r = try restore([secret("synthetic-backup")], .useBackup)
        check(r.apiKeysFailed == 1 && ProviderKeychainHelper.writes == 0, "ambiguous live owner rejected")
        ProviderKeychainHelper.reset("synthetic-local")
        r = try restore([secret("synthetic-backup", type: ProviderType.anthropic.rawValue)], .useBackup)
        check(r.apiKeysFailed == 1 && ProviderKeychainHelper.writes == 0, "wrong provider type rejected")
        ProviderKeychainHelper.reset("synthetic-local")
        r = try restore([secret("synthetic-backup",id:"orphan")], .useBackup)
        check(r.apiKeysInBackup == 0 && ProviderKeychainHelper.reads == 0 && ProviderKeychainHelper.writes == 0, "orphan has no key effects")
        ProviderKeychainHelper.reset("synthetic-local")
        ProviderKeychainHelper.oauth["pmanual-oauth-token"] = "synthetic-oauth-local"
        EnvVarStore.values["SYNTHETIC"] = "synthetic-env-local"
        MCPOAuthController.saved["s"] = .init(token: "synthetic-mcp-local")
        var p = secret("synthetic-backup"); p.manualOAuthToken = b64("synthetic-oauth-backup")
        let m = BackupSecrets.MCPOAuthSecret(serverId: "s", token: try JSONEncoder().encode(MCPOAuthController.StoredTokens(token: "synthetic-mcp-backup")).base64EncodedString())
        r = try restore([p], .useBackup, env:[.init(name:"SYNTHETIC",value:b64("synthetic-env-backup"))],mcp:[m])
        check(r.apiKeysRestored == 1 && ProviderKeychainHelper.oauth["pmanual-oauth-token"] == "synthetic-oauth-local" && EnvVarStore.values["SYNTHETIC"] == "synthetic-env-local" && MCPOAuthController.saved["s"]?.token == "synthetic-mcp-local", "only API key choice affects writes")
        for mode in BackupAPIKeyRestorePolicy.allCases {
            ProviderKeychainHelper.reset("synthetic-local"); ProviderKeychainHelper.unreadable = true
            r = try restore([secret("synthetic-backup")], mode)
            check(r.apiKeysFailed == 1 && r.apiKeysRestored == 0 && ProviderKeychainHelper.writes == 0 && ProviderKeychainHelper.keys["p"] == "synthetic-local", "locked key cannot be overwritten")
            ProviderKeychainHelper.reset(); ProviderKeychainHelper.unreadableLegacy = true
            r = try restore([secret("synthetic-backup")], mode)
            check(r.apiKeysFailed == 1 && ProviderKeychainHelper.writes == 0, "unknown legacy state is not absence")
            ProviderKeychainHelper.reset(); ProviderKeychainHelper.raceAdd = true
            r = try restore([secret("synthetic-backup")], mode)
            check(r.apiKeysFailed == 1 && r.apiKeysRestored == 0 && ProviderKeychainHelper.keys["p"] == "synthetic-concurrent" && ProviderKeychainHelper.writes == 1, "duplicate add cannot retry as update")
        }
        ProviderKeychainHelper.reset("synthetic-local"); ProviderKeychainHelper.hiddenOnInitialRead = true
        r = try restore([secret("synthetic-backup")], .keepCurrent)
        check(r.apiKeysFailed == 1 && ProviderKeychainHelper.writes == 0 && ProviderKeychainHelper.keys["p"] == "synthetic-local", "keep mode cannot update an existing item after a stale read")
        ProviderKeychainHelper.reset("synthetic-local"); ProviderKeychainHelper.finalReadMismatch = true
        r = try restore([secret("synthetic-backup")], .useBackup)
        check(r.apiKeysFailed == 1 && r.apiKeysRestored == 0 && ProviderKeychainHelper.writes == 1, "late mismatch after writer must not count as a success")
        check(cases == 29, "all fixed restore cases executed")
        print("BACKUP_TOOL_DETAILS_NATIVE_PASS restore_cases=29 checks=\(checks); Foundation fake storage only, not UIKit or device")
    }
}
