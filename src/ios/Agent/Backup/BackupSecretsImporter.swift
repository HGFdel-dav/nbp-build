import Foundation

private let logger = AppLogger(category: "Backup")

/// Writes a package's credential section back into the Keychain
/// (docs/backup-restore-design.md §5.4).
///
/// [T-ios-backup-credential-restore] Before this existed, `secrets.json` was
/// collected, base64'd, encrypted, decrypted on restore — and then **discarded**,
/// because nothing read it. The restore UI meanwhile said providers "may need
/// to be re-authenticated if their tokens have expired", when in truth they
/// always did. That is precisely the "provider list intact, every request 401"
/// half-restored state design §3.3 merged Providers+Credentials to prevent, and
/// it made device migration — the feature's primary purpose — silently fail.
///
/// API keys keep the current value unless the caller explicitly chooses the
/// backup's value. OAuth, environment variables and MCP keep their existing
/// fill-if-absent rules; the API-key choice must not affect those paths.
enum BackupSecretsImporter {

    struct Result {
        var providersRestored = 0
        var providersSkippedExisting = 0
        var envVarsRestored = 0
        var envVarsSkippedExisting = 0
        var mcpOAuthRestored = 0
        var mcpOAuthSkippedExisting = 0
        // Provider API-key fields processed (including rejected invalid values),
        // never OAuth or subscription slots.
        var apiKeysInBackup = 0
        var apiKeysRestored = 0
        var apiKeysKept = 0
        var apiKeysFailed = 0

        var total: Int { providersRestored + envVarsRestored + mcpOAuthRestored }

        mutating func recordAPIKey(_ outcome: BackupAPIKeyRestorePolicy.Outcome) {
            if outcome != .noIncoming { apiKeysInBackup += 1 }
            switch outcome {
            case .noIncoming: break
            case .restored: apiKeysRestored += 1
            case .kept:
                apiKeysKept += 1
                providersSkippedExisting += 1
            case .failed: apiKeysFailed += 1
            }
        }
    }

    /// Read `secrets.json` from an unpacked package root and apply it.
    ///
    /// Returns nil when the package carries no credential section at all —
    /// which is the normal case for a "share copy" export (§3.3).
    @MainActor
    static func restore(from root: URL,
                        apiKeyPolicy: BackupAPIKeyRestorePolicy = .keepCurrent) -> Result? {
        let url = root.appendingPathComponent("secrets.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard let secrets = try? JSONDecoder().decode(BackupSecrets.self, from: data) else {
            logger.error("[Restore] secrets.json present but unreadable — credentials NOT restored")
            return nil
        }

        var result = Result()

        for p in secrets.providers {
            // An orphan secret (including a slot disguised as an instance) can
            // never fall through to the generic untyped Keychain writer.
            guard let instance = ProviderConfigStore.shared.instance(for: p.instanceId) else { continue }
            let secretType = p.providerType.flatMap { ProviderType(rawValue: $0) }
            if instance.providerType.isDomesticSubscription || secretType?.isDomesticSubscription == true
                || p.subscriptionAccounts != nil {
                guard secrets.providers.filter({ $0.instanceId == p.instanceId }).count == 1 else { continue }
                let restored = restoreSubscription(p, parent: instance, instances: ProviderConfigStore.shared.instances,
                    hasExisting: { ProviderKeychainHelper.hasOAuthTokenItemOrReadFailure(instanceId: $0) },
                    adopt: { SubscriptionOAuthManager.shared.adoptExternalCredential(instanceId: $0) },
                    save: { try ProviderKeychainHelper.restoreSubscriptionOAuthTokenIfAbsent($1, instanceId: $0) })
                result.providersRestored += restored.restored
                result.providersSkippedExisting += restored.skipped
                continue
            }
            var wrote = false
            // Each field is independent: an instance may carry an apiKey, an
            // OAuth blob, or both, and a missing one must not block the others.
            if let b64 = p.apiKey {
                // Reject ambiguous ownership or invalid incoming data before
                // any API-key read/write. Existing OAuth rules remain below.
                let value = decode(b64)
                let uniqueSecret = secrets.providers.filter { $0.instanceId == p.instanceId }.count == 1
                let uniqueOwner = ProviderConfigStore.shared.instances.filter { $0.id == p.instanceId }.count == 1
                let sameType = p.providerType == nil || secretType == instance.providerType
                let outcome: BackupAPIKeyRestorePolicy.Outcome
                if uniqueSecret, uniqueOwner, sameType, let value,
                   !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    outcome = apiKeyPolicy.restore(incoming: value,
                        load: { ProviderKeychainHelper.loadAPIKey(instanceId: p.instanceId) },
                        save: {
                            guard !Task.isCancelled,
                                  ProviderKeychainHelper.restoreAPIKeyForBackup($0, instanceId: p.instanceId,
                                      replaceExisting: apiKeyPolicy == .useBackup) else {
                                throw NSError(domain: "BackupAPIKeyRestore", code: 1)
                            }
                        })
                } else {
                    outcome = .failed
                }
                result.recordAPIKey(outcome)
                if outcome == .restored { wrote = true }
                if outcome == .failed {
                    logger.error("[Restore] API key invalid, ambiguous, or could not be saved/read back; not counted as restored")
                }
            }
            if let b64 = p.manualOAuthToken, let value = decode(b64),
               ProviderKeychainHelper.loadOAuthString(
                   instanceId: p.instanceId, account: "manual-oauth-token") == nil {
                ProviderKeychainHelper.saveOAuthString(
                    value, instanceId: p.instanceId, account: "manual-oauth-token")
                wrote = true
            }
            if let b64 = p.oauthEmail, let value = decode(b64),
               ProviderKeychainHelper.loadOAuthString(
                   instanceId: p.instanceId, account: "oauth-email") == nil {
                ProviderKeychainHelper.saveOAuthString(
                    value, instanceId: p.instanceId, account: "oauth-email")
                wrote = true
            }
            if let b64 = p.oauthGcpProject, let value = decode(b64),
               ProviderKeychainHelper.loadOAuthString(
                   instanceId: p.instanceId, account: "oauth-gcp-project") == nil {
                ProviderKeychainHelper.saveOAuthString(
                    value, instanceId: p.instanceId, account: "oauth-gcp-project")
                wrote = true
            }
            // The structured OAuth blob is stored under a per-provider-type
            // Codable. It is written back as raw JSON under the same Keychain
            // account, so the importer doesn't have to switch on every provider
            // type (and stays correct when a new one is added).
            if let b64 = p.oauthToken, let raw = Data(base64Encoded: b64) {
                if ProviderKeychainHelper.loadRawOAuthToken(instanceId: p.instanceId) == nil {
                    ProviderKeychainHelper.saveRawOAuthToken(raw, instanceId: p.instanceId)
                    wrote = true
                }
            }
            if wrote { result.providersRestored += 1 }
        }

