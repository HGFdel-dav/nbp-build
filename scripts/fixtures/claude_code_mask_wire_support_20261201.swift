// Offline fixtures only. SDK codecs and production constructors/resolver are
// inserted verbatim by the runner. No URLSession task is created or resumed.
struct LLMModel { let id: String; static let claudeHaiku45 = LLMModel(id:"fixture-model") }
protocol AnthropicService {}
struct FixtureService: AnthropicService {}
struct EagerStreamingHTTPClient { let customUserAgent: String? }
struct DualAuthHTTPClient { let customUserAgent: String? }
// Type-only stand-in: quota is nil in these offline wire cases. No production
// fields or quota behavior are modeled; real constructors remain verbatim.
struct SubscriptionObservation: Sendable {}
struct OAuthHTTPClient {
    init(tokenProvider: @escaping @Sendable () async throws -> String, quotaObservation: SubscriptionObservation? = nil) {}
}
struct ServiceRecord {
    let basePath: String
    let beta: [String]?
    let userAgent: String?
    let auth: String
}
final class FixtureRecords: @unchecked Sendable {
    static let shared = FixtureRecords()
    private let lock = NSLock()
    private var items: [ServiceRecord] = []
    func add(_ value: ServiceRecord) { lock.lock();defer{lock.unlock()};items.append(value) }
    func last() -> ServiceRecord { lock.lock();defer{lock.unlock()};return items.last! }
}
enum AnthropicServiceFactory {
    static func service(apiKey: String, basePath: String, betaHeaders: [String]?, httpClient: EagerStreamingHTTPClient) -> any AnthropicService {
        FixtureRecords.shared.add(.init(basePath:basePath,beta:betaHeaders,userAgent:httpClient.customUserAgent,auth:"api"))
        return FixtureService()
    }
    static func service(apiKey: String, basePath: String, betaHeaders: [String]?, httpClient: DualAuthHTTPClient) -> any AnthropicService {
        FixtureRecords.shared.add(.init(basePath:basePath,beta:betaHeaders,userAgent:httpClient.customUserAgent,auth:"manual"))
        return FixtureService()
    }
    static func service(apiKey: String, basePath: String, betaHeaders: [String]?, httpClient: OAuthHTTPClient) -> any AnthropicService {
        FixtureRecords.shared.add(.init(basePath:basePath,beta:betaHeaders,userAgent:nil,auth:"oauth"))
        return FixtureService()
    }
}
// Empty by default, matching the reported build. Any accidental API-key
// evaluation of the production OAuth static initializer must terminate the test.
enum ProviderCustomizationGenerated {
    static let anthropicOAuthIdentifierPrompt = ProcessInfo.processInfo.arguments.contains("--oauth-configured") ? "fixture-oauth-prefix" : ""
}
struct FixtureEndpoint: Endpoint {
    let base = "https://fixture.invalid"
    let path = "/v1/messages"
}
struct FixtureRequest: Encodable {
    var system: MessageParameter.System?
    let model = "fixture-claude"
    let maxTokens = 16
    let messages: [[String:String]] = [["role":"user","content":"fixture-message"]]
    let tools: [[String:String]] = [["name":"fixture_tool","description":"keep tool unchanged"]]
}
