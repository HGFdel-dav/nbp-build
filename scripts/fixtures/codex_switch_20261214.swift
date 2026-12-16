// Exact production CODEX/LEGACY/HELPER slots. Everything else is a synthetic
// settings/credential/transport boundary: no Keychain, network or model request.
import Foundation
import CryptoKit
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum FixtureStorage {
    static let name = "CodexSwitchFixture." + UUID().uuidString
    static var defaults: UserDefaults { UserDefaults(suiteName: name)! }
}
struct AppLogger: Sendable {
    init(category: String) {}
    func info(_ text: String) {}
}

/* LEGACY */
/* GENERIC */
/* ADMISSION */
/* CODEX */

struct FixtureModel { var id = "fixture-model" }
struct FixtureInstance { var isEnabled = true; var codexClientMask = true; var material = "fixture-config" }
@MainActor final class ProviderConfigStore {
    static let shared = ProviderConfigStore()
    var authRevision: UInt = 1
    var value = FixtureInstance()
    func instance(for id: String) -> FixtureInstance? { id == "fixture-provider" ? value : nil }
}
@MainActor enum ProviderChatAPI {
    static func instanceConfiguration(_ instance: FixtureInstance) -> String { instance.material }
}
final class ProviderMultiKeyManager: @unchecked Sendable {
    static let shared = ProviderMultiKeyManager()
    struct CredentialSnapshot { var keys: Set<String>; var revision: Int }
    var keys: Set<String> = ["fixture-key"]
    var revision = 1
    func primaryKeyEpoch(for id: String) -> Int { revision }
    func currentCredentialSnapshotAsync(for id: String) async -> CredentialSnapshot? {
        await Task.yield(); return CredentialSnapshot(keys: keys, revision: revision)
    }
    func isCurrentCredentialSnapshot(_ value: CredentialSnapshot, for id: String) -> Bool { value.revision == revision }
}
final class FixtureBudget: @unchecked Sendable { let codexCompatibilityTurnId = UUID().uuidString.lowercased() }
final class ProviderTurnRun: @unchecked Sendable {
    @TaskLocal static var current: ProviderTurnRun?
    var sessionForTrace: String? = "fixture-session"
    let taskBudget = FixtureBudget()
    var owns = true, events = false
    @MainActor func ownsTurn() async -> Bool { owns }
    func hasStreamEvents() -> Bool { events }
}
@MainActor final class FixtureContext {
    var valid = true
    func validate() async -> Bool { valid }
}
final class ProviderFixture: @unchecked Sendable {
    enum AuthMode { case apiKey(String), oauth }
    var authMode = AuthMode.apiKey("fixture-key")
    var codexClientMask = true, isAzure = false, isOAuth = false, appendV1Suffix = true
    var providerInstanceId: String? = "fixture-provider"
    var customBaseURL: String? = "https://fixture.invalid"
    var model = FixtureModel()
    var credentialResourceIdentity: String? = "fixture-key-resource"
    var extraHeaders = ["User-Agent":"fixture-custom-ua"]
    var overrideExtraBody = [String: Any](), chatExtraBody = [String: Any]()
    var perRequestHeaders: (([String: Any]) -> [String: String])?
    var responsesCompatibilityMode: String?
    var responsesCompatibilityConfiguration: String? = "fixture-config"
    var codexCompatibilityConfiguration: String? = "fixture-cache-config"
    var codexCompatibilityEligible = true
    var codexCompatibilitySessionResolver: (@Sendable () -> String?)?
    var chatAPIContext: FixtureContext?, turnCompactionContext: FixtureContext?
/* HELPERS */
    func start() -> CodexClientCompatibility.Request? { makeCodexCompatibilityRequest(isResponsesAPI: true, isCodexOAuth: false) }
    func valid(_ state: CodexClientCompatibility.Request, before: Bool) async -> Bool {
        await codexCompatibilityIsCurrent(state, beforeOutput: before)
    }
    func wire(_ original: [String: Any], state: CodexClientCompatibility.Request?) -> ([String: Any], [String: String]) {
        var body = original
        var headers = extraHeaders
        if shouldApplyCodexClientMask(isResponsesAPI: true, isCodexOAuth: false) {
            for (k, v) in applyCodexClientMask(to: &body, streaming: true, request: state) { headers[k] = v }
        }
        return (body, headers)
    }
}
@MainActor @main struct NativeSwitch {
    static var assertions = 0
    static func check(_ value: Bool, _ label: String) { assertions += 1; precondition(value, label) }
    static func json(_ object: [String: Any]) -> String { String(data: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), encoding: .utf8)! }
    static func main() async {
        defer { FixtureStorage.defaults.removePersistentDomain(forName: FixtureStorage.name) }
        let denied = #"{"error":{"code":"client_not_allowed","type":"permission_error","message":"interactive clients only; no Batch/SDK"}}"#
        let raw: [String: Any] = ["model":"fixture-model","input":[["role":"user","content":"fixture text"]],"tools":[["name":"fixture_tool"]],"instructions":"fixture instruction","store":false,"prompt_cache_key":"fixture-affinity"]
        check(CodexClientCompatibility.Request(scope:nil, mode:nil).profile == .interactive, "new original switch defaults to latest interactive")
        let p = ProviderFixture()
        let old = p.start()!
        check(old.profile == .legacy, "existing switch starts with legacy")
        let (before, headers) = p.wire(raw, state: old)
        let (_, context) = old.prepare(providerId: "fixture-provider", body: raw, session: nil)
        check(json(before) == json(context.capture.apply(to: raw)) && headers["User-Agent"] == CodexClientMask.userAgent, "legacy exact behavior")
        check(old.correct(status:403, body:denied, allowed:true) && old.profile == .interactive, "one explicit admission correction")
        let (after, modern) = p.wire(raw, state: old)
        check(!old.correct(status:403, body:denied, allowed:true) && old.attempts == 1, "no retry loop")
        check(modern["User-Agent"]?.hasPrefix("codex_cli_rs/0.177.4") == true && modern["originator"] == "codex_cli_rs", "released interactive headers")
        check(modern["x-codex-installation-id"] == headers["x-codex-installation-id"] && modern["x-client-request-id"] == headers["x-client-request-id"], "correction does not rotate identity")
        check(after["prompt_cache_key"] as? String == "fixture-affinity", "existing cache key preserved")
        for field in ["input","tools","instructions","model"] { check(json([field:after[field]!]) == json([field:raw[field]!]), "user data untouched: " + field) }
        let metadata = (after["client_metadata"] as! [String:String])["x-codex-turn-metadata"]!
        check(!metadata.contains("seccomp") && !metadata.contains("sandbox") && !metadata.contains("\"exec\""), "no false security or batch declarations")
        let saved = CodexClientCompatibility.History.shared
        let protected = ProviderFixture(); protected.customBaseURL = "https://protected.invalid"
        let existing = protected.start()!
        check(existing.profile == .legacy && existing.remember(complete:true, allowed:true), "known-good old site recorded")
        protected.responsesCompatibilityMode = CodexClientCompatibility.interactiveMode
        check(protected.start()!.profile == .legacy, "toggle change does not override a successful old site")
        check(!old.remember(complete:false, allowed:true), "200 alone is not proof")
        check(!old.remember(complete:true, allowed:false), "cancelled/changed scope is not proof")
        check(old.remember(complete:true, allowed:true), "exact saved profile readback")
        check(p.start()!.profile == .interactive, "new provider request consumes saved profile")
        p.customBaseURL = "https://other.invalid"
        check(p.start()!.profile == .legacy, "different provider origin does not inherit")
        p.customBaseURL = "https://fixture.invalid"
        check(await p.valid(old, before:true), "current snapshot can send")
        ProviderConfigStore.shared.value.codexClientMask = false
        check(!(await p.valid(old, before:true)), "closing original switch revokes")
        ProviderConfigStore.shared.value.codexClientMask = true
        ProviderMultiKeyManager.shared.keys = ["other-fixture-key"]
        check(!(await p.valid(old, before:true)), "removed key cannot replay")
        ProviderMultiKeyManager.shared.keys = ["fixture-key"]
        ProviderConfigStore.shared.value.material = "changed-config"
        check(!(await p.valid(old, before:true)), "configuration changed")
        ProviderConfigStore.shared.value.material = "fixture-config"
        let run = ProviderTurnRun()
        await ProviderTurnRun.$current.withValue(run) {
            let state = p.start()!
            let first = p.wire(raw, state: state)
            let second = p.wire(raw, state: state)
            check(first.1 == second.1, "one request uses one stable context")
            let cm = first.0["client_metadata"] as! [String:String]
            check(cm["session_id"] == "fixture-session" && cm["turn_id"] == run.taskBudget.codexCompatibilityTurnId, "real session and user task")
            run.events = true
            check(!(await p.valid(state, before:true)), "events forbid automatic replay")
            run.events = false; run.owns = false
            check(!(await p.valid(state, before:true)), "Stop/owner loss forbids replay")
        }
        p.codexClientMask = false
        check(p.start() == nil, "closed original switch does not apply a profile")
        let closed = p.wire(raw, state:nil)
        check(json(closed.0) == json(raw) && closed.1["User-Agent"] == "fixture-custom-ua", "OFF preserves request and custom UA")
        p.codexClientMask = true
        check(p.start()!.profile == .interactive, "ON reads back previous success")
        p.codexCompatibilityEligible = false
        check(p.start() == nil, "legacy manual-token path not forced through API-key matching")
        check(p.wire(raw, state:nil).1["User-Agent"] == CodexClientMask.userAgent, "legacy fallback remains intact for unsupported callers")
        p.codexCompatibilityEligible = true
        let good: [String: Any] = ["status":"completed", "error":NSNull(), "output":[["type":"message","status":"completed","content":[["type":"output_text","text":"fixture response"]]]]]
        check(CodexClientCompatibility.completedResponse(good), "complete text response is proof")
        var partial = good; partial["status"] = "incomplete"
        check(!CodexClientCompatibility.completedResponse(partial), "partial not success")
        var reason = good; reason["output"] = [["type":"reasoning","status":"completed"]]
        check(!CodexClientCompatibility.completedResponse(reason), "reasoning alone not success")
        var refusal = good; refusal["output"] = [["type":"message","content":[["type":"refusal","refusal":"fixture denied"]]]]
        check(!CodexClientCompatibility.completedResponse(refusal), "refusal not success")
        let tool: [String: Any] = ["type":"function_call","status":"completed","call_id":"fixture-call","name":"fixture_tool","arguments":"{}"]
        var tools = good; tools["output"] = [tool]
        check(CodexClientCompatibility.completedResponse(tools), "completed parsed tool is wire proof only")
        tools["output"] = [tool,tool]
        check(!CodexClientCompatibility.completedResponse(tools), "duplicate tool IDs not success")
        var proof = CodexClientCompatibility.StreamProof()
        proof.observe("data: " + json(["type":"response.completed","response":good]))
        check(proof.isComplete, "complete final event required")
        proof.observe("data: {\"type\":\"response.incomplete\"}")
        check(!proof.isComplete, "late incomplete invalidates proof")
        check(CodexClientCompatibility.alternative(.interactive, status:403, body:denied, attempts:0, emittedEvents:false, enabled:true) == nil, "do not blindly turn TUI back into exec")
        check(CodexClientCompatibility.alternative(.legacy, status:403, body:denied, attempts:0, emittedEvents:true, enabled:true) == nil, "no retry after output")
        check(CodexClientCompatibility.alternative(.legacy, status:403, body:denied, attempts:0, emittedEvents:false, enabled:false) == nil, "no retry when off")
        check(CodexClientCompatibility.alternative(.legacy, status:503, body:denied, attempts:0, emittedEvents:false, enabled:true) == nil, "ordinary transient failure not profile mismatch")
        let oneCorrection = CodexClientCompatibility.Request(scope:nil, mode:nil)
        let oldRequired = #"{"error":{"code":"client_not_allowed","required_originator":"codex_exec"}}"#
        check(oneCorrection.correct(status:403, body:oldRequired, allowed:true), "explicit old-client requirement can choose old capture")
        check(!oneCorrection.correct(status:403, body:denied, allowed:true), "a second rejection never buys another correction")
        let versioned = ProviderFixture(); versioned.customBaseURL = "https://versioned.invalid"
        let versionScope = versioned.start()!.scope!
        check(saved.remember(.interactive, scope:versionScope, complete:true, cancelled:false, version:"0.177.3"), "saved exact working version")
        let keepVersion = versioned.start()!
        check(keepVersion.version == "0.177.3", "do not upgrade a working site without rejection")
        check(versioned.wire(raw, state:keepVersion).1["User-Agent"]?.hasPrefix("codex_cli_rs/0.177.3") == true, "actual header uses recorded version")
        check(keepVersion.correct(status:403, body:denied, allowed:true) && keepVersion.version == "0.177.4", "explicit refusal permits newest supported version")
        check(!keepVersion.correct(status:403, body:denied, allowed:true), "no second version correction")
        check(CodexClientCompatibility.userAgent(osVersion:"版本15.5\n").utf8.allSatisfy { (32...126).contains($0) }, "invalid header characters cannot leak into transport")
        let tuiRequest = CodexClientCompatibility.Request(scope:nil, mode:nil)
        let tuiAllowed = #"{"error":{"code":"client_not_allowed","message":"Only latest Codex Desktop/TUI/VSCode clients; no codex exec or Batch/SDK"}}"#
        check(tuiRequest.correct(status:403, body:tuiAllowed, allowed:true) && tuiRequest.profile == .tui, "actual admission notice selects supported TUI")
        let tuiWire = p.wire(raw, state:tuiRequest)
        check(tuiWire.1["User-Agent"]?.hasPrefix("codex-tui/0.177.4") == true && tuiWire.1["originator"] == "codex-tui", "TUI selected by notice is actually sent")
        check(!tuiRequest.correct(status:403, body:tuiAllowed, allowed:true), "TUI cannot buy another correction")
        let unknownRequired = #"{"error":{"code":"client_not_allowed","required_originator":"unknown-client"}}"#
        check(!CodexClientCompatibility.Request(scope:nil, mode:nil).correct(status:403, body:unknownRequired, allowed:true), "unknown server text never becomes a header")
        check(CodexClientCompatibility.modeAfterToggle(wasEnabled:true, mode:nil, enabled:false) == "legacy", "old working toggle first close preserves profile")
        check(CodexClientCompatibility.modeAfterToggle(wasEnabled:false, mode:"legacy", enabled:true) == "legacy", "reopening old toggle keeps old way")
        check(CodexClientCompatibility.modeAfterToggle(wasEnabled:false, mode:nil, enabled:true) == CodexClientCompatibility.interactiveMode, "first new enable uses latest")
        let ordinary = ProviderFixture()
        ordinary.responsesCompatibilityMode = CodexClientCompatibility.interactiveMode
        ordinary.codexCompatibilitySessionResolver = { "conversation-a" }
        let ordinary1 = ordinary.wire(raw, state:ordinary.start()!)
        let ordinary2 = ordinary.wire(raw, state:ordinary.start()!)
        check(ordinary1.0["prompt_cache_key"] as? String == ordinary2.0["prompt_cache_key"] as? String, "ordinary chat keeps cache identity across different requests")
        check(ordinary1.1["thread-id"] == "conversation-a", "ordinary provider uses the live conversation resolver")
        ordinary.codexCompatibilitySessionResolver = { "conversation-b" }
        check(ordinary.wire(raw, state:ordinary.start()!).1["thread-id"] == "conversation-b", "draft or conversation switch reads new identity, not captured old one")
        let cancelled = Task { () -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            return await p.valid(old, before:true)
        }
        check(!(await cancelled.value), "cancellation before request denies send")
        check(assertions == 64, "all native regression assertions ran")
        print("CODEX_SWITCH_NATIVE_PASS assertions=\(assertions); Foundation fixture, NOT device or live Keyruo proof")
    }
}
