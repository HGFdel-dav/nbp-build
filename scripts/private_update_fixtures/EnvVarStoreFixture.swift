// HOST FIXTURE ONLY. Never add this file to the app target.
import Foundation
@MainActor final class EnvVarStore {
    struct Entry { let id: String; let key: String }
    static let shared = EnvVarStore()
    var entries: [Entry] = []
    func isEnabled(id: String) -> Bool { false }
    func value(forKey key: String) -> String? { nil }
}
