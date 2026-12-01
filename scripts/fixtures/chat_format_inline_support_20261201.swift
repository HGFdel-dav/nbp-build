// Synthetic fixture types. No keys, URLSession, Keychain or real storage.
import Foundation

enum TestProviderType: Equatable { case openAI, openAIResponses, anthropic, workBuddy }
enum TestCredentialType: Equatable { case apiKey, oauth }
struct ProviderInstance: Equatable {
    var id: String
    var providerType: TestProviderType = .openAIResponses
    var credentialType: TestCredentialType = .apiKey
    var chatAPIFormatMode: ProviderChatAPIMode? = nil
    var label = "initial"
    var customBaseURL = "https://fixture.invalid"
    var customUserAgent = "fixture-agent"
    var appendV1Suffix = true
    var codexClientMask = true
    var azureMode = false
    var imageEndpointResolved = "fixture-cache"
    var isEnabled = true
}
@MainActor enum FormatFixtureLog { static var lines: [String] = [] }
@MainActor struct AppLogger {
    let category: String
    func info(_ message: String) { FormatFixtureLog.lines.append(message) }
}
@MainActor final class FormatFixtureStore {
    var rows: [String:ProviderInstance] = [:]
    var writes = 0
    var invalidations = 0
    var afterWrite: (@MainActor () -> Void)?
    func instance(for id: String) -> ProviderInstance? { rows[id] }
    func updateInstance(_ value: ProviderInstance) {
        writes += 1
        invalidations += 1
        rows[value.id] = value
        afterWrite?()
    }
}
