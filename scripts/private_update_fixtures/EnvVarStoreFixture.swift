// HOST FIXTURE ONLY. Never add this file to the app target. Synthetic values only.
import Foundation
@MainActor final class EnvVarStore {
    struct Entry { let id: String; let key: String }
    static let shared = EnvVarStore()
    var entries: [Entry] = []
    var enabledIDs: Set<String> = []
    var values: [String: String] = [:]
    var reads = 0
    func isEnabled(id: String) -> Bool { enabledIDs.contains(id) }
    func value(forKey key: String) -> String? { reads += 1; return values[key] }
    func configure(ids: [String] = ["fixture-entry"], enabled: Bool = true,
                   token: String? = "fixture-not-a-github-secret", revision: String = UUID().uuidString) {
        entries = ids.map { Entry(id: $0, key: "GITHUB_TOKEN") }
        enabledIDs = enabled ? Set(ids) : []
        values = token.map { ["GITHUB_TOKEN": $0] } ?? [:]
        UserDefaults.standard.setVolatileDomain(["envvar.private-update.revision.v1": revision], forName: UserDefaults.argumentDomain)
    }
}