        for e in secrets.envVars {
            guard let value = decode(e.value) else { continue }
            if EnvVarStore.loadValueSync(forKey: e.name) == nil {
                EnvVarStore.saveValueSync(value, forKey: e.name)
                result.envVarsRestored += 1
            } else {
                result.envVarsSkippedExisting += 1
            }
        }

        for m in secrets.mcpOAuth {
            if MCPOAuthController.tokens(server: m.serverId) == nil,
               let raw = Data(base64Encoded: m.token),
               let tokens = try? JSONDecoder().decode(
                   MCPOAuthController.StoredTokens.self, from: raw) {
                MCPOAuthController.restoreTokens(tokens, server: m.serverId)
                result.mcpOAuthRestored += 1
            } else {
                result.mcpOAuthSkippedExisting += 1
            }
            if let b64 = m.clientSecret, let secret = decode(b64),
               MCPOAuthController.clientSecret(server: m.serverId) == nil {
                MCPOAuthController.setClientSecret(secret, server: m.serverId)
            }
        }

        logger.info("[Restore] credentials: providers=\(result.providersRestored) (kept \(result.providersSkippedExisting)) envVars=\(result.envVarsRestored) mcpOAuth=\(result.mcpOAuthRestored)")
        return result
    }

    /// Production restore seam with injected Keychain effects for offline tests.
    /// Counts subscription accounts (one write per slot), not just parent rows.
    @MainActor
    static func restoreSubscription(_ secret: BackupSecrets.ProviderSecret, parent: ProviderInstance,
                                    instances: [ProviderInstance], hasExisting: (String) -> Bool,
                                    adopt: (String) -> Void,
                                    save: (String, SubscriptionTokenStorage) throws -> Bool) -> (restored: Int, skipped: Int) {
        guard let accounts = try? BackupSubscriptionAccounts.decoded(secret, parent: parent, instances: instances)
        else { return (0, 0) }
        var restored = 0, skipped = 0
        for account in accounts {
            guard !hasExisting(account.slot) else { skipped += 1; continue }
            do {
                // Fence only the slot actually being restored. No login,
                // refresh, model discovery or check-in is started by restore.
                adopt(account.slot)
                if try save(account.slot, account.token) { restored += 1 }
                else { skipped += 1 }
            } catch {
                logger.error("[Restore] subscription credential could not be saved; account was not marked restored")
            }
        }
        return (restored, skipped)
    }

    private static func decode(_ b64: String) -> String? {
        guard let data = Data(base64Encoded: b64) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
