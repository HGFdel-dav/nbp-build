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
/// API keys use the official backup-first rule: a usable different backup
/// value replaces the local value; identical values are not written again.
/// No additional restore-policy UI is introduced. OAuth/subscription, env
/// and MCP paths retain the branch's existing credential protections.
enum BackupSecretsImporter {

    struct Result: Sendable {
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
        var providerIdsWritten: Set<String> = []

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

    /// Apply the official single-key policy, then restore this branch's
    /// existing additional keys from the credential-only extension. Older
    /// official packages omit it and keep their original behaviour.
    @MainActor
    static func restoreForBackup(from root: URL) async throws -> Result? {
        try Task.checkCancellation()
        let file = root.appendingPathComponent("secrets.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        // A missing credential section is a valid share; a present but corrupt
        // section is not. Validate before any credential is changed.
        let data = try Data(contentsOf: file)
        let secrets = try JSONDecoder().decode(BackupSecrets.self, from: data)
        guard var result = restore(from: root, includeEnvironment: false) else {
            throw NSError(domain: "BackupCredentialRestore", code: 1)
        }
        for secret in secrets.providers {
            try Task.checkCancellation()
            guard let encoded = secret.apiKeyRing else { continue }
            let count = max(1, decodedRing(encoded)?.keys.count ?? 1)
            let owner = ProviderConfigStore.shared.instance(for: secret.instanceId)
            guard let instance = owner, !instance.providerType.isDomesticSubscription,
                  (secret.providerType == nil || secret.providerType == instance.providerType.rawValue),
                  secret.subscriptionAccounts == nil,
                  secrets.providers.filter({ $0.instanceId == secret.instanceId }).count == 1,
                  ProviderConfigStore.shared.instances.filter({ $0.id == secret.instanceId }).count == 1,
                  let snapshot = decodedRing(encoded) else {
                result.apiKeysInBackup += count
                result.apiKeysFailed += count
                continue
            }
            result.apiKeysInBackup += snapshot.keys.count
            do {
                let outcome = try await ProviderMultiKeyManager.shared.restoreBackupSnapshot(snapshot, for: instance.id)
                if outcome.status == .cancelled { throw CancellationError() }
                result.apiKeysFailed += outcome.failed
                if outcome.status == .failed || outcome.status == .rejected {
                    if outcome.failed == 0 { result.apiKeysFailed += max(1, snapshot.keys.count) }
                    logger.error("[Restore] additional API keys or settings were not verified in storage")
                    continue
                }
                result.apiKeysRestored += outcome.restored
                result.apiKeysKept += outcome.kept
                if outcome.restored > 0, !result.providerIdsWritten.contains(instance.id) {
                    result.providersRestored += 1
                    result.providerIdsWritten.insert(instance.id)
                }
                if outcome.kept > 0 { result.providersSkippedExisting += 1 }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                result.apiKeysFailed += snapshot.keys.count
                logger.error("[Restore] additional API keys could not be saved/read back; not counted as restored")
            }
        }
        return result
    }

    private static func decodedRing(_ encoded: String) -> ProviderMultiKeyManager.BackupSnapshot? {
        guard let data = Data(base64Encoded: encoded) else { return nil }
        return try? JSONDecoder().decode(ProviderMultiKeyManager.BackupSnapshot.self, from: data)
    }

    /// Read `secrets.json` from an unpacked package root and apply it.
    ///
    /// Returns nil when the package carries no credential section at all —
    /// which is the normal case for a "share copy" export (§3.3).
    @MainActor
    static func restore(from root: URL,
                        apiKeyPolicy: BackupAPIKeyRestorePolicy = .useBackup,
                        includeEnvironment: Bool = true) -> Result? {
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
            guard !Task.isCancelled else { break }
            let uniqueSecret = secrets.providers.filter { $0.instanceId == p.instanceId }.count == 1
            let uniqueOwner = ProviderConfigStore.shared.instances.filter { $0.id == p.instanceId }.count == 1
            let sameType = p.providerType == nil || secretType == instance.providerType
            guard uniqueSecret, uniqueOwner, sameType else {
                if p.apiKey != nil { result.recordAPIKey(.failed) }
                continue
            }
            // Official rule: snapshot every local OAuth field before any write,
            // especially before a pasted manual token can mask needs-re-login.
            let local = BackupCredentialPolicy.Local(
                apiKey: nil,
                manualOAuthToken: ProviderKeychainHelper.loadOAuthString(instanceId: p.instanceId, account: "manual-oauth-token"),
                oauthToken: ProviderKeychainHelper.loadRawOAuthToken(instanceId: p.instanceId),
                oauthEmail: ProviderKeychainHelper.loadOAuthString(instanceId: p.instanceId, account: "oauth-email"),
                oauthGcpProject: ProviderKeychainHelper.loadOAuthString(instanceId: p.instanceId, account: "oauth-gcp-project"),
                oauthNeedsReauth: ProviderKeychainHelper.oauthNeedsReauth(instanceId: p.instanceId))
            let incoming = BackupCredentialPolicy.Incoming(apiKey: nil,
                manualOAuthToken: p.manualOAuthToken.flatMap(decodeUsable),
                oauthToken: p.oauthToken.flatMap { Data(base64Encoded: $0) }.flatMap { $0.isEmpty ? nil : $0 },
                oauthEmail: p.oauthEmail.flatMap(decodeUsable),
                oauthGcpProject: p.oauthGcpProject.flatMap(decodeUsable))
            let plan = BackupCredentialPolicy.plan(local: local, backup: incoming)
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
            if let value = plan.manualOAuthToken, !Task.isCancelled {
                ProviderKeychainHelper.saveOAuthString(value, instanceId: p.instanceId, account: "manual-oauth-token")
                wrote = ProviderKeychainHelper.loadOAuthString(instanceId: p.instanceId, account: "manual-oauth-token") == value || wrote
            }
            if let value = plan.oauthToken, !Task.isCancelled {
                ProviderKeychainHelper.saveRawOAuthToken(value, instanceId: p.instanceId)
                wrote = ProviderKeychainHelper.loadRawOAuthToken(instanceId: p.instanceId) == value || wrote
            }
            if let value = plan.oauthEmail, !Task.isCancelled {
                ProviderKeychainHelper.saveOAuthString(value, instanceId: p.instanceId, account: "oauth-email")
                wrote = ProviderKeychainHelper.loadOAuthString(instanceId: p.instanceId, account: "oauth-email") == value || wrote
            }
            if let value = plan.oauthGcpProject, !Task.isCancelled {
                ProviderKeychainHelper.saveOAuthString(value, instanceId: p.instanceId, account: "oauth-gcp-project")
                wrote = ProviderKeychainHelper.loadOAuthString(instanceId: p.instanceId, account: "oauth-gcp-project") == value || wrote
            }
            if plan.keptLocal { result.providersSkippedExisting += 1 }
            if wrote {
                result.providersRestored += 1
                result.providerIdsWritten.insert(p.instanceId)
            }
        }

        for e in secrets.envVars where includeEnvironment {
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

    private static func decodeUsable(_ b64: String) -> String? {
        guard let value = decode(b64), !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return value
    }

    private static func decode(_ b64: String) -> String? {
        guard let data = Data(base64Encoded: b64) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
