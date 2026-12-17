import Foundation

/// The API-key choice is deliberately separate from every OAuth policy.
/// Adapted from public BackupCredentialPolicy's pure plan/equality check;
/// unlike that policy, overwriting is opt-in and blank values never clear keys.
enum BackupAPIKeyRestorePolicy: String, Codable, CaseIterable, Sendable {
    case keepCurrent, useBackup

    enum Plan: Equatable, Sendable {
        case noIncoming
        case keep
        case write(String)
    }

    enum Outcome: Equatable, Sendable {
        case noIncoming
        case restored
        case kept
        case failed
    }

    private static func usable(_ incoming: String?) -> String? {
        guard let incoming,
              !incoming.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        // Validate blankness only; never trim or otherwise alter the saved key.
        return incoming
    }

    /// `keepCurrent` is retained only for reading/testing the former internal
    /// policy. The restore flow no longer exposes a bespoke choice and always
    /// uses `.useBackup`, matching the official BackupCredentialPolicy below.
    func plan(incoming: String?, local: String?) -> Plan {
        guard let incoming = Self.usable(incoming) else { return .noIncoming }
        if self == .keepCurrent, local != nil { return .keep }
        let official = BackupCredentialPolicy.plan(local: .init(apiKey: local,
            manualOAuthToken: nil, oauthToken: nil, oauthEmail: nil,
            oauthGcpProject: nil, oauthNeedsReauth: false),
            backup: .init(apiKey: incoming, manualOAuthToken: nil,
                oauthToken: nil, oauthEmail: nil, oauthGcpProject: nil))
        if let value = official.apiKey { return .write(value) }
        return .keep
    }

    /// Synchronous, injected effects. A void-returning save is NOT evidence of
    /// success: only an identical load after saving earns a restored outcome.
    /// No incoming value means no reads or writes. No credential is logged here.
    func restore(incoming: String?, load: () -> String?,
                 save: (String) throws -> Void) -> Outcome {
        guard let incoming = Self.usable(incoming) else { return .noIncoming }
        switch plan(incoming: incoming, local: load()) {
        case .noIncoming: return .noIncoming
        case .keep: return .kept
        case .write(let value):
            do { try save(value) }
            catch { return .failed }
            return load() == value ? .restored : .failed
        }
    }
}

// BEGIN BackupCredentialPolicy
/// [T-b01-restore-merge] Which provider credentials a restore writes (owner
/// decision 2026-10-15, same rule on Android).
///
///   API-key class  `apiKey`, `manualOAuthToken` (a pasted token that never
///                  refreshes): the backup's value replaces this device's.
///   OAuth class    `oauthToken` with the `oauthEmail` / `oauthGcpProject`
///                  that describe the same login: replaced by the backup's
///                  ONLY when this device has no OAuth token or its token is
///                  marked as needing re-login. Otherwise this device's login
///                  is kept as a whole, and an OAuth field this device lacks is
///                  filled from the backup.
///
/// "Needs re-login" is `ProviderKeychainHelper.oauthNeedsReauth`, set only when
/// the token endpoint REJECTED a refresh. A token that expired while offline,
/// or whose refresh failed on the network, is not marked - it is kept, and the
/// user may still have to sign in again.
enum BackupCredentialPolicy {
    struct Local {
        var apiKey: String?
        var manualOAuthToken: String?
        var oauthToken: Data?
        var oauthEmail: String?
        var oauthGcpProject: String?
        var oauthNeedsReauth: Bool
    }

    struct Incoming {
        var apiKey: String?
        var manualOAuthToken: String?
        var oauthToken: Data?
        var oauthEmail: String?
        var oauthGcpProject: String?
    }

    /// Values to write; nil = leave this device's value alone.
    struct Plan: Equatable {
        var apiKey: String?
        var manualOAuthToken: String?
        var oauthToken: Data?
        var oauthEmail: String?
        var oauthGcpProject: String?
        /// The backup carried a credential this device already had and kept
        /// (identical, or a valid OAuth login).
        var keptLocal = false
        var keptLocalOAuth = false

        var wroteAny: Bool {
            apiKey != nil || manualOAuthToken != nil || oauthToken != nil
                || oauthEmail != nil || oauthGcpProject != nil
        }
    }

    static func plan(local: Local, backup: Incoming) -> Plan {
        var plan = Plan()
        // API-key class: the backup wins. Skip a write that changes nothing.
        if let v = backup.apiKey {
            if v != local.apiKey { plan.apiKey = v } else { plan.keptLocal = true }
        }
        if let v = backup.manualOAuthToken {
            if v != local.manualOAuthToken { plan.manualOAuthToken = v } else { plan.keptLocal = true }
        }

        // OAuth class: the backup's login replaces this device's only when
        // this device has none, or has one the provider rejected.
        let replaceLogin = local.oauthToken == nil || local.oauthNeedsReauth
        func oauth(_ b: String?, _ l: String?) -> String? {
            guard let b else { return nil }
            if replaceLogin { return b != l ? b : nil }
            return l == nil ? b : nil
        }
        if let t = backup.oauthToken {
            if replaceLogin, t != local.oauthToken {
                plan.oauthToken = t
            } else if !replaceLogin {
                plan.keptLocalOAuth = true
                plan.keptLocal = true
            }
        }
        plan.oauthEmail = oauth(backup.oauthEmail, local.oauthEmail)
        plan.oauthGcpProject = oauth(backup.oauthGcpProject, local.oauthGcpProject)
        return plan
    }
}
// END BackupCredentialPolicy
