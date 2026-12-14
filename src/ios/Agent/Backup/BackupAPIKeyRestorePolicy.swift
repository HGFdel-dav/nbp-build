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

    /// Pure selection: an empty-but-present local item is still a local item.
    func plan(incoming: String?, local: String?) -> Plan {
        guard let incoming = Self.usable(incoming) else { return .noIncoming }
        guard let local else { return .write(incoming) }
        if self == .keepCurrent || local == incoming { return .keep }
        return .write(incoming)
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
