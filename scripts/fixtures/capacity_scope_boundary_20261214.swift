// Synthetic app boundaries used by the native resume and loop fixtures only.
// Product recovery, task budget, content fingerprint and stop gates are extracted.
// One fixture session: revision changes deliberately change its inference config.
struct FixtureModel: Codable, Sendable, Equatable { var id = "model" }
struct ModelEntry: Codable, Sendable, Equatable {
    var id = "entry"
    var providerInstanceId = "instance"
    var model = FixtureModel()
}
struct ProviderInstance: Codable, Sendable, Equatable { var id = "instance" }
struct FixtureInference: Codable, Sendable { var revision: UInt }
struct FixtureFolder { var folderId = "fixture"; var configuration = "default" }
@MainActor final class ProviderMultiKeyManager {
    struct CredentialSnapshot: Sendable {
        var instanceId: String
        var revision: UInt
    }
    static let shared = ProviderMultiKeyManager()
    func snapshot(_ id: String) -> CredentialSnapshot {
        CredentialSnapshot(instanceId: id, revision: ProviderConfigStore.shared.authRevision)
    }
    func currentCredentialSnapshotAsync(for id: String) async -> CredentialSnapshot? { snapshot(id) }
    func isCurrentCredentialSnapshot(_ value: CredentialSnapshot, for id: String) -> Bool {
        value.instanceId == id && value.revision == ProviderConfigStore.shared.authRevision
    }
}
@MainActor enum SkillStore {
    static var shared: Self { Self.fixture }
    case fixture
    func skillPromptFragment(for session: String) -> String? { "fixture skill" }
}
@MainActor enum MCPStore {
    static var shared: Self { Self.fixture }
    case fixture
    func systemPromptSnippet(for session: String) -> String? { "fixture tools" }
}
@MainActor enum ProviderChatAPI {
    static func fingerprint(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
