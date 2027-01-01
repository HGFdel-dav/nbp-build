import Foundation
import CoreFoundation
import CryptoKit
import os.log

private let logger = AppLogger(category: "OpenAIProvider")

/// Strips a trailing "/v1" segment (with or without trailing slash) from a
/// base URL. Used when the caller will explicitly append "/v1/<endpoint>"
/// itself — without this, a user-supplied base like "https://api.x.com/v1/"
/// would produce "/v1/v1/<endpoint>". Slash normalization is delegated to
/// `URLBuilding.join`.
private func stripV1Suffix(_ base: String) -> String {
    var s = base
    while s.hasSuffix("/") { s = String(s.dropLast()) }
    if s.hasSuffix("/v1") { s = String(s.dropLast(3)) }
    return s
}

/// Resolve the base URL for an endpoint. When `appendV1` is true, the caller
/// will tack on "/v1/<endpoint>" via `URLBuilding.join`, so we must drop any
/// existing trailing "/v1" first. When `appendV1` is false, the user is
/// managing the full path themselves (e.g. base already ends in `/v1`) — return
/// it verbatim so `URLBuilding.join(base, "/chat/completions")` lands on
/// `<base>/chat/completions`.
private func resolvedAPIBase(_ base: String, appendV1: Bool) -> String {
    appendV1 ? stripV1Suffix(base) : base
}

/// URLSession with a long read timeout for SSE streaming.
/// URLSession.shared uses a 60-second timeoutIntervalForRequest which can kill
/// long-running streams (e.g. large file_write generation). This session gives
/// the server 10 minutes of idle time before timing out.
///
/// [T-ios-stream-connection-reuse] Used by the NON-STREAMING calls only
/// (image generation, model listing, image download). Those complete inside a
/// single `data(for:)` await, so a shared pool is exactly right for them:
/// they benefit from connection reuse and never sit idle holding a stream
/// open. The SSE streaming path deliberately does NOT use this session — see
/// `makeStreamingSession()`.
private let streamingSession: URLSession = {
    let config = URLSessionConfiguration.default
    config.timeoutIntervalForRequest = 600  // 10 minutes
    let session = URLSession(configuration: config)
    // Evict this session's pooled (possibly stale) connections on network
    // transitions — see LLMSessionRegistry / Android #740.
    LLMSessionRegistry.shared.register(session)
    return session
}()

/// [T-ios-stream-connection-reuse] A FRESH session for one SSE stream, torn
/// down when that stream ends.
///
/// Why per-request rather than the shared pool above: the shared session is a
/// process-level singleton, so its pooled HTTP/2 connections to the provider
/// survive for as long as the app runs — observed on device holding a single
/// connection open for 20+ minutes while backgrounded. HTTP/2 multiplexes
/// streams over one connection, so when a relay silently drops or wedges the
/// stream carrying our request, the socket stays healthy and CFNetwork has
/// nothing to report: the read simply never produces another byte. That is
/// exactly the shape of the 2026-08-18 22:11 field stall — connection
/// established normally (1.87s), 47 events inside the first 50ms, then 120.0s
/// of perfect silence with no transport-level error at all.
///
/// URLSession exposes no per-request "don't reuse" switch (HTTP/2 forbids the
/// `Connection` header, and there is no pool-age API), so the only way to
/// guarantee a stream never inherits a stale multiplexed connection is to give
/// it its own session and invalidate that session when the stream finishes.
///
/// This mirrors what the Anthropic path already does in practice: SwiftAnthropic
/// routes through a `URLProtocol`, which Foundation instantiates once PER
/// REQUEST, and each instance lazily creates its own inner `URLSession`. There
/// the per-request session is a side effect of needing to rewrite auth headers
/// on a SDK whose request type is module-internal; here we own the code, so we
/// get the same connection behaviour directly, without the interception layer.
///
/// Deliberately NOT registered with `LLMSessionRegistry`: that registry exists
/// to evict long-lived pooled connections on network-interface changes, and a
/// session that lives for exactly one stream has nothing to evict.
private final class ChatAPINoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil) // Auto-negotiation never forwards credentials to a redirect.
    }
}
private func makeStreamingSession(rejectRedirects: Bool = false) -> URLSession {
    let config = URLSessionConfiguration.default
    config.timeoutIntervalForRequest = 600  // 10 minutes — matches the shared session
    // One stream per session, so there is no second connection to pool.
    config.httpMaximumConnectionsPerHost = 1
    if rejectRedirects { return URLSession(configuration: config, delegate: ChatAPINoRedirect(), delegateQueue: nil) }
    return URLSession(configuration: config)
}

// BEGIN COMPACT NETWORK TRACE (also extracted verbatim by the native fixture)
/// One summary stream only. No payload/header/error text is retained. Calls are
/// bounded (start, headers, first data event, optional cancel, end), not per chunk.
private final class CompactSummaryNetworkState: @unchecked Sendable {
    private let trace: CompactLifecycleTrace
    private let lock = NSLock()
    private let started = ProcessInfo.processInfo.systemUptime
    private var fields: [String: String]
    private var counts: [String: Int] = [
        "events": 0, "text_events": 0, "text_chars": 0, "reasoning_events": 0,
        "usage_events": 0, "unknown_events": 0, "malformed_events": 0, "bytes": 0
    ]
    private var ended = false
    private var headersSeen = false
    private var finish = "eof"

    init(trace: CompactLifecycleTrace, route: String, providerHash: String, modelHash: String) {
        self.trace = trace
        fields = ["purpose": "compact_summary", "route": route,
                  "network": String(trace.nextNetwork()),
                  "provider_hash": providerHash, "model_hash": modelHash,
                  "http": "none", "request_hash": "none"]
        trace.event("network_start", fields)
    }

    private func increment(_ key: String, by amount: Int = 1) {
        let old = counts[key, default: 0]
        counts[key] = old + min(max(0, amount), Int.max - old)
    }

    /// AsyncBytes.lines strips separators: bytes counts decoded UTF-8 line
    /// bytes (including non-data lines), NOT transport/compressed wire bytes.
    func line(_ line: String) {
        lock.lock(); defer { lock.unlock() }
        guard !ended else { return }
        increment("bytes", by: line.utf8.count)
    }

    func headers(_ response: URLResponse) {
        lock.lock(); defer { lock.unlock() }
        guard !ended, !headersSeen else { return }
        headersSeen = true
        let http = response as? HTTPURLResponse
        fields["http"] = String(http?.statusCode ?? -1)
        // Exact, case-insensitive HTTP field lookup only; never body IDs or
        // wildcard header matching. Missing/empty IDs produce the literal none.
        let requestID = ["x-request-id", "request-id", "openai-request-id", "x-ms-request-id"]
            .lazy.compactMap { http?.value(forHTTPHeaderField: $0) }.first { !$0.isEmpty }
        fields["request_hash"] = requestID.map { CompactLifecycleTrace.fingerprint($0) } ?? "none"
        trace.event("network_headers", fields)
    }

    private func beginEvent() {
        if counts["events"] == 0 { trace.event("network_first_event", fields) }
        increment("events")
    }

    private func noteFinish(_ candidate: String) {
        // Preserve explicit length/refusal/incomplete through a subsequent
        // [DONE] or EOF. Only finite local labels can reach the trace.
        let priority = ["eof": 0, "done": 1, "other": 2, "stop": 2,
                        "tool_calls": 2, "completed": 2, "incomplete": 3,
                        "length": 4, "refusal": 4, "error": 5]
        if priority[candidate, default: 0] > priority[finish, default: 0] { finish = candidate }
    }

    func done() {
        lock.lock(); defer { lock.unlock() }
        guard !ended else { return }
        beginEvent(); noteFinish("done")
    }

    func malformed() {
        lock.lock(); defer { lock.unlock() }
        guard !ended else { return }
        beginEvent(); increment("malformed_events")
    }

    /// Text/usage come ONLY from the existing real parsers. Reasoning is
    /// classified for counts, never returned as text and never retained.
    func event(_ event: [String: Any], text: String?, usage: Bool, useChat: Bool) {
        lock.lock(); defer { lock.unlock() }
        guard !ended else { return }
        beginEvent()
        var known = false
        if let text {
            increment("text_events"); increment("text_chars", by: text.count); known = true
        }
        if usage { increment("usage_events"); known = true }
        if event["error"] != nil { noteFinish("error"); known = true }
        if useChat {
            let first = (event["choices"] as? [[String: Any]])?.first
            let delta = first?["delta"] as? [String: Any]
            if delta?["reasoning_content"] != nil || delta?["reasoning"] != nil || delta?["reasoning_text"] != nil {
                increment("reasoning_events"); known = true
            }
            if let refusal = delta?["refusal"] as? String, !refusal.isEmpty {
                noteFinish("refusal"); known = true
            }
            if let reason = first?["finish_reason"] as? String {
                switch reason {
                case "stop": noteFinish("stop")
                case "length": noteFinish("length")
                case "content_filter": noteFinish("refusal")
                case "tool_calls", "function_call": noteFinish("tool_calls")
                default: noteFinish("other")
                }
                known = true
            }
            if delta?["role"] != nil || delta?["tool_calls"] != nil { known = true }
        } else {
            let type = event["type"] as? String ?? ""
            let itemType = (event["item"] as? [String: Any])?["type"] as? String
            if type.hasPrefix("response.reasoning") || itemType == "reasoning" {
                increment("reasoning_events"); known = true
            }
            switch type {
            case "response.completed": noteFinish("completed"); known = true
            case "response.incomplete":
                let response = event["response"] as? [String: Any]
                let details = response?["incomplete_details"] as? [String: Any]
                switch details?["reason"] as? String {
                case "max_output_tokens": noteFinish("length")
                case "content_filter": noteFinish("refusal")
                default: noteFinish("incomplete")
                }
                known = true
            case "response.refusal.delta", "response.refusal.done": noteFinish("refusal"); known = true
            case "response.failed", "error": noteFinish("error"); known = true
            case "response.created", "response.in_progress", "response.output_item.added", "response.output_item.done",
                 "response.content_part.added", "response.content_part.done", "response.output_text.done": known = true
            default: break
            }
        }
        if !known { increment("unknown_events") }
    }

    func end(error: Error? = nil, cancelled: Bool = false) {
        lock.lock(); defer { lock.unlock() }
        guard !ended else { return }
        ended = true
        let nsError = error.map { $0 as NSError }
        let isCancellation = cancelled || error is CancellationError ||
            (nsError?.domain == NSURLErrorDomain && nsError?.code == NSURLErrorCancelled)
        if isCancellation {
            finish = "cancel"
            trace.event("network_cancel", fields)
            trace.cancel("network_cancel") // transport/consumer, NOT presumed user intent
        } else if error != nil {
            finish = "error"
        }
        var final = fields
        for (key, value) in counts { final[key] = String(value) }
        final["finish"] = finish
        final["elapsed_ms"] = String(Int(max(0, ProcessInfo.processInfo.systemUptime - started) * 1000))
        final["error_domain_hash"] = nsError.map { CompactLifecycleTrace.fingerprint($0.domain) } ?? "none"
        final["error_code"] = nsError.map { String($0.code) } ?? "none"
        trace.event("network_end", final)
    }
}
// END COMPACT NETWORK TRACE

// BEGIN COMPACT SUMMARY ASSEMBLER
/// Summary-only SSE compatibility. Final snapshots add only an unseen suffix;
/// reasoning/tools are never promoted into summary text. No new HTTP request.
private struct CompactSummaryStreamAssembler {
    private struct Part { var text = ""; var sealed = false }
    private var parts: [String:Part] = [:]
    private var order: [String] = []
    private var terminal: String?
    private var protocolDone = false
    private var failed = false
    private var characters = 0
    private var utf8Bytes = 0
    private let maxBytes = 2 * 1024 * 1024
    var reachedTerminal: Bool { terminal != nil }

    private mutating func append(_ text: String, key: String, snapshot: Bool) throws -> String {
        guard !failed, key.utf8.count <= 80 else { throw CompactSummaryFailure.invalidResponse }
        if parts[key] == nil {
            guard parts.count < 256 else { throw CompactSummaryFailure.invalidResponse }
            parts[key] = Part(); order.append(key)
        }
        var part = parts[key]!
        let suffix: String
        if snapshot {
            guard text.hasPrefix(part.text) else { failed = true; throw CompactSummaryFailure.invalidResponse }
            suffix = String(text.dropFirst(part.text.count))
        } else {
            guard !part.sealed, terminal == nil else { failed = true; throw CompactSummaryFailure.invalidResponse }
            suffix = text
        }
        guard suffix.utf8.count <= maxBytes - utf8Bytes,
              suffix.isEmpty || order.last == key else { failed = true; throw CompactSummaryFailure.invalidResponse }
        part.text += suffix; part.sealed = part.sealed || snapshot
        characters += suffix.count; utf8Bytes += suffix.utf8.count
        parts[key] = part
        return suffix
    }
    private func bodyText(_ content: Any?) -> String? {
        if let text = content as? String { return text }
        guard let blocks = content as? [[String:Any]] else { return nil }
        var text = ""
        for block in blocks {
            if let type = block["type"] as? String, ["text", "output_text"].contains(type),
               let value = block["text"] as? String { text += value }
        }
        return text
    }
    private mutating func noteStop(_ value: String?) {
        guard let value else { return }
        let mapped: String
        switch value {
        case "stop", "completed": mapped = "stop"
        case "length", "max_output_tokens": mapped = "length"
        case "content_filter", "refusal": mapped = "refusal"
        default: mapped = "incomplete"
        }
        // A late DONE/stop can never erase a prior refusal/truncation.
        if terminal == nil || mapped != "stop" { terminal = mapped }
    }
    private mutating func item(_ item: [String:Any], index: Int) throws -> String {
        guard item["type"] as? String == "message", item["role"] as? String == "assistant",
              let content = item["content"] as? [[String:Any]] else { return "" }
        var added = ""
        for (c,block) in content.enumerated() {
            if block["type"] as? String == "refusal" { noteStop("refusal"); continue }
            guard block["type"] as? String == "output_text", let text = block["text"] as? String else { continue }
            added += try append(text, key: "r\(index):\(c)", snapshot: true)
        }
        return added
    }
    mutating func consume(_ event: [String:Any], useChat: Bool) throws -> String {
        guard !failed else { throw CompactSummaryFailure.invalidResponse }
        if useChat {
            guard let choice = (event["choices"] as? [[String:Any]])?.first else { return "" }
            guard (choice["index"] as? Int ?? 0) == 0 else { throw CompactSummaryFailure.invalidResponse }
            var added = ""
            let delta = choice["delta"] as? [String:Any]
            if let refusal = delta?["refusal"] as? String, !refusal.isEmpty { noteStop("refusal") }
            if let text = bodyText(delta?["content"]), !text.isEmpty { added += try append(text,key:"chat",snapshot:false) }
            if let message = choice["message"] as? [String:Any] {
                if let role = message["role"] as? String, role != "assistant" { throw CompactSummaryFailure.invalidResponse }
                if let refusal = message["refusal"] as? String, !refusal.isEmpty { noteStop("refusal") }
                if let text = bodyText(message["content"]) { added += try append(text,key:"chat",snapshot:true) }
            }
            noteStop(choice["finish_reason"] as? String)
            return added
        }
        let type = event["type"] as? String ?? ""
        let output = event["output_index"] as? Int ?? 0
        let content = event["content_index"] as? Int ?? 0
        guard output >= 0, content >= 0, output < 256, content < 256 else { throw CompactSummaryFailure.invalidResponse }
        let key = "r\(output):\(content)"
        switch type {
        case "response.output_text.delta":
            guard let text = event["delta"] as? String else { throw CompactSummaryFailure.invalidResponse }
            return try append(text,key:key,snapshot:false)
        case "response.output_text.done":
            guard let text = event["text"] as? String else { throw CompactSummaryFailure.invalidResponse }
            return try append(text,key:key,snapshot:true)
        case "response.output_item.done":
            guard let value = event["item"] as? [String:Any] else { return "" }
            return try item(value,index:output)
        case "response.completed", "response.incomplete":
            guard let response = event["response"] as? [String:Any] else { noteStop("incomplete"); return "" }
            let status = response["status"] as? String
            let reason = (response["incomplete_details"] as? [String:Any])?["reason"] as? String
            let isComplete = type == "response.completed" && (status == nil || status == "completed") && reason == nil
            var added = ""
            if let items = response["output"] as? [[String:Any]] {
                for (i,value) in items.enumerated() { added += try item(value,index:i) }
            }
            noteStop(isComplete ? "completed" : reason ?? "incomplete")
            return added
        case "response.refusal.delta", "response.refusal.done": noteStop("refusal")
        case "response.failed", "error": noteStop("incomplete")
        default: break
        }
        return ""
    }
    mutating func done() { protocolDone = true }
    func finish() throws -> String {
        if failed { throw CompactSummaryFailure.invalidResponse }
        if terminal == "length" { throw CompactSummaryFailure.outputLimit }
        if terminal == "refusal" { throw CompactSummaryFailure.refused }
        if terminal == "incomplete" { throw CompactSummaryFailure.incomplete }
        guard terminal == "stop" || protocolDone else { throw CompactSummaryFailure.incomplete }
        guard characters > 0, order.contains(where: { !(parts[$0]?.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) }) else { throw CompactSummaryFailure.empty }
        return "stop"
    }
}
// END COMPACT SUMMARY ASSEMBLER

/// LLMProvider implementation for OpenAI models.
/// Supports two modes:
///   - API Key: Standard Chat Completions API at api.openai.com
///   - OAuth (Codex): Responses API at chatgpt.com/backend-api/codex/responses
final class OpenAIProvider: LLMProvider {
    // OpenAI gates models by client version (codex_client_models.json
    // `minimal_client_version`) — gpt-6-astra needs >= 0.153.0; older
    // fingerprints get 400 / empty replies for it. UA format unchanged.
    //
    // [T-gpt6-sol-luna] 0.153.3 → 0.155.0 for gpt-6-sol / gpt-6-luna, which
    // declare `minimal_client_version: 0.155.0` (CLIProxyAPI 2430354330af bumped
    // its own default in the same commit that added the two ids). Monotonic, so
    // the models already gated at 0.153.0 are unaffected: the field is a floor.
    static let codexClientVersion = "0.155.0"

    /// [T-codex-fast-mode] UserDefaults key for the Codex Fast Mode toggle.
    /// Read at request-build time (not cached at init) so flipping the "..."
    /// menu toggle affects the very next request of an ongoing session.
    static let fastModeDefaultsKey = "codexFastModeEnabled"

    static func applyCodexRoutingHint(to request: inout URLRequest, body: [String: Any]) {
        guard let hint = SpeedTierSettings.codexRoutingHint(
            model: body["model"] as? String, serviceTier: body["service_tier"] as? String) else { return }
        request.setValue(hint, forHTTPHeaderField: SpeedTierSettings.routingHintHeaderField)
    }

    let name = "OpenAI"
    var model: LLMModel

    enum AuthMode {
        case apiKey(String)
        case oauth(() async throws -> String)
    }

    let authMode: AuthMode
    /// Codex account ID for OAuth mode (set by provider factory).
    var codexAccountId: String?
    var quotaObservation: SubscriptionObservation?

    /// Responses item IDs belong to a credential/account/project resource.
    /// Return nil when that resource is unknown: never treat unknown OAuth
    /// accounts as one shared "default" account. Only the fingerprint persists.
    var credentialResourceIdentity: String? {
        guard perRequestHeaders == nil else { return nil }
        let scopedNames: Set<String> = ["authorization", "api-key", "x-api-key",
                                       "openai-project", "openai-organization", "chatgpt-account-id"]
        var material: [String: String] = [:]
        for (name, value) in extraHeaders {
            let normalized = name.lowercased()
            guard scopedNames.contains(normalized) else { continue }
            if let old = material[normalized], old != value { return nil }
            material[normalized] = value
        }
        switch authMode {
        case .apiKey(let key):
            guard !key.isEmpty else { return nil }
            material["credential-kind"] = "api-key"
            if let configuredKey = material["api-key"], configuredKey != key { return nil }
            material["credential"] = key
        case .oauth:
            let account = codexAccountId ?? material["chatgpt-account-id"]
            guard let account, !account.isEmpty else { return nil }
            material["credential-kind"] = "oauth"
            material["account"] = account
        }
        guard let data = try? JSONSerialization.data(withJSONObject: material, options: [.sortedKeys]) else { return nil }
        return "resource:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Optional custom API base URL for proxy services (e.g. "https://my-proxy.com").
    var customBaseURL: String?
    /// When false, customBaseURL is used verbatim without appending "/v1".
    var appendV1Suffix: Bool
    /// Extra HTTP headers to include in every request (e.g. OpenRouter attribution).
    var extraHeaders: [String: String] = [:]

    /// [T-copilot-per-request-headers] Headers that depend on the REQUEST, not
    /// the provider — given the outgoing body so they can be derived from it.
    /// Applied after `extraHeaders`, so a key present in both wins here.
    ///
    /// Copilot is the only user today: `X-Initiator` must say whether a person
    /// or the agent loop drove this turn, and `Copilot-Vision-Request` must be
    /// set only when images are actually attached. Both were previously
    /// computed by `CopilotConstants.requestHeaders` — which nothing ever
    /// called, so neither header reached the wire. Pinning them to a constant
    /// in `extraHeaders` is not an option: labelling agent traffic as human is
    /// the specific thing that gets a Copilot account flagged.
    ///
    /// Kept as a closure rather than a subclass hook so the shared OpenAI
    /// request builders stay free of provider-specific branching.
    var perRequestHeaders: (@Sendable ([String: Any]) -> [String: String])?

    /// [T-model-use-image-passthrough GH#62] Arbitrary extra fields merged into the
    /// /images/generations JSON body, so `minis-model-use` can pass provider-specific
    /// params our fixed schema never modeled (e.g. Volcengine Seedream's `image` for
    /// image-to-image, `watermark`, `tools`). User keys WIN over our defaults
    /// (response_format) but never replace the resolved `model`. Empty = no passthrough.
    var imageExtraBody: [String: Any] = [:]

    /// [T-model-use-chat-passthrough GH#72] Arbitrary extra fields merged into
    /// the chat/completions and responses request bodies, mirroring
    /// `imageExtraBody` on the image path. Populated per-call by the
    /// minis-model-use bridge from the input JSON's explicit `extra_body`
    /// envelope (never from implicit top-level keys — the chat schema owns
    /// its top level). User keys WIN over our defaults (e.g. `plugins`,
    /// `web_search_options`, provider-specific knobs) but `model` is
    /// force-restored after the merge. Empty = no passthrough (default).
    var chatExtraBody: [String: Any] = [:]

    // MARK: - [T-model-custom-params] Per-model user overrides
    //
    // Phase two: the values phase one made storable are now actually sent.
    //
    // Kept as their OWN channel rather than folded into `chatExtraBody`. That
    // one is the `model_use` passthrough envelope, documented as "caller owns
    // the shape, user keys win"; putting a settings-screen override in the same
    // bucket would make two different owners fight over one dictionary with no
    // way to tell whose value is whose. Separate fields also let the precedence
    // below be stated explicitly instead of depending on merge order.
    //
    // Set by `LLMProviderFactory.applyModelOverrides` at construction time —
    // the same seam `applyCustomUserAgent` / `applyAzure` /
    // `applyOpenCodeSession` already use.

    /// User-set sampling temperature for THIS model. nil = don't send the key.
    var overrideTemperature: Double?

    /// User-set nucleus-sampling cutoff. nil = don't send the key.
    var overrideTopP: Double?

    /// User-set body parameters merged into chat/responses requests.
    var overrideExtraBody: [String: String] = [:]

    /// Merge the per-model override body params into `body`.
    ///
    /// Precedence, deliberately in this order:
    ///   1. what the caller/agent already put in `body` for temperature/top_p
    ///      — an explicit per-request value beats a stored preference;
    ///   2. the model's stored overrides;
    ///   3. `chatExtraBody` (applied by the caller AFTER this), so a
    ///      `model_use` passthrough still wins over a settings-screen value,
    ///      matching its existing "user keys win" contract.
    ///
    /// Values are injected only when set, so a model with no overrides produces
    /// a byte-identical request to before this change.
    func applyModelOverrides(to body: inout [String: Any]) {
        if let t = overrideTemperature, body["temperature"] == nil {
            body["temperature"] = t
        }
        if let p = overrideTopP, body["top_p"] == nil {
            body["top_p"] = p
        }
        for (k, v) in overrideExtraBody where body[k] == nil {
            body[k] = v
        }
    }

    /// [T-model-use-endpoint-override] Absolute-path endpoint override.
    /// When set (must start with "/"), it replaces the ENTIRE URL path after
    /// scheme+host — unlike the legacy `imagePathOverride`, which is joined
    /// after `base [+ /v1]` and therefore can never escape a base-URL prefix
    /// like `/compatible-mode/v1` (proven by device baseline p03). Applies to
    /// chat/completions, responses, and images/generations builders. Never
    /// applies to Codex OAuth (hardcoded backend). Per-call, never persisted.
    var absoluteEndpointOverride: String? = nil

    /// [T-model-use-image-passthrough GH#62] Optional endpoint path override for the
    /// image request (e.g. a non-standard `/api/v3/images/generations`). When set, it
    /// replaces the hardcoded `/images/generations` path (base URL + this verbatim,
    /// preserving any query). nil = default path.
    var imagePathOverride: String? = nil
    /// When true, use `max_tokens` instead of `max_completion_tokens` and skip `stream_options`.
    /// OpenRouter's API doesn't support the newer OpenAI parameter names.
    var useOpenRouterCompat: Bool = false
    /// When true, this is Mistral's chat-completions endpoint. It rejects
    /// `max_completion_tokens` / `stream_options` (use legacy `max_tokens`)
    /// AND rejects the `reasoning: {effort: …}` body that OpenRouter accepts.
    /// We treat this as a strict subset of OpenRouter compat so the agent
    /// loop doesn't auto-inject thinking params.
    var isMistral: Bool = false

    /// [T-thinking-rules-phase2] The provider instance this was built from, so the
    /// thinking resolver can load user-authored rules for it. nil for providers built
    /// outside the instance factory (title-gen references, tests) — those simply resolve
    /// against the built-in registry, which is the pre-Phase-2 behaviour.
    var providerInstanceId: String?
    /// When true, always use the Responses API format (/v1/responses) regardless of auth mode.
    /// Used by the "Responses API" provider type for third-party Responses-compatible endpoints.
    var forceResponsesAPI: Bool = false
    /// Immutable automatic-mode snapshot attached after all factory overrides.
    var chatAPIContext: ProviderChatAPIContext?
    var turnCompactionContext: ProviderTurnContext?

    /// [T-codex-client-mask] When true, add the Codex client identity (headers +
    /// body `client_metadata`) to Responses requests, for relays that only admit
    /// genuine Codex clients. Set from `ProviderInstance.codexClientMask`.
    /// Ignored on the official ChatGPT/Codex OAuth backend, which already speaks
    /// the real protocol and must not be given a fabricated identity.
    var codexClientMask: Bool = false
    var responsesCompatibilityMode: String?
    var responsesCompatibilityConfiguration: String?
    var codexCompatibilityConfiguration: String?
    /// The ordinary text factory resolves a live conversation per request,
    /// including draft promotion. Quick tests without a chat keep no identity.
    var codexCompatibilitySessionResolver: (@Sendable () -> String?)?
    /// Only the API-key factory opts into new matching. Legacy manual-token
    /// callers retain their existing behavior instead of failing a key-ring check.
    var codexCompatibilityEligible = false

    private func shouldApplyStandardResponses(isResponsesAPI: Bool, isCodexOAuth: Bool) -> Bool {
        responsesCompatibilityMode == ProviderResponsesCompatibility.standard.rawValue
            && !codexClientMask && isResponsesAPI && !isCodexOAuth && !isOAuth && !isAzure
            && customBaseURL != nil && perRequestHeaders == nil
    }
    private func standardResponsesScope() -> String? {
        guard let identity = credentialResourceIdentity else { return nil }
        let headers = (try? JSONSerialization.data(withJSONObject: extraHeaders, options: .sortedKeys)) ?? Data()
        let overrides = (try? JSONSerialization.data(withJSONObject: overrideExtraBody, options: .sortedKeys)) ?? Data()
        let extras = (try? JSONSerialization.data(withJSONObject: chatExtraBody, options: .sortedKeys)) ?? Data()
        return ProviderResponsesCompatibility.scope([providerInstanceId ?? "unscoped", customBaseURL ?? "",
            String(appendV1Suffix), model.id, identity, responsesCompatibilityMode ?? "legacy",
            responsesCompatibilityConfiguration ?? "",
            ProviderResponsesCompatibility.hash(String(decoding: headers, as: UTF8.self)),
            ProviderResponsesCompatibility.hash(String(decoding: overrides, as: UTF8.self)),
            ProviderResponsesCompatibility.hash(String(decoding: extras, as: UTF8.self))])
    }
    private func codexCompatibilityScope() -> String? {
        guard let identity = credentialResourceIdentity else { return nil }
        let headers = (try? JSONSerialization.data(withJSONObject: extraHeaders, options: .sortedKeys)) ?? Data()
        let overrides = (try? JSONSerialization.data(withJSONObject: overrideExtraBody, options: .sortedKeys)) ?? Data()
        let extras = (try? JSONSerialization.data(withJSONObject: chatExtraBody, options: .sortedKeys)) ?? Data()
        return ProviderResponsesCompatibility.scope(["codex-original-switch-v1", providerInstanceId ?? "unscoped",
            customBaseURL ?? "", String(appendV1Suffix), model.id, identity,
            codexCompatibilityConfiguration ?? "",
            ProviderResponsesCompatibility.hash(String(decoding: headers, as: UTF8.self)),
            ProviderResponsesCompatibility.hash(String(decoding: overrides, as: UTF8.self)),
            ProviderResponsesCompatibility.hash(String(decoding: extras, as: UTF8.self))])
    }
    private func applyStandardResponses(to body: inout [String: Any], request: inout URLRequest,
                                        streaming: Bool) {
        if let scope = standardResponsesScope() {
            body = ProviderResponsesCompatibility.apply(to: body, scope: scope,
                session: ProviderTurnRun.current?.sessionForTrace)
        }
        // User-specified UA wins; no official-client/originator/security claims.
        if request.value(forHTTPHeaderField: "User-Agent") == nil {
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
            request.setValue("Minis/\(version) (iOS)", forHTTPHeaderField: "User-Agent")
        }
        request.setValue(streaming ? "text/event-stream" : "application/json", forHTTPHeaderField: "Accept")
    }

    /// Whether a request about to be built should carry the Codex mask.
    /// Both Responses builders share this so they cannot drift apart.
    private func shouldApplyCodexClientMask(isResponsesAPI: Bool, isCodexOAuth: Bool) -> Bool {
        codexClientMask && isResponsesAPI && !isCodexOAuth
    }

    private func makeCodexCompatibilityRequest(isResponsesAPI: Bool, isCodexOAuth: Bool) -> CodexClientCompatibility.Request? {
        guard codexCompatibilityEligible,
              shouldApplyCodexClientMask(isResponsesAPI: isResponsesAPI, isCodexOAuth: isCodexOAuth),
              !isAzure, !isOAuth, customBaseURL != nil, perRequestHeaders == nil,
              let scope = codexCompatibilityScope() else { return nil }
        return CodexClientCompatibility.Request(scope: scope, mode: responsesCompatibilityMode,
            preserveExistingLegacy: responsesCompatibilityMode == nil || responsesCompatibilityMode == "legacy")
    }

    /// Recheck after every suspension. The profile cannot grant a new request
    /// after Stop, output, key/model edits or a disabled original switch.
    private func codexCompatibilityIsCurrent(_ state: CodexClientCompatibility.Request, beforeOutput: Bool) async -> Bool {
        guard !Task.isCancelled, codexClientMask, !isAzure, !isOAuth,
              customBaseURL != nil, perRequestHeaders == nil,
              state.scope != nil, state.scope == codexCompatibilityScope() else { return false }
        if let run = ProviderTurnRun.current {
            guard await run.ownsTurn(), !beforeOutput || !run.hasStreamEvents() else { return false }
        }
        if let context = chatAPIContext, !(await context.validate()) { return false }
        if let context = turnCompactionContext, !(await context.validate()) { return false }
        if let id = providerInstanceId, let expected = responsesCompatibilityConfiguration {
            guard case .apiKey(let key) = authMode else { return false }
            let manager = ProviderMultiKeyManager.shared
            let primaryEpoch = manager.primaryKeyEpoch(for: id)
            guard let credentials = await manager.currentCredentialSnapshotAsync(for: id),
                  credentials.keys.contains(key.trimmingCharacters(in: .whitespacesAndNewlines)),
                  manager.isCurrentCredentialSnapshot(credentials, for: id) else { return false }
            let valid = await MainActor.run {
                guard manager.primaryKeyEpoch(for: id) == primaryEpoch,
                      let current = ProviderConfigStore.shared.instance(for: id),
                      current.isEnabled, current.codexClientMask else { return false }
                return ProviderChatAPI.instanceConfiguration(current) == expected
            }
            guard valid, manager.isCurrentCredentialSnapshot(credentials, for: id) else { return false }
        }
        if let run = ProviderTurnRun.current {
            guard await run.ownsTurn(), !beforeOutput || !run.hasStreamEvents() else { return false }
        }
        return !Task.isCancelled && state.scope == codexCompatibilityScope()
    }

    /// Both request builders use the same original switch and immutable IDs.
    /// The legacy declaration below remains byte-identical for existing sites.
    private func applyCodexClientMask(to body: inout [String: Any], streaming: Bool,
                                      request state: CodexClientCompatibility.Request? = nil) -> [String: String] {
        let id = providerInstanceId ?? "unscoped"
        if let state {
            let (profile, context) = state.prepare(providerId: id, body: body,
                session: ProviderTurnRun.current?.sessionForTrace ?? codexCompatibilitySessionResolver?(),
                turnId: ProviderTurnRun.current?.taskBudget.codexCompatibilityTurnId)
            if profile != .legacy {
                body = context.apply(to: body)
                return context.headers(streaming: streaming, osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
                    version: state.version, profile: profile)
            }
            body = context.capture.apply(to: body)
            return context.capture.headers(streaming: streaming)
        }
        let ctx = CodexClientMask.context(providerId: id, body: body)
        body = ctx.apply(to: body)
        return ctx.headers(streaming: streaming)
    }

    /// [T-ios-azure-openai] Azure OpenAI mode. When true:
    ///   • auth uses the `api-key:` header instead of `Authorization: Bearer`;
    ///   • the request URL is built from the user-supplied Azure base URL, which
    ///     may carry a `?api-version=…` query — that query is preserved and the
    ///     endpoint path (`/chat/completions` or `/responses`) is appended before it.
    /// Defaults to false, so every existing OpenAI / Responses path is byte-for-byte
    /// unchanged. Set by LLMProviderFactory for instances with `azureMode == true`.
    var isAzure: Bool = false

    /// [T-xai-priority-processing] Whether this request should carry
    /// `service_tier: "priority"` for xAI Priority Processing.
    ///
    /// Reads the SAME global toggle as Codex Fast Mode
    /// (`fastModeDefaultsKey`, the "…" menu's "Enable Fast Mode") rather than a
    /// per-provider setting: it is one user-facing feature — "pay more, go
    /// faster" — and xAI is simply another provider that supports it. The chat
    /// UI decides whether to *offer* the switch via
    /// `activeModelSupportsFastMode`; this decides whether it actually *applies*
    /// to the request being built.
    ///
    /// The `isXAI` gate is deliberate: `service_tier` is an xAI extension, so a
    /// user who leaves Fast Mode on and then points a *custom* base URL at some
    /// other vendor must not have an unknown field injected — strict endpoints
    /// answer 400. Off ⇒ the key is omitted entirely, so bodies are unchanged.
    var sendsPriorityServiceTier: Bool {
        isXAI && UserDefaults.standard.bool(forKey: Self.fastModeDefaultsKey)
    }

    /// Whether this provider points at Alibaba DashScope (supports Qwen cache_control).
    var isDashScope: Bool {
        ProviderEndpointTraits.isDashScope(baseURL: customBaseURL)
    }

    /// [T-ios-cerebras-reasoning-400] Whether this is Cerebras' inference API
    /// (OpenMinis#361).
    ///
    /// Cerebras validates the request body strictly, and in two ways that both
    /// bite us:
    ///
    ///   * Its assistant message is a CLOSED schema — exactly Mistral's problem
    ///     (see `isMistral`). Echoing a captured `reasoning_content` back in
    ///     history answers `400 … property 'messages.N.assistant.reasoning_content'
    ///     is unsupported`, so turn 1 succeeds and every turn after it fails.
    ///   * It re-hosts Qwen-named models (`qwen-3.8-27b`) that would otherwise
    ///     match the `*qwen*` thinking rule and receive Qwen's native
    ///     `enable_thinking`, which Cerebras does not accept. Their documented
    ///     control is root `reasoning_effort` — which the bundled models-dev
    ///     catalog already states for both Cerebras models.
    ///
    /// Carries the same caveat as `isMistral` / `isDashScope` / `isOpenRouter`:
    /// a relay or vanity domain that doesn't carry `cerebras.ai` in its URL is
    /// not recognised, which fails safe — the request simply goes out unchanged,
    /// which is the pre-existing behaviour rather than a new breakage.
    var isCerebras: Bool {
        guard let base = customBaseURL?.lowercased() else { return false }
        return base.contains("cerebras.ai")
    }

    /// Whether this provider actually talks to OpenRouter.
    ///
    /// Deliberately NOT `useOpenRouterCompat`: that flag only means "use the
    /// legacy `max_tokens` / no-`stream_options` body shape", and Mistral sets it
    /// too (see `isMistral`, documented as "a strict subset of OpenRouter
    /// compat"). Anything gated on being genuinely OpenRouter has to match the
    /// host, the same way `isDashScope` does.
    ///
    /// Carries the same caveat as `isMistral` / `usesUnifiedReasoningEffort`: a
    /// relay or vanity domain that doesn't carry `openrouter.ai` in its URL is
    /// not recognised, which fails safe — the request simply goes out unchanged.
    var isOpenRouter: Bool {
        guard let base = customBaseURL?.lowercased() else { return false }
        return base.contains("openrouter.ai")
    }

    /// [GH#191] OpenRouter does NOT enable Anthropic prompt caching automatically
    /// (unlike the OpenAI / Grok / Moonshot / Groq models it hosts, which cache
    /// with no opt-in). Per OpenRouter's prompt-caching guide, Claude requests
    /// must carry an explicit `cache_control` breakpoint or nothing is cached at
    /// all — which is why the reporter measured `cache_read_input_tokens` and
    /// `cache_write_tokens` pinned at 0 and a 3–6x cost overrun.
    ///
    /// Matched on the `anthropic/` model-id prefix, which is OpenRouter's
    /// namespace for the Claude family (`anthropic/claude-sonnet-4`,
    /// `anthropic/claude-opus-4.1`, …). Scoped to OpenRouter AND that prefix so
    /// every other model on the gateway — and every non-OpenRouter provider that
    /// happens to share `useOpenRouterCompat` — keeps a byte-identical body.
    var needsOpenRouterAnthropicCacheControl: Bool {
        isOpenRouter && model.id.lowercased().hasPrefix("anthropic/")
    }

    /// [T-unified-reasoning-effort] Whether this endpoint applies OpenAI's
    /// `reasoning_effort` (Chat) / `reasoning.effort` (Responses) uniformly to
    /// EVERY model it hosts — including third-party families (GLM / Kimi /
    /// DeepSeek / MiniMax) that, when hit at their vendor-native endpoint, would
    /// instead use a `thinking:{}` object or self-reason with no toggle.
    ///
    /// Three known such gateways:
    ///   • Volcengine Ark (`ark.` / `volces` in the base URL) — the platform
    ///     re-exposes doubao/deepseek/glm/kimi through a single OpenAI-compatible
    ///     surface where thinking is controlled ONLY by `reasoning_effort`
    ///     (min tier `minimal`); the vendor-native `thinking:{}` shape is not
    ///     honored, so a GLM/DeepSeek id must NOT take its native branch here.
    ///   • Azure OpenAI (`isAzure`) — reasoning is `reasoning_effort` for every
    ///     model surfaced through the deployment.
    ///   • Venice.ai (`api.venice.ai`) — [OpenMinis#86] resells deepseek /
    ///     claude / aion behind one OpenAI-compatible surface. Its
    ///     `ChatCompletionRequest` schema is `additionalProperties: false`, so an
    ///     unknown root key is rejected at validation time — BEFORE model
    ///     dispatch — with `400 Unrecognized key(s) in object: 'thinking'`. That
    ///     is why the reporter saw every model fail and why turning thinking OFF
    ///     did not help: the `{"type":"disabled"}` branch still sends the key.
    ///     Venice natively accepts root `reasoning_effort`
    ///     (none/minimal/low/medium/high/xhigh/max), a superset of the tiers the
    ///     generic path emits, so no value mapping is needed.
    ///
    /// Gated tightly so official direct endpoints (DeepSeek/GLM/Kimi native,
    /// which DO want their own thinking shape) are never mis-routed: it requires
    /// an explicit Ark/Venice base-URL match or the Azure flag, and nothing else.
    /// Caveat (same class as `isMistral`): a relay or vanity domain that does not
    /// carry these hosts in its URL is still exposed.
    var usesUnifiedReasoningEffort: Bool {
        if isAzure { return true }
        guard let base = customBaseURL?.lowercased() else { return false }
        return base.contains("volces") || base.contains("ark.")
            || base.contains("api.venice.ai")
    }

    /// [OpenMinis#163] Talking to xAI's own API (api.x.ai), as opposed to a
    /// relay that merely serves grok-named models.
    ///
    /// Scopes the "catalog declares no effort tiers → omit `reasoning_effort`"
    /// skip to first-party xAI. The catalog marks 1292 models across many
    /// vendors with the same empty-tier shape (relay-hosted Claude, GPT-5,
    /// Qwen …), and while omitting the field for those is arguably more
    /// correct too, none of those routes has been verified — so the skip stays
    /// where the 400 was actually observed.
    ///
    /// URL-matching alone is sufficient: `makeXAIProvider` always populates
    /// `customBaseURL`, defaulting to `https://api.x.ai/v1` when the user set
    /// no override (LLMProviderFactory:254), so a first-party xAI provider is
    /// never seen here with a nil base.
    var isXAI: Bool {
        guard let base = customBaseURL?.lowercased() else { return false }
        return base.contains("api.x.ai") || base.contains("//x.ai")
    }

    var isOAuth: Bool {
        if case .oauth = authMode { return true }
        return false
    }

    // MARK: - Azure helpers [T-ios-azure-openai]

    /// Apply auth to a non-OAuth request. Azure uses the `api-key` header; every
    /// other OpenAI-compatible endpoint uses `Authorization: Bearer`. Centralized
    /// so the Azure branch can never accidentally set the wrong header.
    private func applyKeyAuth(_ request: inout URLRequest, token: String) {
        // [T-empty-key-compat-endpoints] A keyless third-party endpoint
        // (ollama, LM Studio, LiteLLM, private relays) is a supported
        // configuration. Send NO auth header rather than a malformed
        // `Authorization: Bearer ` / empty `api-key:` — strict gateways
        // reject the empty form, whereas an absent header is universally fine.
        guard !token.isEmpty else { return }
        if isAzure {
            request.setValue(token, forHTTPHeaderField: "api-key")
        } else {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
    }

    /// [T-model-use-endpoint-override] Build a URL from the provider's
    /// scheme+host(+port) ONLY, with `path` replacing the entire URL path.
    /// `path` must start with "/" and may carry a query string. Credentials
    /// stay bound to the instance's host — callers can never point this at
    /// a different host.
    func hostRootURL(_ path: String) -> URL? {
        let baseStr = customBaseURL ?? "https://api.openai.com"
        guard var comps = URLComponents(string: baseStr) else { return nil }
        // Split optional query off the override path.
        let qIdx = path.firstIndex(of: "?")
        comps.path = qIdx.map { String(path[..<$0]) } ?? path
        comps.query = qIdx.map { String(path[path.index(after: $0)...]) }
        comps.fragment = nil
        return comps.url
    }

    /// Resolve the effective URL for a modeled endpoint, honoring the
    /// absolute-path override when present.
    private func endpointURL(defaultPath: String) -> URL? {
        if let abs = absoluteEndpointOverride, abs.hasPrefix("/") {
            return hostRootURL(abs)
        }
        let base = resolvedAPIBase(customBaseURL ?? "https://api.openai.com", appendV1: appendV1Suffix)
        let v1Path = appendV1Suffix ? "/v1" : ""
        return URL(string: URLBuilding.join(base, v1Path, defaultPath))
    }

    /// [T-ios-custom-endpoint-url-crash] `endpointURL` / `URL(string:)` return
    /// nil for a base the user typed wrong, and every call site used to force-
    /// unwrap that — so a typo in the provider's Base URL field crashed the app
    /// instead of showing an error.
    ///
    /// `effectiveCustomBaseURL` already trims surrounding whitespace, so the
    /// surviving nil cases are malformations INSIDE the string: a space in the
    /// host or port (`https://10.0.0.5 :8080`, `https://10.0.0.5:80 80`), a
    /// non-numeric port (`https://host:port`), a stray control character from a
    /// paste. All of them are ordinary user error and must surface as a
    /// readable message.
    ///
    /// The message names the offending value and the field to fix, because at
    /// the point this fires the user is staring at a request that failed for
    /// no visible reason.
    private func requireEndpointURL(defaultPath: String) throws -> URL {
        guard let url = endpointURL(defaultPath: defaultPath) else {
            let shown = customBaseURL ?? "(default)"
            throw LLMError.providerError(
                message: "Invalid endpoint URL: \(shown). Check the provider's Base URL — it must be a full URL such as https://host:port, with no spaces."
            )
        }
        return url
    }

    /// [T-ios-custom-endpoint-url-crash] Same guard for the two `streamRaw`
    /// sites, which build their URL inline rather than through `endpointURL`.
    private func requireURL(_ string: String) throws -> URL {
        guard let url = URL(string: string) else {
            let shown = customBaseURL ?? "(default)"
            throw LLMError.providerError(
                message: "Invalid endpoint URL: \(shown). Check the provider's Base URL — it must be a full URL such as https://host:port, with no spaces."
            )
        }
        return url
    }

    /// Build the request URL for Azure OpenAI. Mirrors the official
    /// `AzureOpenAI` SDK URL shape:
    ///
    ///   {azure_endpoint}/openai/deployments/{deployment}/{path}?api-version=…
    ///
    /// where `deployment` is the model id and `path` is e.g. `chat/completions`.
    /// The user pastes the resource/endpoint as the custom base — typically the
    /// bare `azure_endpoint` (`https://x.openai.azure.com`), optionally already
    /// including `/openai`, and Minis instructs them to put `?api-version=…` on
    /// the base. We:
    ///   1. split off the `?api-version=…` query,
    ///   2. strip a trailing `/`, and a trailing `/openai` (we re-add it) and any
    ///      stray `/v1` (Azure has no `/v1` — it uses the deployments path),
    ///   3. assemble `<base>/openai/deployments/<model.id>/<path>` + query.
    /// Returns nil if no custom base is set (Azure requires an explicit endpoint).
    ///
    /// [T-ios-azure-openai-deployments] Previously this produced
    /// `<base>/chat/completions?api-version=…`, omitting the mandatory
    /// `/openai/deployments/{deployment}` segment, so every Azure request 404'd
    /// or hit the wrong route.
    private func azureURL(path: String) -> URL? {
        guard let base = customBaseURL?.trimmingCharacters(in: .whitespacesAndNewlines), !base.isEmpty else {
            return nil
        }
        var query = ""
        var pathPart = base
        if let qIdx = base.firstIndex(of: "?") {
            query = String(base[qIdx...])   // includes leading "?"
            pathPart = String(base[..<qIdx])
        }
        var p = pathPart
        while p.hasSuffix("/") { p = String(p.dropLast()) }
        // Azure uses the deployments path, never `/v1`; drop a stray one the user
        // (or the Auto-Append "/v1" toggle) may have left on the base.
        if p.hasSuffix("/v1") { p = String(p.dropLast(3)) }
        while p.hasSuffix("/") { p = String(p.dropLast()) }
        // Re-add `/openai` exactly once (the base may or may not include it).
        if p.hasSuffix("/openai") { p = String(p.dropLast("/openai".count)) }
        while p.hasSuffix("/") { p = String(p.dropLast()) }

        let deployment = model.id
        let endpointPath = path.hasPrefix("/") ? String(path.dropFirst()) : path
        let full = "\(p)/openai/deployments/\(deployment)/\(endpointPath)\(query)"
        return URL(string: full)
    }

    init(apiKey: String, model: LLMModel = .gpt4oMini, customBaseURL: String? = nil, appendV1Suffix: Bool = true) {
        self.model = model
        self.authMode = .apiKey(apiKey)
        self.customBaseURL = customBaseURL
        self.appendV1Suffix = appendV1Suffix
    }

    init(oauthTokenProvider: @escaping @Sendable () async throws -> String, model: LLMModel = .codexMini) {
        self.model = model
        self.authMode = .oauth(oauthTokenProvider)
        self.appendV1Suffix = true
    }

    // MARK: - LLMProvider

    func sendMessage(
        messages: [LLMMessage],
        systemPrompt: String?,
        maxTokens: Int,
        temperature: Double?
    ) async throws -> LLMResponse {
        let useChat = usesChatCompletionsAPI

        // [T-codex-oauth-mandatory-stream] Codex OAuth backend rejects
        // every non-streaming request — transparently upgrade to stream.
        //
        // Background. When an OpenAI provider instance is configured
        // with ChatGPT (Codex) OAuth and no custom base URL, requests
        // land at `https://chatgpt.com/backend-api/codex/responses`
        // (see buildResponsesAPIRequest below). That endpoint is the
        // private Codex CLI surface, NOT the public api.openai.com
        // Responses API, and its server-side validator enforces
        // `stream=true` unconditionally:
        //
        //     HTTP 400 {"detail":"Stream must be set to true"}
        //
        // sendMessage always built its request with stream=false
        // (line ~132), so every caller that hits a Codex-OAuth instance
        // got that 400 before the model was ever invoked. Concrete
        // breakage observed in the wild:
        //   • `minis-model-use run --model gpt-5.5 --input X.json`
        //     without `--stream` — ModelUseOffloadBridge picks
        //     sendMessage vs streamMessage based on streamFd; the
        //     non-streaming default failed every time. User reported
        //     "new build still can't recognise images" and the 400 was the actual cause
        //     (image format was already correct after eaa20a08).
        //   • Title generation and any other sync-completion paths
        //     calling sendMessage on a Codex-OAuth OpenAIProvider.
        //
        // The error reaches users as a raw HTTP 400 from a provider
        // labelled "OpenAI", which is confusing — the payload they
        // wrote follows public OpenAI API docs and there's no client-
        // side knob exposed to request streaming when the API surface
        // is "give me one response".
        //
        // Bridge. Detect the Codex OAuth backend (same condition
        // buildResponsesAPIRequest uses for endpoint selection, see
        // `isCodexOAuth` at line ~412) and transparently route through
        // streamMessage, concatenating the SSE chunks back into a
        // single LLMResponse. Callers asking for "one response" still
        // get one response; we simply don't express that preference on
        // the wire.
        //
        // Scope. The branch is intentionally narrow so a regression
        // here can only affect Codex OAuth:
        //   • !useChat            — only the Responses API path; Chat
        //                           Completions instances are untouched
        //                           (they accept stream=false fine).
        //   • !forceResponsesAPI  — third-party Responses-compatible
        //                           endpoints (xAI etc.) work with
        //                           stream=false; only the literal
        //                           chatgpt.com Codex endpoint rejects.
        //   • isOAuth             — API-key OpenAI Responses API
        //                           accepts stream=false.
        //   • customBaseURL==nil  — user-supplied proxy bases are NOT
        //                           the Codex endpoint.
        //
        // Tradeoff. Streaming adds a few hundred ms of overhead vs a
        // single POST for short responses, but the alternative on
        // Codex OAuth is "request always fails", so this is strictly
        // better. Streaming chunks are concatenated in
        // sendMessageViaStream below; LLMResponse.text equals the
        // exact prose stream the same as a streamMessage caller would
        // see.
        let isCodexOAuthBackend = !useChat && !forceResponsesAPI && isOAuth && customBaseURL == nil
        let codexRequest = makeCodexCompatibilityRequest(isResponsesAPI: !useChat, isCodexOAuth: isCodexOAuthBackend)
        if isCodexOAuthBackend || codexRequest.map({ $0.profile != .legacy }) == true {
            return try await sendMessageViaStream(
                messages: messages,
                systemPrompt: systemPrompt,
                maxTokens: maxTokens,
                temperature: temperature,
                codexRequest: codexRequest
            )
        }

        let serialized = messages.map { useChat ? Self.openAIMessageDict($0) : Self.responsesAPIMessageDict($0) }
        let request = try await buildRequest(
            systemPrompt: systemPrompt,
            messages: serialized,
            tools: nil,
            maxTokens: maxTokens,
            stream: false,
            codexRequest: codexRequest
        )

        if let codexRequest, !(await codexCompatibilityIsCurrent(codexRequest, beforeOutput: true)) {
            try Task.checkCancellation()
            throw ProviderChatAPIError.requestScopeChanged
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        if isCodexOAuthBackend, let http = response as? HTTPURLResponse { quotaObservation?.receive(http) }
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1

        guard (200..<300).contains(statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            if ProviderClientAdmissionRejection.matches(status: statusCode, body: body) {
                if let codexRequest, await codexCompatibilityIsCurrent(codexRequest, beforeOutput: true),
                   codexRequest.correct(status: statusCode, body: body, allowed: true) {
                    try Task.checkCancellation()
                    return try await sendMessageViaStream(messages: messages, systemPrompt: systemPrompt,
                        maxTokens: maxTokens, temperature: temperature, codexRequest: codexRequest)
                }
                throw ProviderClientAdmissionRejection(message: mapHTTPError(statusCode: statusCode, body: body).errorDescription ?? "[403] client_not_allowed")
            }
            throw mapHTTPError(statusCode: statusCode, body: body)
        }

        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        if let error = ProviderServiceError.streamError(in: json) {
            if case .providerError(let msg) = error { throw LLMError.providerError(message: ProviderChatAPINoReplayFailure.safeRecoveryReason(msg, limit: 2048)) }
            if case .transientError(let msg, let code) = error { throw LLMError.transientError(message: ProviderChatAPINoReplayFailure.safeRecoveryReason(msg, limit: 2048), statusCode: code) }
            throw error
        }
        if let codexRequest, CodexClientCompatibility.completedResponse(json) {
            let allowed = await codexCompatibilityIsCurrent(codexRequest, beforeOutput: false)
            _ = codexRequest.remember(complete: true, allowed: allowed && !Task.isCancelled)
        }

        if usesChatCompletionsAPI {
            return parseChatCompletionsResult(json)
        } else {
            return parseResponsesAPIResult(json)
        }
    }

    /// Adapter for sendMessage callers when the target backend (Codex
    /// OAuth) refuses non-streaming requests. Drives streamMessage to
    /// completion and assembles a single LLMResponse — text gets
    /// concatenated; the final usage report wins. See
    /// T-codex-oauth-mandatory-stream.
    private func sendMessageViaStream(
        messages: [LLMMessage],
        systemPrompt: String?,
        maxTokens: Int,
        temperature: Double?,
        codexRequest: CodexClientCompatibility.Request? = nil
    ) async throws -> LLMResponse {
        var text = ""
        var stopReason: String?
        var usage: LLMUsage?
        let stream = try await streamMessageWithCodexCompatibility(
            messages: messages,
            systemPrompt: systemPrompt,
            maxTokens: maxTokens,
            temperature: temperature,
            codexRequest: codexRequest
        )
        for try await chunk in stream {
            switch chunk {
            case .text(let t): text += t
            case .usage(let u): usage = u
            case .finished(let s): stopReason = s
            default: break
            }
        }
        return LLMResponse(text: text, stopReason: stopReason, usage: usage)
    }

    func streamMessage(
        messages: [LLMMessage],
        systemPrompt: String?,
        maxTokens: Int,
        temperature: Double?
    ) async throws -> AsyncThrowingStream<LLMStreamChunk, Error> {
        let isCodexOAuth = !forceResponsesAPI && isOAuth && customBaseURL == nil
        return try await streamMessageWithCodexCompatibility(messages: messages, systemPrompt: systemPrompt,
            maxTokens: maxTokens, temperature: temperature,
            codexRequest: makeCodexCompatibilityRequest(isResponsesAPI: !usesChatCompletionsAPI, isCodexOAuth: isCodexOAuth))
    }

    private func streamMessageWithCodexCompatibility(
        messages: [LLMMessage],
        systemPrompt: String?,
        maxTokens: Int,
        temperature: Double?,
        codexRequest: CodexClientCompatibility.Request?
    ) async throws -> AsyncThrowingStream<LLMStreamChunk, Error> {
        if let codexRequest, !(await codexCompatibilityIsCurrent(codexRequest, beforeOutput: true)) {
            try Task.checkCancellation()
            throw ProviderChatAPIError.requestScopeChanged
        }
        let useChat = usesChatCompletionsAPI
        // Snapshot the task-local before any suspension; normal streams allocate
        // no trace state. Only hashes and fixed vocabulary leave this scope.
        let trace = CompactLifecycle.current
        let progressTouch = CompactLifecycle.streamProgress
        let network = trace.map {
            CompactSummaryNetworkState(trace: $0, route: useChat ? "chat_completions" : "responses",
                providerHash: CompactLifecycleTrace.fingerprint(providerInstanceId ?? "unscoped"),
                modelHash: CompactLifecycleTrace.fingerprint(model.id))
        }
        let serialized = messages.map { useChat ? Self.openAIMessageDict($0) : Self.responsesAPIMessageDict($0) }
        let request: URLRequest
        do {
            request = try await buildRequest(
                systemPrompt: systemPrompt,
                messages: serialized,
                tools: nil,
                maxTokens: maxTokens,
                stream: true,
                codexRequest: codexRequest
            )
        } catch {
            network?.end(error: error, cancelled: Task.isCancelled)
            throw error
        }

        // [T-ios-stream-connection-reuse] Own session for this stream; see
        // `makeStreamingSession()`. Invalidated on every exit path below so the
        // connection is torn down rather than returned to a long-lived pool.
        let session = makeStreamingSession(rejectRedirects: chatAPIContext != nil)
        let byteStream: URLSession.AsyncBytes
        let response: URLResponse
        do {
            if let codexRequest, !(await codexCompatibilityIsCurrent(codexRequest, beforeOutput: true)) {
                try Task.checkCancellation()
                throw ProviderChatAPIError.requestScopeChanged
            }
            (byteStream, response) = try await session.bytes(for: request)
        } catch {
            network?.end(error: error, cancelled: Task.isCancelled)
            session.finishTasksAndInvalidate()
            throw error
        }
        network?.headers(response)
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1

        if !(200..<300).contains(statusCode) {
            defer { session.finishTasksAndInvalidate() }
            do {
                var body = ""
                for try await line in byteStream.lines {
                    network?.line(line)
                    if (ProviderTurnRun.isRecoverySummary || codexRequest != nil) && body.utf8.count + line.utf8.count > 16_384 {
                        throw ProviderTurnLimitRejection(limit: nil)
                    }
                    body += line
                }
                if ProviderClientAdmissionRejection.matches(status: statusCode, body: body) {
                    if let codexRequest, await codexCompatibilityIsCurrent(codexRequest, beforeOutput: true),
                       codexRequest.correct(status: statusCode, body: body, allowed: true) {
                        try Task.checkCancellation()
                        session.finishTasksAndInvalidate()
                        logger.info("[CodexCompatibility] correction=1 profile=\(codexRequest.profile.rawValue) http=403")
                        return try await streamMessageWithCodexCompatibility(messages: messages, systemPrompt: systemPrompt,
                            maxTokens: maxTokens, temperature: temperature, codexRequest: codexRequest)
                    }
                    throw ProviderClientAdmissionRejection(message: mapHTTPError(statusCode: statusCode, body: body).errorDescription ?? "[403] client_not_allowed")
                }
                if let rejection = ProviderTurnLimitRejection.parse(status: statusCode, body: body) { throw rejection }
                throw mapHTTPError(statusCode: statusCode, body: body)
            } catch {
                network?.end(error: error, cancelled: Task.isCancelled)
                throw error
            }
        }

        return AsyncThrowingStream { continuation in
            let task = Task {
                var summaryOutput: CompactSummaryStreamAssembler? = trace == nil ? nil : CompactSummaryStreamAssembler()
                var compatibilityProof = codexRequest == nil ? nil : CodexClientCompatibility.StreamProof()
                do {
                    continuation.yield(.started)
                    for try await line in byteStream.lines {
                        compatibilityProof?.observe(line)
                        network?.line(line)
                        // Tolerate `data:` with or without the optional space
                        // — see OpenAIAgentProvider.ssePayload for context
                        // (China Telecom's deepseek-v4-oc endpoint omits it).
                        guard line.hasPrefix("data:") else { continue }
                        let after = line.dropFirst(5)
                        let payload = after.first == " " ? String(after.dropFirst()) : String(after)
                        if payload == "[DONE]" {
                            summaryOutput?.done()
                            network?.done()
                            continuation.yield(.finished(stopReason: nil))
                            break
                        }
                        guard let eventData = payload.data(using: .utf8),
                              let event = try? JSONSerialization.jsonObject(with: eventData) as? [String: Any] else {
                            network?.malformed()
                            continue
                        }
                        try Task.checkCancellation()
                        if let progressTouch { await progressTouch() }
                        if let failure = self.streamLimitRejection(in: event, payloadBytes: payload.utf8.count, responses: !useChat) {
                            throw failure
                        }
                        if let error = ProviderServiceError.streamError(in: event) {
                            network?.event(event, text: nil, usage: false, useChat: useChat)
                            if case .providerError(let msg) = error { throw LLMError.providerError(message: ProviderChatAPINoReplayFailure.safeRecoveryReason(msg, limit: 2048)) }
                            if case .transientError(let msg, let code) = error { throw LLMError.transientError(message: ProviderChatAPINoReplayFailure.safeRecoveryReason(msg, limit: 2048), statusCode: code) }
                            throw error
                        }

                        if self.usesChatCompletionsAPI {
                            let choices = event["choices"] as? [[String: Any]]
                            let delta = choices?.first?["delta"] as? [String: Any]
                            let text = delta?["content"] as? String
                            let usage = event["usage"] as? [String: Any]
                            let normalized = try summaryOutput?.consume(event, useChat: true)
                            let delivered = summaryOutput == nil ? text : normalized.flatMap { $0.isEmpty ? nil : $0 }
                            network?.event(event, text: delivered, usage: usage != nil, useChat: true)
                            if let delivered { continuation.yield(.text(delivered)) }
                            if let usage {
                                continuation.yield(.usage(self.parseChatCompletionsUsage(usage)))
                            }
                        } else {
                            let text = self.parseResponsesAPITextDelta(event)
                            let usage = self.parseResponsesAPIUsage(event)
                            let normalized = try summaryOutput?.consume(event, useChat: false)
                            let delivered = summaryOutput == nil ? text : normalized.flatMap { $0.isEmpty ? nil : $0 }
                            network?.event(event, text: delivered, usage: usage != nil, useChat: false)
                            if let delivered { continuation.yield(.text(delivered)) }
                            if let usage { continuation.yield(.usage(usage)) }
                        }
                        if !useChat, summaryOutput?.reachedTerminal == true { break }
                    }
                    try Task.checkCancellation()
                    _ = try summaryOutput?.finish()
                    if summaryOutput != nil { continuation.yield(.finished(stopReason: "stop")) }
                    if let codexRequest, compatibilityProof?.isComplete == true {
                        let allowed = await self.codexCompatibilityIsCurrent(codexRequest, beforeOutput: false)
                        let stored = codexRequest.remember(complete: true, allowed: allowed && !Task.isCancelled)
                        logger.info("[CodexCompatibility] complete=1 remembered=\(stored ? 1 : 0) profile=\(codexRequest.profile.rawValue)")
                    }
                    network?.end(cancelled: Task.isCancelled)
                    continuation.finish()
                } catch {
                    let outputError: Error = (error as? CompactSummaryFailure).map { $0 as Error }
                        ?? (error as? ProviderTurnLimitRejection).map { $0 as Error }
                        ?? (error as? ProviderContextCapacityRejection).map { $0 as Error }
                        ?? self.mapError(error)
                    network?.end(error: error, cancelled: Task.isCancelled)
                    continuation.finish(throwing: outputError)
                }
            }
            // Normal finish is already terminal; only consumer cancellation
            // cancels the pump. The locked state arbitrates cancel/EOF/error.
            continuation.onTermination = { termination in
                if case .cancelled = termination {
                    network?.end(cancelled: true)
                    task.cancel()
                }
                session.finishTasksAndInvalidate()
            }
        }
    }

    // MARK: - Request body size guard

    /// Hard ceiling on the serialized request body. Above this we refuse the
    /// request instead of handing it to JSONSerialization.
    ///
    /// Sizing: serializing costs roughly 3x the body at peak — NSJSONSerialization
    /// grows one contiguous output buffer by doubling, so the old and the new
    /// (2x) buffer are both live across the realloc, on top of the source
    /// dictionary that is already resident. 32MB therefore means a ~100MB spike.
    /// That is a real but survivable cost against the app's footprint budget,
    /// which ISHKernel's fork guard puts at 1-2GB for the WHOLE process (UI,
    /// conversation, iSH rootfs included) — and the crash happens precisely when
    /// a long conversation has already eaten most of it.
    ///
    /// Note this is a backstop against process death, not a context-window
    /// policy: the model will reject anything this large long before memory does.
    /// No legitimate text request comes close (200k tokens of text is under 1MB);
    /// reaching 32MB means something pathological is in the history, in practice
    /// inlined base64 images, which the token estimator badly under-counts and
    /// which are exactly what pushed the reported crash over the edge.
    private static let maxRequestBodyBytes = 32 * 1024 * 1024

    /// Ceiling for the DEBUG-only on-wire body capture, which copies the whole
    /// serialized body into a String. Well below the request ceiling because this
    /// copy is pure diagnostics — nothing about the request depends on it.
    private static let maxDebugCaptureBytes = 8 * 1024 * 1024

    /// Approximate the serialized JSON size of a request body WITHOUT serializing it.
    ///
    /// [T-ios-openai-body-oom] This exists because the failure it guards against
    /// cannot be caught. When NSJSONSerialization cannot grow its output buffer it
    /// calls _CFRaiseMemoryException -> abort(); that is a process abort, not a
    /// Swift error and not an ObjC exception we can catch, so `try` around
    /// `JSONSerialization.data` is useless. The check has to happen BEFORE the call.
    ///
    /// Accuracy only has to be good enough to separate "normal request" from
    /// "about to abort the process", so this walks the tree and counts bytes
    /// without building any strings. Strings are measured with utf8.count (exact
    /// for the content, ignoring escapes) and given a small allowance for quoting.
    /// It deliberately does not recurse without limit — a pathological nesting
    /// depth returns the ceiling rather than blowing the Swift stack, which would
    /// be its own crash.
    private static func estimateSerializedSize(_ value: Any, depth: Int = 0) -> Int {
        // Deeply nested input is not something we can measure safely; report it as
        // over-limit so the caller rejects it rather than recursing into a stack
        // overflow. Real bodies nest a handful of levels.
        if depth > 64 { return maxRequestBodyBytes }

        switch value {
        case let s as String:
            // +2 for the quotes. Escaping can only make the output longer (a
            // quote or backslash becomes 2 bytes, a control character becomes 6
            // as ), so utf8.count is a lower bound, never an over-estimate.
            // Measured against real JSONSerialization output this is within 5% on
            // ordinary text and exact on base64 — but escape-heavy content (JSON
            // embedded in a tool result, Windows paths) measured ~0.79 of actual,
            // so scale up to stay on the conservative side. Over-estimating costs
            // nothing here: the ceiling is far above any legitimate request.
            return (s.utf8.count * 5) / 4 + 2
        case let dict as [String: Any]:
            var total = 2 // {}
            for (k, v) in dict {
                // key quotes + colon + comma
                total += k.utf8.count + 4
                total += estimateSerializedSize(v, depth: depth + 1)
                // Bail out early once we are already over — no point walking the
                // rest of a body we are going to reject, and this keeps the guard
                // cheap on exactly the huge inputs where it matters.
                if total >= maxRequestBodyBytes { return total }
            }
            return total
        case let array as [Any]:
            var total = 2 // []
            for v in array {
                total += estimateSerializedSize(v, depth: depth + 1) + 1 // comma
                if total >= maxRequestBodyBytes { return total }
            }
            return total
        case let data as Data:
            // Not valid JSON input, but if it ever appears it would be huge.
            return data.count
        case is NSNull:
            return 4
        case let n as NSNumber:
            // Covers Bool and every numeric type; 20 bytes covers Int64/Double text.
            return CFGetTypeID(n) == CFBooleanGetTypeID() ? 5 : 20
        default:
            return 16
        }
    }

    /// Reject a body that would abort the process during serialization.
    ///
    /// Throws a recoverable `LLMError.providerError` so the agent loop surfaces a
    /// readable message (and can fall back / let the user compact) instead of the
    /// app disappearing mid-stream.
    private func guardRequestBodySize(_ body: [String: Any], context: String) throws {
        let estimated = Self.estimateSerializedSize(body)
        if estimated >= Self.maxRequestBodyBytes {
            let estimatedMB = estimated / (1024 * 1024)
            let limitMB = Self.maxRequestBodyBytes / (1024 * 1024)
            logger.error(
                "🛑 [\(context)] request body ~\(estimatedMB)MB exceeds the \(limitMB)MB ceiling; "
                + "refusing to serialize (would risk an out-of-memory abort). "
                + "Conversation likely contains large inlined attachments."
            )
            throw LLMError.providerError(
                message: String(
                    format: AppLocalized("Request too large (about %1$d MB, limit %2$d MB). Start a new conversation or remove large images/attachments, then try again."),
                    estimatedMB, limitMB
                )
            )
        }

        // [T-ios-openai-body-oom] Second gate: dynamic headroom. The fixed
        // ceiling above assumes the process still has ~100MB to spare, but the
        // crash population is exactly the sessions that have already eaten most
        // of the footprint budget — TestFlight BJhH4xxkZcrKGOmwgHZ3Ez (1.13(14))
        // aborted in __CFReallocationFailed on a body well under the ceiling.
        // Serializing costs ~3x the body at peak (source dict + old buffer +
        // doubled new buffer), so require that much headroom from the kernel's
        // own accounting before committing. The 4MB floor keeps ordinary text
        // requests exempt: near-death transient dips must not fail a request
        // that would have cost a few hundred KB to serialize anyway.
        let headroomFloor = 4 * 1024 * 1024
        if estimated > headroomFloor {
            let available = Int(os_proc_available_memory())
            // os_proc_available_memory() returns 0 when the limit is unknown
            // (e.g. some extension/simulator contexts) — treat that as "no
            // information", never as "no memory".
            if available > 0, estimated * 3 > available {
                let estimatedMB = estimated / (1024 * 1024)
                let availableMB = available / (1024 * 1024)
                logger.error(
                    "🛑 [\(context)] request body ~\(estimatedMB)MB needs ~\(estimatedMB * 3)MB to serialize "
                    + "but only \(availableMB)MB of process memory remains; refusing to serialize "
                    + "(would abort in __CFReallocationFailed)."
                )
                throw LLMError.providerError(
                    message: String(
                        format: AppLocalized("Not enough memory to send this request (about %1$d MB needed, %2$d MB free). Close other sessions or restart the app, then try again."),
                        estimatedMB * 3, availableMB
                    )
                )
            }
        }
    }

    // MARK: - Streaming for Agent (tool use)

    /// Build and execute a streaming request, returning raw SSE lines for the agent provider to parse.
    func streamRaw(
        body: [String: Any],
        isResponsesAPI: Bool,
        identityRetry: Int = 0,
        compatibilityRequest: CodexClientCompatibility.Request? = nil,
        partialRepair: (run: ProviderTurnRun, context: ProviderTurnContext)? = nil
    ) async throws -> (AsyncThrowingStream<String, Error>, Int) {
        let turnAttempt = ProviderTurnRun.summaryRequest ?? ProviderTurnRun.continuationRequest
        turnAttempt?.beginTransport()
        // [T-codex-client-mask] Shadowed so the mask can rewrite the body
        // (adds `client_metadata`) the same way the offload builder does.
        let originalBody = body
        var body = body
        let url: URL
        var request: URLRequest

        let isCodexOAuth = isResponsesAPI && !forceResponsesAPI && isOAuth && customBaseURL == nil
        let codexRequest = compatibilityRequest ?? makeCodexCompatibilityRequest(isResponsesAPI: isResponsesAPI, isCodexOAuth: isCodexOAuth)
        if let codexRequest, !(await codexCompatibilityIsCurrent(codexRequest, beforeOutput: true)) {
            try Task.checkCancellation()
            throw ProviderChatAPIError.requestScopeChanged
        }

        if isResponsesAPI && isCodexOAuth {
            url = URL(string: "https://chatgpt.com/backend-api/codex/responses")!
            request = URLRequest(url: url)
            let token = try await getToken()
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue(Self.codexClientVersion, forHTTPHeaderField: "Version")
            request.setValue("responses=experimental", forHTTPHeaderField: "Openai-Beta")
            request.setValue("codex_cli_rs/\(Self.codexClientVersion) (iOS; arm64)", forHTTPHeaderField: "User-Agent")
            request.setValue("codex_cli_rs", forHTTPHeaderField: "Originator")
            if let accountId = codexAccountId {
                request.setValue(accountId, forHTTPHeaderField: "Chatgpt-Account-Id")
            }
            // [T-codex-prompt-cache-headers] The ChatGPT backend keys prompt
            // cache on the conversation identity carried in these HEADERS, not
            // on the `prompt_cache_key` body field alone. Sending the body
            // field by itself produced a measured 0% cache-hit rate across
            // every multi-turn test on device
            // (0% even for two byte-identical 8.7k-token requests sent
            // back-to-back), which is what motivated this change.
            //
            // Mirrors CLIProxyAPI's codex_executor.go `cacheHelper`, which sets
            // both headers to the same id it writes into `prompt_cache_key`
            // (its `applyCodexHeaders` only falls back to a random Session_id
            // when no cache id exists — EnsureHeader preserves an already-set
            // value). Reusing our derived key keeps one stable id per
            // conversation, which is the property the backend needs.
            if let cacheKey = body["prompt_cache_key"] as? String, !cacheKey.isEmpty {
                request.setValue(cacheKey, forHTTPHeaderField: "Session_id")
                request.setValue(cacheKey, forHTTPHeaderField: "Conversation_id")
            }
        } else if isResponsesAPI {
            // forceResponsesAPI or custom base — /v1/responses on configured base.
            // [T-ios-azure-openai] Azure: build from the Azure endpoint (preserving
            // ?api-version) and auth with the api-key header.
            if isAzure, let azure = azureURL(path: "/responses") {
                url = azure
            } else {
                let base = resolvedAPIBase(customBaseURL ?? "https://api.openai.com", appendV1: appendV1Suffix)
                let v1Path = appendV1Suffix ? "/v1" : ""
                url = try requireURL(URLBuilding.join(base, v1Path, "/responses"))
            }
            request = URLRequest(url: url)
            let token = try await getToken()
            applyKeyAuth(&request, token: token)
        } else {
            // [T-ios-azure-openai] Azure chat-completions variant.
            if isAzure, let azure = azureURL(path: "/chat/completions") {
                url = azure
            } else {
                let base = resolvedAPIBase(customBaseURL ?? "https://api.openai.com", appendV1: appendV1Suffix)
                let v1Path = appendV1Suffix ? "/v1" : ""
                url = try requireURL(URLBuilding.join(base, v1Path, "/chat/completions"))
            }
            request = URLRequest(url: url)
            let token = try await getToken()
            applyKeyAuth(&request, token: token)
        }

        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (key, value) in extraHeaders {
            request.setValue(value, forHTTPHeaderField: key)
        }
        // [T-copilot-per-request-headers] The agent loop's own request path —
        // this is where `X-Initiator: agent` actually matters.
        for (key, value) in perRequestHeaders?(body) ?? [:] {
            request.setValue(value, forHTTPHeaderField: key)
        }
        // [T-codex-client-mask] Applied after extraHeaders/perRequestHeaders so
        // the Codex identity wins — that is the whole point of the toggle, and a
        // relay that gates on the client must not see a user UA instead.
        if shouldApplyCodexClientMask(isResponsesAPI: isResponsesAPI, isCodexOAuth: isCodexOAuth) {
            for (key, value) in applyCodexClientMask(to: &body, streaming: true, request: codexRequest) {
                request.setValue(value, forHTTPHeaderField: key)
            }
        }
        let compatibilityApplied = shouldApplyStandardResponses(isResponsesAPI: isResponsesAPI, isCodexOAuth: isCodexOAuth)
        let hadCustomUA = extraHeaders.keys.contains { $0.caseInsensitiveCompare("User-Agent") == .orderedSame }
        if compatibilityApplied { applyStandardResponses(to: &body, request: &request, streaming: true) }
        let compatibilityUASource = compatibilityApplied ? (hadCustomUA ? "custom" : "minis")
            : (codexRequest?.profile.rawValue ?? (shouldApplyCodexClientMask(isResponsesAPI: isResponsesAPI, isCodexOAuth: isCodexOAuth) ? "legacy_full" : (hadCustomUA ? "custom" : (isCodexOAuth ? "official_oauth" : "default"))))
        // [T-ios-openai-body-oom] Must run BEFORE serializing: an out-of-memory
        // inside JSONSerialization aborts the process and cannot be caught. This
        // is the agent loop's request path, where the body grows with every turn.
        // [T-request-failure-diagnostic] Failure-only metadata from the FINAL body.
        // This local, nonescaping function never reaches the SSE pump, so a live
        // stream does not retain an extra conversation-sized body for diagnostics.
        func diagnoseFailure(_ stage: OpenAIRequestFailureDiagnostic.Stage,
                             response: HTTPURLResponse? = nil,
                             responseBody: String? = nil, error: Error? = nil) {
            if let line = OpenAIRequestFailureDiagnostic.line(
                body: body, isResponsesAPI: isResponsesAPI,
                providerId: providerInstanceId, url: url,
                encodedBytes: request.httpBody?.count, stage: stage,
                response: response, responseBody: responseBody, error: error,
                identityRetry: identityRetry) {
                logger.warning("[RequestFailureDiag] \(line)")
                // Same failure-only cancellation/rate gate as the existing diagnostic.
                let compatibilityLine = ProviderResponsesCompatibility.diagnostic(
                    mode: responsesCompatibilityMode, applied: compatibilityApplied || codexRequest != nil,
                    ua: compatibilityUASource, scope: codexRequest?.scope ?? standardResponsesScope(),
                    status: response?.statusCode, body: responseBody)
                logger.warning("[ResponsesCompatibilityDiag] \(compatibilityLine)")
            }
        }
        do {
            try guardRequestBodySize(body, context: "streamRaw")
        } catch {
            diagnoseFailure(.sizeGuard, error: error)
            throw error
        }

        // BEGIN TURN CONTINUATION WIRE
        // Turn handling is independent of capacity compaction. Only this scoped
        // request may rewrite; the local transcript and identities stay unchanged.
        if let state = ProviderTurnRun.continuationRequest, let run = ProviderTurnRun.current,
           run.usesContinuation, !ProviderTurnRun.isRecoverySummary,
           let context = turnCompactionContext, isResponsesAPI {
            try Task.checkCancellation()
            guard await run.enabled(), await context.validate() else {
                throw ProviderTurnLimitRejection(limit: nil, confirmedServerRejection: false).stopped(.scopeChanged)
            }
            let before = ProviderTurnContinuationCodec.count(body: body, responses: true)
            let scope = context.scope(responses: true)
            let known = ProviderTurnHistory.shared.row(scope)
            let anticipates = known?.continuationTrigger.map { before >= $0 } ?? false
            let rewrite = state.forceRewrite || run.continuationActive(scope) || anticipates
            state.record(before: before, after: before, rewritten: false)
            if rewrite {
                run.markRewritingStream()
                state.trace?.event("begin", ["trigger": anticipates ? "learned_limit" : "active_limit"])
                state.trace?.event("rewrite_begin", ["before":String(before), "route":"responses"])
                state.step("rewrite")
                var sizeCheck = false
                do {
                    let result = try ProviderTurnContinuationCodec.rewrite(body, responses: true, taskIndices: state.originalTaskIndices())
                    body = result.body
                    sizeCheck = true
                    state.step("size_guard")
                    try guardRequestBodySize(body, context: "turnContinuation")
                    state.record(before: result.before, after: result.after, rewritten: true)
                    run.activateContinuation(scope)
                    state.trace?.event("rewrite_end", ["outcome":"success", "before":String(result.before), "after":String(result.after)])
                } catch is CancellationError { throw CancellationError() }
                catch {
                    try Task.checkCancellation()
                    let stop: ProviderTurnLimitRejection.Stop
                    let reason: String
                    if let failure = error as? ProviderTurnContinuationCodec.Failure {
                        reason = failure.rawValue
                        switch failure {
                        case .unsupportedAPI: stop = .unsupportedRoute
                        case .incompleteHistory: stop = .invalidHistory
                        case .unsupportedItem: stop = .unsupportedContent
                        case .remoteReference: stop = .externalHistory
                        case .invalidJSON: stop = .invalidEncoding
                        case .incompleteTools: stop = .brokenTools
                        case .alreadyRewritten: stop = .duplicateRecord
                        case .noHistory: stop = .noEarlierHistory
                        case .noSafeBoundary: stop = .noSafeCut
                        case .budgetExceeded: stop = .historyBudget
                        case .noReduction: stop = .notReduced
                        }
                    } else {
                        stop = sizeCheck ? .requestSize : .unavailable
                        reason = sizeCheck ? "size_guard" : "unknown"
                    }
                    state.trace?.event("rewrite_end", ["outcome":"failed", "reason":reason, "before":String(before)])
                    throw ProviderTurnLimitRejection(limit: known?.limit, responses: true, confirmedServerRejection: false).stopped(stop)
                }
            }
            try Task.checkCancellation()
            guard await run.enabled(), await context.validate() else {
                throw ProviderTurnLimitRejection(limit: nil, confirmedServerRejection: false).stopped(.scopeChanged)
            }
            try Task.checkCancellation()
            if rewrite { state.step("encode") }
        }

        // END TURN CONTINUATION WIRE

        // [T-codex-speed-tier] Build the routing hint from the final agent
        // request body, after any Responses continuation rewrite.
        if isCodexOAuth { Self.applyCodexRoutingHint(to: &request, body: body) }
        // Use .sortedKeys so every request with the same body produces byte-identical
        // JSON, letting DeepSeek's prefix-based disk cache match from the 0th token.
        // Without this, Swift's dictionary iteration order randomizes top-level /
        // nested key order across calls and the cache misses on every request.
        do {
            request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        } catch {
            diagnoseFailure(.encoding, error: error)
            throw error
        }

        #if DEBUG
        // Capture the actual on-wire body bytes for debug.llmRequests, so parity
        // checks can compare exactly what DeepSeek received (byte-for-byte).
        //
        // Skip the capture on very large bodies: this makes a full second copy of
        // the serialized request as a String, so on a long conversation it doubles
        // the very allocation that D.2 crashes on. Release is unaffected (the whole
        // block is DEBUG-only), but a debug build should not OOM where the shipped
        // build would not. Byte-parity checks are done on ordinary-sized requests.
        if let onWireBody = request.httpBody {
            if onWireBody.count <= Self.maxDebugCaptureBytes,
               let bodyStr = String(data: onWireBody, encoding: .utf8) {
                LastAPIRequestBody.shared.set(bodyStr, provider: "OpenAI")
            } else {
                LastAPIRequestBody.shared.set(
                    "<body omitted: \(onWireBody.count) bytes exceeds the debug capture limit>",
                    provider: "OpenAI"
                )
            }
        }
        let maskedHeaders: [String: String] = (request.allHTTPHeaderFields ?? [:]).reduce(into: [:]) { acc, pair in
            acc[pair.key] = pair.key == "Authorization" ? "Bearer ***" : pair.value
        }
        LastAPIRequestBody.shared.setRequestMeta(
            url: url.absoluteString,
            method: "POST",
            headers: maskedHeaders
        )
        logOutgoingRequest(url: url, headers: request.allHTTPHeaderFields, body: body)
        #endif

        // [T-ios-stream-connection-reuse] Own session for this stream; see
        // `makeStreamingSession()`. This is the agent loop's request path — the
        // one the 22:11 stall happened on.
        let session = makeStreamingSession(rejectRedirects: partialRepair != nil || chatAPIContext != nil)
        let byteStream: URLSession.AsyncBytes
        let response: URLResponse
        // BEGIN TURN RETRY SEND
        let retryRequest = ProviderTurnRun.continuationRequest
        if let state = retryRequest, state.snapshot()?.rewritten == true {
            guard let context = turnCompactionContext, let run = ProviderTurnRun.current,
                  await context.validate(), await run.enabled(), !Task.isCancelled else {
                session.finishTasksAndInvalidate()
                try Task.checkCancellation()
                throw ProviderTurnLimitRejection(limit: nil, responses: true, confirmedServerRejection: false).stopped(.scopeChanged)
            }
            state.step("transport")
            state.trace?.event("retry_begin", ["route":"responses", "bytes":String(request.httpBody?.count ?? 0)])
        }
        // END TURN RETRY SEND
        do {
            try Task.checkCancellation()
            if let codexRequest, !(await codexCompatibilityIsCurrent(codexRequest, beforeOutput: true)) {
                throw ProviderChatAPIError.requestScopeChanged
            }
            // Re-check after rebuilding the request; an earlier check before the
            // delay or JSON encoding cannot authorize a revoked credential.
            if let (run, context) = partialRepair {
                guard isResponsesAPI, codexRequest == nil, identityRetry == 0,
                      !isOAuth, !isCodexOAuth, !isAzure, !codexClientMask, perRequestHeaders == nil,
                      overrideExtraBody.isEmpty, !extraHeaders.keys.contains(where: {
                          ["authorization", "api-key", "x-api-key"].contains($0.lowercased())
                      }),
                      !ProviderTurnRun.isRecoverySummary, !run.usesContinuation, !run.usesReducedMarker(),
                      run.hasSummaryRecovery(), ProviderTurnRun.current === run,
                      let attempt = ProviderTurnRun.summaryRequest, attempt.blocksPartialReplay(),
                      turnCompactionContext === context, await context.validate(),
                      await MainActor.run(body: { context.confirm() && run.ownsTurn() && run.enabled() }),
                      turnCompactionContext === context, !run.hasStreamEvents(), !Task.isCancelled else {
                    try Task.checkCancellation()
                    throw ProviderChatAPIError.requestScopeChanged
                }
            }
            (byteStream, response) = try await session.bytes(for: request)
        } catch {
            session.finishTasksAndInvalidate()
            diagnoseFailure(.transport, error: error)
            throw error
        }
        if isCodexOAuth, let http = response as? HTTPURLResponse { quotaObservation?.receive(http) }
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
        // The negotiated stream may exist before headers. Only a real response sets HTTP.
        turnAttempt?.step((200..<300).contains(statusCode) ? "receive" : "http_read", http: statusCode)
        // BEGIN TURN RETRY HEADERS
        if let state = retryRequest, state.snapshot()?.rewritten == true {
            let requestID = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "x-request-id")
            state.trace?.event("retry_headers", ["http":String(statusCode),
                "request_hash":requestID.map { CompactLifecycleTrace.fingerprint(String($0.prefix(256))) } ?? "none"])
        }
        // END TURN RETRY HEADERS

        if !(200..<300).contains(statusCode) {
            var body = ""
            do {
                for try await line in byteStream.lines {
                    guard (codexRequest == nil && chatAPIContext == nil && (turnCompactionContext == nil || ProviderTurnRun.current == nil))
                            || body.utf8.count + line.utf8.count <= 16_384 else {
                        session.finishTasksAndInvalidate()
                        throw ProviderChatAPIError.unverified
                    }
                    body += line
                }
            } catch {
                diagnoseFailure(.httpRead, response: response as? HTTPURLResponse, error: error)
                throw error
            }
            session.finishTasksAndInvalidate()
            retryRequest?.step("http", http: statusCode)
            diagnoseFailure(.http, response: response as? HTTPURLResponse, responseBody: body)
            if ProviderClientAdmissionRejection.matches(status: statusCode, body: body) {
                // This is an HTTP-entry rejection: no parser/event/tool stream
                // exists yet. Change only the wire profile once, never the key
                // or stable installation/session identity.
                if identityRetry == 0, let codexRequest,
                   await codexCompatibilityIsCurrent(codexRequest, beforeOutput: true),
                   codexRequest.correct(status: statusCode, body: body, allowed: true) {
                    try Task.checkCancellation()
                    logger.info("[CodexCompatibility] correction=1 profile=\(codexRequest.profile.rawValue) http=403")
                    return try await streamRaw(body: originalBody, isResponsesAPI: isResponsesAPI,
                        identityRetry: identityRetry, compatibilityRequest: codexRequest)
                }
                let safe = mapHTTPError(statusCode: statusCode, body: body).errorDescription ?? "[403] client_not_allowed"
                throw ProviderClientAdmissionRejection(message: safe)
            }
            if ProviderTurnRun.current != nil,
               ProviderContextCapacityRejection.matches(status: statusCode, body: body) {
                // mapHTTPError already scrubs keys and echoed authentication details.
                let safe = mapHTTPError(statusCode: statusCode, body: body).errorDescription ?? "context_length_exceeded"
                if var rejection = ProviderContextCapacityRejection.parse(status: statusCode, body: body, safeMessage: safe) {
                    if let context = turnCompactionContext {
                        rejection.originIsCurrent = { await context.validate() }
                    }
                    throw rejection
                }
            }
            // Classification is evidence, not permission to act. Keep this exact
            // structured rejection even with the independent recovery switch off;
            // only the agent wrapper may authorize a summary/retry.
            if var rejection = ProviderTurnLimitRejection.parse(status: statusCode, body: body) {
                rejection.responses = isResponsesAPI
                rejection.httpStatus = statusCode
                throw rejection
            }
            if chatAPIContext != nil,
               let target=ProviderChatEndpointRejection.target(status:statusCode,body:body,fromChat:!isResponsesAPI) {
                throw ProviderChatEndpointRejection(target:target)
            }
            // [T-codex-identity-selfheal] Identity-level 403: the relay has
            // blacklisted this installation id, so the same request can only
            // fail again. Burn the id and re-issue ONCE with a fresh one. The
            // whole build path re-runs, so headers and the body's
            // client_metadata are regenerated from the same context and stay
            // consistent with each other.
            if identityRetry < CodexClientMask.identityRetryLimit,
               (codexRequest?.attempts ?? 0) == 0,
               (codexRequest == nil || codexRequest?.profile == .legacy),
               shouldApplyCodexClientMask(isResponsesAPI: isResponsesAPI, isCodexOAuth: isCodexOAuth),
               CodexClientMask.isIdentityRejection(statusCode: statusCode, body: body) {
                let id = providerInstanceId ?? "unscoped"
                CodexClientMask.resetInstallationId(providerId: id)
                CodexClientMask.logOutgoingRequestRejectedIdentity(statusCode: statusCode)
                return try await streamRaw(body: originalBody,
                                           isResponsesAPI: isResponsesAPI,
                                           identityRetry: identityRetry + 1)
            }
            let error = mapHTTPError(statusCode: statusCode, body: body)
            if statusCode == 429, case .rateLimited = error {
                OrdinaryRetryHints.current?.record(retryAfter: (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After"))
            }
            throw error
        }

        let lineStream = AsyncThrowingStream<String, Error> { continuation in
            let task = Task {
                var proof = codexRequest == nil ? nil : CodexClientCompatibility.StreamProof()
                do {
                    for try await line in byteStream.lines {
                        try Task.checkCancellation()
                        proof?.observe(line)
                        continuation.yield(line)
                    }
                    try Task.checkCancellation()
                    if let codexRequest, proof?.isComplete == true {
                        let allowed = await self.codexCompatibilityIsCurrent(codexRequest, beforeOutput: false)
                        let stored = codexRequest.remember(complete: true, allowed: allowed && !Task.isCancelled)
                        logger.info("[CodexCompatibility] complete=1 remembered=\(stored ? 1 : 0) profile=\(codexRequest.profile.rawValue)")
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            // [T-ios-stream-connection-reuse] Cancel the pump AND tear down
            // this stream's session. Fires on normal finish, thrown error, and
            // consumer cancellation alike, so the connection is never returned
            // to a pool that could hand it to a later request.
            continuation.onTermination = { _ in
                task.cancel()
                session.finishTasksAndInvalidate()
            }
        }

        return (lineStream, statusCode)
    }

    // MARK: - Request Building

    /// Whether this provider should use the Chat Completions API shape.
    /// True for API key mode and for manual OAuth with custom base URL,
    /// unless `forceResponsesAPI` is set (Responses API provider type).
    var usesChatCompletionsAPI: Bool {
        if forceResponsesAPI { return false }
        if !isOAuth { return true }
        // Manual OAuth with custom base URL uses Chat Completions API
        if customBaseURL != nil { return true }
        return false
    }

    private func buildRequest(
        systemPrompt: String?,
        messages: [[String: Any]],
        tools: [[String: Any]]?,
        maxTokens: Int,
        stream: Bool,
        codexRequest: CodexClientCompatibility.Request? = nil
    ) async throws -> URLRequest {
        if usesChatCompletionsAPI {
            return try await buildChatCompletionsRequest(
                systemPrompt: systemPrompt,
                messages: messages,
                tools: tools,
                maxTokens: maxTokens,
                stream: stream
            )
        } else {
            return try await buildResponsesAPIRequest(
                systemPrompt: systemPrompt,
                messages: messages,
                tools: tools,
                maxTokens: maxTokens,
                stream: stream,
                codexRequest: codexRequest
            )
        }
    }

    private func buildChatCompletionsRequest(
        systemPrompt: String?,
        messages: [[String: Any]],
        tools: [[String: Any]]?,
        maxTokens: Int,
        stream: Bool
    ) async throws -> URLRequest {
        let url: URL
        if isAzure, let azure = azureURL(path: "/chat/completions") {
            url = azure
        } else {
            // [T-model-use-endpoint-override] honor the absolute-path override
            url = try requireEndpointURL(defaultPath: "/chat/completions")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let token = try await getToken()
        applyKeyAuth(&request, token: token)
        for (key, value) in extraHeaders {
            request.setValue(value, forHTTPHeaderField: key)
        }
        // [T-copilot-per-request-headers] This builder takes `messages` rather
        // than an assembled body, so hand the hook the same `messages` key the
        // other two sites carry — the closure only ever reads the message list.
        for (key, value) in perRequestHeaders?(["messages": messages]) ?? [:] {
            request.setValue(value, forHTTPHeaderField: key)
        }

        var allMessages = messages
        if let sys = systemPrompt, !sys.isEmpty {
            allMessages.insert(["role": "system", "content": sys], at: 0)
        }

        var body: [String: Any] = [
            "model": model.id,
            "messages": allMessages,
            "stream": stream,
        ]
        if useOpenRouterCompat {
            body["max_tokens"] = maxTokens
        } else {
            body["max_completion_tokens"] = maxTokens
            if stream {
                body["stream_options"] = ["include_usage": true]
            }
        }
        // [GH#191] See the matching block in OpenAIAgentProvider — OpenRouter
        // requires an explicit cache_control breakpoint for Claude or nothing is
        // cached. Same host + `anthropic/` gate, so no other model is affected.
        if needsOpenRouterAnthropicCacheControl {
            body["cache_control"] = ["type": "ephemeral"]
        }
        if let tools, !tools.isEmpty {
            body["tools"] = tools
        }
        // [T-model-use-chat-passthrough GH#72] Merge user-supplied extra body
        // fields verbatim (no OpenAI→native conversion — callers own the shape).
        // User keys win over our defaults, but `model` is force-kept so a stray
        // override can't misroute the call. Mirrors generateImage's merge.
        // [T-xai-priority-processing] xAI Priority Processing. Placed BEFORE the
        // chatExtraBody merge so an explicit `extra_body.service_tier` from the
        // agent still wins, per the documented "user keys win" contract. Omitted
        // entirely when off, so non-priority bodies are unchanged.
        if sendsPriorityServiceTier {
            body["service_tier"] = "priority"
        }
        // [T-model-custom-params] Before the chatExtraBody merge, so a
        // `model_use` passthrough still overrides a stored per-model value.
        applyModelOverrides(to: &body)
        if !chatExtraBody.isEmpty {
            for (k, v) in chatExtraBody { body[k] = v }
            body["model"] = model.id
        }

        // [T-ios-openai-body-oom] See streamRaw — carries the conversation too.
        try guardRequestBodySize(body, context: "chatCompletions")

        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])

        #if DEBUG
        logOutgoingRequest(url: url, headers: request.allHTTPHeaderFields, body: body)
        // Capture into LastAPIRequestBody so debug.llmRequests sees the
        // standard streamMessage / sendMessage path (not just streamRaw).
        // Compact / title generation go through this build path; without
        // capture here, those requests never appear in the ring.
        if let onWireBody = request.httpBody,
           let bodyStr = String(data: onWireBody, encoding: .utf8) {
            LastAPIRequestBody.shared.set(bodyStr, provider: "OpenAI")
        }
        let maskedHeaders: [String: String] = (request.allHTTPHeaderFields ?? [:]).reduce(into: [:]) { acc, pair in
            acc[pair.key] = pair.key == "Authorization" ? "Bearer ***" : pair.value
        }
        LastAPIRequestBody.shared.setRequestMeta(
            url: url.absoluteString,
            method: "POST",
            headers: maskedHeaders
        )
        #endif

        return request
    }

    private func buildResponsesAPIRequest(
        systemPrompt: String?,
        messages: [[String: Any]],
        tools: [[String: Any]]?,
        maxTokens: Int,
        stream: Bool,
        codexRequest: CodexClientCompatibility.Request? = nil
    ) async throws -> URLRequest {
        let url: URL
        let isCodexOAuth = !forceResponsesAPI && isOAuth && customBaseURL == nil

        if isCodexOAuth {
            // Codex OAuth — hardcoded ChatGPT backend endpoint
            url = URL(string: "https://chatgpt.com/backend-api/codex/responses")!
        } else if isAzure, let azure = azureURL(path: "/responses") {
            url = azure   // [T-ios-azure-openai]
        } else {
            // forceResponsesAPI or custom base — use /v1/responses on the
            // configured base. [T-model-use-endpoint-override] honors the
            // absolute-path override (never reaches the Codex branch above).
            url = try requireEndpointURL(defaultPath: "/responses")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let token = try await getToken()
        applyKeyAuth(&request, token: token)

        if isCodexOAuth {
            request.setValue(Self.codexClientVersion, forHTTPHeaderField: "Version")
            request.setValue("responses=experimental", forHTTPHeaderField: "Openai-Beta")
            request.setValue("codex_cli_rs/\(Self.codexClientVersion) (iOS; arm64)", forHTTPHeaderField: "User-Agent")
            request.setValue("codex_cli_rs", forHTTPHeaderField: "Originator")
            if let accountId = codexAccountId {
                request.setValue(accountId, forHTTPHeaderField: "Chatgpt-Account-Id")
            }
        }

        for (key, value) in extraHeaders {
            request.setValue(value, forHTTPHeaderField: key)
        }
        // [T-copilot-per-request-headers] Responses-API shape: the message list
        // travels as `input`, so pass it under that key — the hook checks both.
        for (key, value) in perRequestHeaders?(["input": messages]) ?? [:] {
            request.setValue(value, forHTTPHeaderField: key)
        }

        var body: [String: Any] = [
            "model": model.id,
            "stream": stream,
            "store": false,
            "parallel_tool_calls": true,
            "input": messages,
        ]
        // [T-responses-max-output-tokens] Same injection (and same Codex
        // exclusion) as the agent path in OpenAIAgentProvider: without the
        // field, third-party Responses vendors fall back to their own small
        // output defaults and truncate. This builder covers the offload /
        // non-agent callers (title generation, model-use bridge, …), which
        // received maxTokens but never wrote it into the body. Codex OAuth is
        // excluded — its body shape is part of the codex_cli fingerprint.
        if maxTokens > 0, !isCodexOAuth {
            body["max_output_tokens"] = maxTokens
        }
        // Include encrypted reasoning only for Codex OAuth
        if isCodexOAuth {
            body["include"] = ["reasoning.encrypted_content"]
            body["reasoning"] = ["effort": "low"]
        }
        // [T-codex-fast-mode] User-toggled Fast Mode ("..." menu). Wire value
        // verified against codex_cli_rs source: ServiceTier::Fast.
        // request_value() == "priority" ("fast" is only the UI name).
        // Broadened to every Responses-API flavor (this builder is the
        // Responses path) gated on a gpt-family model id. ~1.5x faster,
        // 2x credit burn on the subscription.
        // [T-codex-speed-tier] Standard omits service_tier; Fast uses
        // priority; Ultrafast falls back to Fast unless the model catalogue
        // or official whitelist supports it.
        if let tier = SpeedTierSettings.responsesServiceTier(
            stored: SpeedTierSettings.storedTier(), modelId: model.id) {
            body["service_tier"] = tier
        }
        if let note = SpeedTierSettings.ultrafastUnsupportedNote(
            stored: SpeedTierSettings.storedTier(), modelId: model.id) {
            logger.info("[SpeedTier] \(note)")
        }
        if let sys = systemPrompt, !sys.isEmpty {
            body["instructions"] = sys
        }
        if let tools, !tools.isEmpty {
            body["tools"] = tools
            body["tool_choice"] = "auto"
        }
        // [T-model-use-chat-passthrough GH#72] Same verbatim merge as the
        // chat-completions builder. Skipped for Codex OAuth — its body shape
        // is part of the client fingerprint and must stay untouched.
        // [T-xai-priority-processing] xAI Priority Processing on the Responses
        // path. Cannot collide with the [T-codex-fast-mode] block above: that
        // one is gated on a gpt-family model id, and xAI models are grok-*.
        if sendsPriorityServiceTier {
            body["service_tier"] = "priority"
        }
        // [T-model-custom-params] Same placement as the chat path. Skipped for
        // Codex OAuth for the same reason chatExtraBody is: that backend takes
        // a fixed request shape and rejects unexpected sampling fields.
        if !isCodexOAuth { applyModelOverrides(to: &body) }
        if !chatExtraBody.isEmpty && !isCodexOAuth {
            for (k, v) in chatExtraBody { body[k] = v }
            body["model"] = model.id
        }

        // [T-codex-client-mask] Same identity as the agent stream path. Placed
        // last so a user-supplied extra-body cannot leave a half-filled
        // `client_metadata` behind, and before serialization so it is on the wire.
        if shouldApplyCodexClientMask(isResponsesAPI: true, isCodexOAuth: isCodexOAuth) {
            for (key, value) in applyCodexClientMask(to: &body, streaming: stream, request: codexRequest) {
                request.setValue(value, forHTTPHeaderField: key)
            }
        }

        if shouldApplyStandardResponses(isResponsesAPI: true, isCodexOAuth: isCodexOAuth) {
            applyStandardResponses(to: &body, request: &request, streaming: stream)
        }

        // [T-ios-openai-body-oom] See streamRaw — carries the conversation too.
        try guardRequestBodySize(body, context: "responsesAPI")

        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        if isCodexOAuth {
            Self.applyCodexRoutingHint(to: &request, body: body)
        }

        #if DEBUG
        logOutgoingRequest(url: url, headers: request.allHTTPHeaderFields, body: body)
        #endif

        return request
    }

    // MARK: - Debug Logging

    #if DEBUG
    private func logOutgoingRequest(url: URL, headers: [String: String]?, body: [String: Any]) {
        var parts: [String] = []
        parts.append("📤 OpenAI Request")
        parts.append("  url: \(url.absoluteString)")
        parts.append("  model: \(body["model"] ?? "?")")
        parts.append("  stream: \(body["stream"] ?? "?")")
        // "Codex" only for the real ChatGPT/Codex backend (OAuth + official base
        // + Responses path). Other OAuth providers that flow through
        // OpenAIProvider (xAI, Kimi Code, …) are plain "OAuth" — the old label
        // hardcoded "Codex" and mislabeled their requests.
        let isCodexBackend = isOAuth && !forceResponsesAPI && customBaseURL == nil && !usesChatCompletionsAPI
        let modeLabel = forceResponsesAPI ? "Responses API"
            : isOAuth ? (isCodexBackend ? "OAuth (Codex)" : "OAuth") : "API Key"
        parts.append("  authMode: \(modeLabel)")

        if let accountId = codexAccountId {
            parts.append("  accountId: \(accountId)")
        }

        // Headers (mask Authorization)
        if let headers {
            for (key, val) in headers.sorted(by: { $0.key < $1.key }) {
                let display = key == "Authorization" ? "Bearer ***" : val
                parts.append("  header: \(key): \(display)")
            }
        }

        if let instructions = body["instructions"] as? String {
            let preview = String(instructions.prefix(200))
            parts.append("  instructions: \"\(preview)\"" + (instructions.count > 200 ? "..." : ""))
        }

        if let input = body["input"] as? [[String: Any]] {
            parts.append("  input messages: \(input.count)")
        } else if let messages = body["messages"] as? [[String: Any]] {
            parts.append("  messages: \(messages.count)")
        }

        if let tools = body["tools"] as? [[String: Any]] {
            let names = tools.compactMap { $0["name"] as? String }
            parts.append("  tools: [\(names.joined(separator: ", "))]")
        }

        // Full body as pretty JSON (for the debug logger preview only; the raw on-wire
        // body is captured separately in streamRaw so debug.llmRequests reflects
        // exactly what hit the network).
        if let data = try? JSONSerialization.data(withJSONObject: body, options: [.prettyPrinted, .sortedKeys]),
           let str = String(data: data, encoding: .utf8) {
            let truncated = String(str.prefix(3000))
            parts.append("  Full Body:")
            parts.append(truncated)
            if str.count > 3000 {
                parts.append("  ... (\(str.count) chars total)")
            }
        }

        logger.debug("\(parts.joined(separator: "\n"))")
    }
    #endif

    // MARK: - Message Serialization

    /// Convert an LLMMessage to an OpenAI-compatible message dict.
    /// If the message has image attachments, uses the multi-part content array format.
    static func openAIMessageDict(_ msg: LLMMessage) -> [String: Any] {
        guard !msg.images.isEmpty || !msg.audios.isEmpty else {
            return ["role": msg.role.rawValue, "content": msg.content]
        }
        var parts: [[String: Any]] = []
        for img in msg.images {
            let dataURL = "data:\(img.mimeType);base64,\(img.data.base64EncodedString())"
            parts.append([
                "type": "image_url",
                "image_url": ["url": dataURL]
            ])
        }
        for audio in msg.audios {
            // GH#67: official Chat Completions audio-input shape.
            parts.append([
                "type": "input_audio",
                "input_audio": ["data": audio.base64Data, "format": audio.format]
            ])
        }
        if !msg.content.isEmpty {
            parts.append(["type": "text", "text": msg.content])
        }
        return ["role": msg.role.rawValue, "content": parts]
    }

    /// Responses-API counterpart of `openAIMessageDict`. The Responses API
    /// rejects Chat-Completions-shaped content blocks: `text` must be
    /// `input_text`, and image blocks must be `input_image` with `image_url`
    /// as a string (not `{url: ...}`). Mirrors the shape emitted by
    /// `OpenAIAgentProvider.convertMessagesResponsesAPI` for the agent path,
    /// so plain `streamMessage` calls (minis-model-use, title gen, etc.)
    /// land the same Codex backend without a 400 on `image_url`.
    static func responsesAPIMessageDict(_ msg: LLMMessage) -> [String: Any] {
        if msg.images.isEmpty && msg.audios.isEmpty {
            return ["role": msg.role.rawValue, "content": msg.content]
        }
        var parts: [[String: Any]] = []
        for img in msg.images {
            let dataURL = "data:\(img.mimeType);base64,\(img.data.base64EncodedString())"
            parts.append([
                "type": "input_image",
                "image_url": dataURL,
            ])
        }
        for audio in msg.audios {
            // GH#67: the Responses API keeps the SAME nested input_audio shape
            // as Chat Completions ({data, format}), unlike input_image which
            // flattens image_url to a string.
            parts.append([
                "type": "input_audio",
                "input_audio": ["data": audio.base64Data, "format": audio.format]
            ])
        }
        if !msg.content.isEmpty {
            parts.append(["type": "input_text", "text": msg.content])
        }
        return ["role": msg.role.rawValue, "content": parts]
    }

    // MARK: - Token

    private func getToken() async throws -> String {
        switch authMode {
        case .apiKey(let key):
            return key
        case .oauth(let provider):
            return try await provider()
        }
    }

    // MARK: - Response Parsing (non-streaming)

    private func parseChatCompletionsResult(_ json: [String: Any]) -> LLMResponse {
        let choices = json["choices"] as? [[String: Any]] ?? []
        let message = choices.first?["message"] as? [String: Any] ?? [:]
        let stopReason = choices.first?["finish_reason"] as? String
        let usage = (json["usage"] as? [String: Any]).map { parseChatCompletionsUsage($0) }

        var text = ""
        var attachments: [LLMMediaAttachment] = []

        // content may be a string or an array of content blocks
        if let stringContent = message["content"] as? String {
            text = stringContent
        } else if let arrayContent = message["content"] as? [[String: Any]] {
            for block in arrayContent {
                let blockType = block["type"] as? String ?? ""
                if blockType == "text", let t = block["text"] as? String {
                    text += t
                } else if blockType == "image_url",
                          let imgObj = block["image_url"] as? [String: Any],
                          let url = imgObj["url"] as? String,
                          let attachment = Self.parseDataURL(url, mediaType: .image) {
                    attachments.append(attachment)
                }
            }
        }

        // OpenRouter returns images in a separate "images" field on the message
        if let images = message["images"] as? [[String: Any]] {
            for img in images {
                if let imgObj = img["image_url"] as? [String: Any],
                   let url = imgObj["url"] as? String,
                   let attachment = Self.parseDataURL(url, mediaType: .image) {
                    attachments.append(attachment)
                }
            }
        }

        var response = LLMResponse(text: text, stopReason: stopReason, usage: usage)
        response.mediaAttachments = attachments
        return response
    }

    /// Parse a data URL (e.g. "data:image/png;base64,iVBOR...") into an LLMMediaAttachment.
    private static func parseDataURL(_ url: String, mediaType: LLMMediaAttachment.MediaType) -> LLMMediaAttachment? {
        // data:<mime>;base64,<data>
        guard url.hasPrefix("data:") else { return nil }
        let rest = url.dropFirst(5) // drop "data:"
        guard let semicolonIdx = rest.firstIndex(of: ";"),
              let commaIdx = rest.firstIndex(of: ",") else { return nil }
        let mimeType = String(rest[rest.startIndex..<semicolonIdx])
        let b64String = String(rest[rest.index(after: commaIdx)...])
        guard let data = Data(base64Encoded: b64String) else { return nil }
        return LLMMediaAttachment(type: mediaType, mimeType: mimeType, data: data)
    }

    private func parseResponsesAPIResult(_ json: [String: Any]) -> LLMResponse {
        var text = ""
        if let output = json["output"] as? [[String: Any]] {
            for item in output {
                if let content = item["content"] as? [[String: Any]] {
                    for c in content {
                        if let t = c["text"] as? String { text += t }
                    }
                }
            }
        }
        let usage = (json["usage"] as? [String: Any]).map { parseResponsesAPIUsageDict($0) }
        return LLMResponse(text: text, stopReason: json["status"] as? String, usage: usage)
    }

    // MARK: - SSE Parsing Helpers

    func parseResponsesAPITextDelta(_ event: [String: Any]) -> String? {
        let type = event["type"] as? String
        if type == "response.output_text.delta" {
            return event["delta"] as? String
        }
        return nil
    }

    func parseResponsesAPIUsage(_ event: [String: Any]) -> LLMUsage? {
        let type = event["type"] as? String
        if type == "response.completed",
           let response = event["response"] as? [String: Any],
           let usage = response["usage"] as? [String: Any] {
            return parseResponsesAPIUsageDict(usage)
        }
        return nil
    }

    // MARK: - Usage Parsing

    private func parseChatCompletionsUsage(_ usage: [String: Any]) -> LLMUsage {
        // DeepSeek reports cache hits at `usage.prompt_cache_hit_tokens` instead
        // of the OpenAI-native `prompt_tokens_details.cached_tokens`.
        let cacheRead = (usage["prompt_tokens_details"] as? [String: Any])?["cached_tokens"] as? Int
            ?? (usage["prompt_cache_hit_tokens"] as? Int)
        // OpenAI/DeepSeek `prompt_tokens` is the FULL input (cached + fresh), so
        // subtract the cached portion to keep `inputTokens` meaning fresh-only —
        // matching the Anthropic convention. Otherwise the cached tokens get
        // counted twice in `input + cacheRead` (deflates the cache-hit rate).
        // Guard: only subtract when it stays non-negative; no cache field → unchanged.
        let promptTokens = usage["prompt_tokens"] as? Int ?? 0
        let freshInput = (cacheRead.map { promptTokens - $0 }).flatMap { $0 >= 0 ? $0 : nil } ?? promptTokens
        return LLMUsage(
            inputTokens: freshInput,
            outputTokens: usage["completion_tokens"] as? Int ?? 0,
            cacheCreationInputTokens: nil,
            cacheReadInputTokens: cacheRead
        )
    }

    private func parseResponsesAPIUsageDict(_ usage: [String: Any]) -> LLMUsage {
        let cacheRead = (usage["input_tokens_details"] as? [String: Any])?["cached_tokens"] as? Int
        // `input_tokens` is the FULL input (cached subset included); subtract the
        // cached portion so `inputTokens` is fresh-only (see parseChatCompletionsUsage).
        let totalInput = usage["input_tokens"] as? Int ?? 0
        let freshInput = (cacheRead.map { totalInput - $0 }).flatMap { $0 >= 0 ? $0 : nil } ?? totalInput
        return LLMUsage(
            inputTokens: freshInput,
            outputTokens: usage["output_tokens"] as? Int ?? 0,
            cacheCreationInputTokens: nil,
            cacheReadInputTokens: cacheRead
        )
    }

    // MARK: - Image Generation (/images/generations)

    /// Call the `/images/generations` endpoint to generate images.
    ///
    /// Request: `{ model, prompt, n, size?, quality?, response_format }` (OpenAI-compatible)
    /// Response: `{ data: [{ url?, b64_json?, revised_prompt? }] }`
    ///
    /// Always requests `b64_json` so we get the image data inline without needing to fetch URLs.
    // MARK: - Raw Passthrough [T-model-use-passthrough-mode]

    /// Result of a raw passthrough call: unparsed response bytes + HTTP status
    /// + the fully-assembled URL that was actually hit (surfaced to the caller
    /// per the passthrough-mode contract).
    struct RawPassthroughResult {
        let data: Data
        let status: Int
        let contentType: String?
        let url: String
    }

    /// Execute a verbatim request against this provider instance's base URL
    /// with the instance's credentials. The response is returned UNPARSED —
    /// passthrough mode's output contract is raw bytes; the caller (agent or
    /// follow-up script) owns interpretation.
    ///
    /// - endpoint: absolute path ("/x/y?q=1", replaces the whole URL path) or
    ///   relative segment (joined after base [+/v1] like modeled endpoints).
    ///   nil → the default chat/completions path.
    /// - headers: applied LAST → same-name REPLACE semantics over every
    ///   default (including Authorization/Content-Type), per design.
    func rawPassthroughRequest(
        endpoint: String?,
        method: String,
        headers: [String: String],
        bodyObject: [String: Any]?
    ) async throws -> RawPassthroughResult {
        let url: URL
        if let ep = endpoint, ep.hasPrefix("/") {
            guard let u = hostRootURL(ep) else {
                throw LLMError.providerError(message: "Invalid passthrough endpoint: \(ep)")
            }
            url = u
        } else if let ep = endpoint {
            let base = resolvedAPIBase(customBaseURL ?? "https://api.openai.com", appendV1: appendV1Suffix)
            let v1Path = appendV1Suffix ? "/v1" : ""
            guard let u = URL(string: URLBuilding.join(base, v1Path, "/" + ep)) else {
                throw LLMError.providerError(message: "Invalid passthrough endpoint: \(ep)")
            }
            url = u
        } else {
            url = try requireEndpointURL(defaultPath: "/chat/completions")
        }

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 600
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let token = try await getToken()
        applyKeyAuth(&request, token: token)
        for (k, v) in extraHeaders { request.setValue(v, forHTTPHeaderField: k) }
        // User headers LAST — replace semantics over all defaults.
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }

        if let bodyObject, method.uppercased() != "GET" {
            // [T-ios-openai-body-oom] Passthrough bodies are caller-supplied and
            // can carry conversation-scale payloads — same abort risk as the
            // three chat builders, same guard.
            try guardRequestBodySize(bodyObject, context: "rawPassthrough")
            request.httpBody = try JSONSerialization.data(withJSONObject: bodyObject, options: [.sortedKeys])
        }

        // [T-log-noise-privacy 2026-07-18] Log without query/fragment — custom
        // endpoints can carry credentials in the query string.
        let logURL = url.absoluteString.split(separator: "?", maxSplits: 1).first.map(String.init) ?? url.absoluteString
        logger.info("[ModelUseRoute] route=raw-passthrough method=\(method) url=\(logURL) bodyKeys=[\((bodyObject ?? [:]).keys.sorted().joined(separator: ","))] headerOverrides=[\(headers.keys.sorted().joined(separator: ","))]")
        #if DEBUG
        if let bodyObject {
            logOutgoingRequest(url: url, headers: request.allHTTPHeaderFields, body: bodyObject)
            if let onWire = request.httpBody, let s = String(data: onWire, encoding: .utf8) {
                LastAPIRequestBody.shared.set(s, provider: "OpenAI")
            }
            let masked: [String: String] = (request.allHTTPHeaderFields ?? [:]).reduce(into: [:]) { acc, p in
                acc[p.key] = p.key.lowercased() == "authorization" ? "Bearer ***" : p.value
            }
            LastAPIRequestBody.shared.setRequestMeta(url: url.absoluteString, method: method, headers: masked)
        }
        #endif

        let (data, response) = try await streamingSession.data(for: request)
        let http = response as? HTTPURLResponse
        return RawPassthroughResult(
            data: data,
            status: http?.statusCode ?? -1,
            contentType: http?.value(forHTTPHeaderField: "Content-Type"),
            url: url.absoluteString
        )
    }

    func generateImage(
        prompt: String,
        n: Int = 1,
        size: String? = nil,
        quality: String? = nil
    ) async throws -> LLMResponse {
        // [T-model-use-image-passthrough GH#62] Honor an explicit endpoint path
        // override (non-standard providers). Falls back to the default path.
        // [T-model-use-endpoint-override] The absolute-path override wins over
        // the legacy relative `imagePathOverride` (which is joined after
        // base [+/v1] and can't escape base prefixes — baseline p03).
        let imagePath = imagePathOverride ?? "/images/generations"
        let url: URL
        if let abs = absoluteEndpointOverride, abs.hasPrefix("/"), let u = hostRootURL(abs) {
            url = u
        } else if isAzure, let azure = azureURL(path: imagePath) {
            url = azure   // [T-ios-azure-openai]
        } else {
            let base = resolvedAPIBase(customBaseURL ?? "https://api.openai.com", appendV1: appendV1Suffix)
            let v1Path = appendV1Suffix ? "/v1" : ""
            guard let u = URL(string: URLBuilding.join(base, v1Path, imagePath)) else {
                throw LLMError.providerError(message: "Invalid URL for \(imagePath)")
            }
            url = u
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // [T-image-gen-timeout] 600s, not 120s. URLRequest.timeoutInterval
        // OVERRIDES the session's timeoutIntervalForRequest, so even though
        // this call now runs on streamingSession (600s), a per-request 120s
        // ceiling would still abort gpt-image-2 renders that cross ~120s
        // with NSURLErrorTimedOut. Observed: a 120.1s render failed while
        // a 115s one succeeded on the same model. Match the session budget.
        request.timeoutInterval = 600

        let token = try await getToken()
        applyKeyAuth(&request, token: token)
        for (key, value) in extraHeaders {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let tokenPrefix = String(token.prefix(12))
        let tokenSuffix = String(token.suffix(4))
        logger.info("🖼️ /images/generations auth: \(tokenPrefix)...\(tokenSuffix) (len=\(token.count)) isOAuth=\(isOAuth)")

        var body: [String: Any] = [
            "model": model.id,
            "prompt": prompt,
            "n": n,
        ]
        if let size { body["size"] = size }
        if let quality { body["quality"] = quality }

        // [T-model-use-image-passthrough GH#62] Merge user-supplied passthrough
        // fields. User keys WIN over our defaults (e.g. they can override prompt/
        // size or add Seedream's `image`/`watermark`), but `model` is force-kept
        // to the resolved model id afterward so a stray override can't misroute.
        for (k, v) in imageExtraBody { body[k] = v }
        body["model"] = model.id
        // If the user explicitly set response_format, respect it and don't run
        // the b64_json probe/retry below.
        let userSetResponseFormat = imageExtraBody["response_format"] != nil

        // [T-ios-openai-body-oom] Image edit/gen bodies can inline multi-MB
        // base64 source images via imageExtraBody. Guard once up front — the
        // loop below only toggles the tiny response_format key between rounds.
        try guardRequestBodySize(body, context: "generateImage")

        // Try b64_json first; if the provider rejects it, retry without response_format
        var triedWithoutFormat = userSetResponseFormat
        while true {
            if !triedWithoutFormat {
                body["response_format"] = "b64_json"
            }
            request.httpBody = try JSONSerialization.data(withJSONObject: body)

            #if DEBUG
            logOutgoingRequest(url: url, headers: request.allHTTPHeaderFields, body: body)
            // Capture for Copy Requests / debug.llmRequests so model-use image-gen
            // failures (e.g. 502 from a proxy) can be inspected on-device.
            if let onWireBody = request.httpBody,
               let bodyStr = String(data: onWireBody, encoding: .utf8) {
                LastAPIRequestBody.shared.set(bodyStr, provider: "OpenAI")
            }
            let maskedHeaders: [String: String] = (request.allHTTPHeaderFields ?? [:]).reduce(into: [:]) { acc, pair in
                acc[pair.key] = pair.key == "Authorization" ? "Bearer ***" : pair.value
            }
            LastAPIRequestBody.shared.setRequestMeta(
                url: url.absoluteString,
                method: "POST",
                headers: maskedHeaders
            )
            #endif

            // [T-image-gen-timeout] Use the 10-minute streamingSession,
            // NOT URLSession.shared. /images/generations is synchronous
            // (no SSE) but image models like gpt-image-2 routinely take
            // 70–120s+ to render; URLSession.shared's default 60s
            // timeoutIntervalForRequest aborts mid-generation with
            // NSURLErrorTimedOut (-1001), which surfaced as "request timed out"
            // even when the coordinator/CLI budget was 300s. The longer
            // request timeout on streamingSession lets the generation
            // finish.
            let (data, response) = try await streamingSession.data(for: request)
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1

            #if DEBUG
            let httpResp = response as? HTTPURLResponse
            let respHeaders: [String: String]? = (httpResp?.allHeaderFields as? [String: Any])?
                .reduce(into: [String: String]()) { acc, pair in acc[pair.key] = "\(pair.value)" }
            LastAPIRequestBody.shared.setHTTPResponse(statusCode: statusCode, headers: respHeaders)
            // Capture a bounded preview of the response body — image payloads can be huge,
            // but error JSON / HTML from a misbehaving proxy is exactly what the user
            // needs to see in Copy Requests.
            if let preview = String(data: data.prefix(8 * 1024), encoding: .utf8) {
                LastAPIRequestBody.shared.appendResponseBody(preview)
            }
            #endif

            if !triedWithoutFormat && statusCode == 400 {
                // Some providers (e.g. xAI) don't support b64_json — retry without it
                let responseBody = String(data: data, encoding: .utf8) ?? ""
                if responseBody.lowercased().contains("response_format") || responseBody.contains("b64_json") {
                    logger.info("🖼️ Provider rejected b64_json, retrying without response_format")
                    body.removeValue(forKey: "response_format")
                    triedWithoutFormat = true
                    continue
                }
            }

            guard (200..<300).contains(statusCode) else {
                let responseBody = String(data: data, encoding: .utf8) ?? ""
                throw mapHTTPError(statusCode: statusCode, body: responseBody)
            }

            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
            return try await parseImageGenerationsResult(json)
        }
    }

    /// Parse the `/images/generations` response.
    /// Supports both `b64_json` (inline data) and `url` (download) response formats.
    private func parseImageGenerationsResult(_ json: [String: Any]) async throws -> LLMResponse {
        guard let dataArray = json["data"] as? [[String: Any]] else {
            // Some upstreams (e.g. proxies) accept POSTs to /v1/images/generations but
            // route them to /v1/chat/completions, returning a `choices` payload with no
            // image data. Treat that as "endpoint missing" so the OffloadBridge auto
            // path can fall back to /chat/completions instead of silently caching the
            // wrong endpoint.
            if json["choices"] != nil {
                throw LLMError.providerError(message: "[404] /images/generations not supported (got chat completions response)")
            }
            return LLMResponse(text: "", stopReason: "end_turn", usage: nil)
        }

        var attachments: [LLMMediaAttachment] = []
        var revisedPrompts: [String] = []

        for item in dataArray {
            let hintMime = item["mime_type"] as? String  // xAI extension

            if let b64 = item["b64_json"] as? String,
               let imageData = Data(base64Encoded: b64) {
                let mime = hintMime ?? Self.detectImageMime(imageData)
                attachments.append(LLMMediaAttachment(type: .image, mimeType: mime, data: imageData))
            } else if let urlStr = item["url"] as? String, let url = URL(string: urlStr) {
                // Download image from URL. [T-image-gen-timeout] Use
                // streamingSession (10-min request timeout) — a freshly
                // generated image URL can be a large asset and the 60s
                // default on URLSession.shared can truncate the download.
                do {
                    let (imageData, urlResponse) = try await streamingSession.data(from: url)
                    let contentType = (urlResponse as? HTTPURLResponse)?
                        .value(forHTTPHeaderField: "Content-Type")
                    let mime = hintMime ?? contentType ?? Self.detectImageMime(imageData)
                    attachments.append(LLMMediaAttachment(type: .image, mimeType: mime, data: imageData))
                    logger.info("🖼️ Downloaded image from URL (\(imageData.count) bytes)")
                } catch {
                    logger.warning("🖼️ Failed to download image from \(urlStr): \(error.localizedDescription)")
                }
            }

            if let revised = item["revised_prompt"] as? String, !revised.isEmpty {
                revisedPrompts.append(revised)
            }
        }

        let text = revisedPrompts.isEmpty ? "" : revisedPrompts.joined(separator: "\n")
        var response = LLMResponse(text: text, stopReason: "end_turn", usage: nil)
        response.mediaAttachments = attachments
        return response
    }

    // MARK: - Image Editing (/images/edits)

    /// Call the `/images/edits` endpoint for image-to-image editing.
    /// Uses multipart/form-data since the endpoint requires file upload.
    ///
    /// Request: multipart form with `image` (file), `prompt`, `model`, `n`, `size?`
    /// Response: same as /images/generations — `{ data: [{ b64_json?, url? }] }`
    func editImage(
        prompt: String,
        images: [LLMMessage.ImageAttachment],
        n: Int = 1,
        size: String? = nil,
        quality: String? = nil
    ) async throws -> LLMResponse {
        let url: URL
        if isAzure, let azure = azureURL(path: "/images/edits") {
            url = azure   // [T-ios-azure-openai]
        } else {
            let base = resolvedAPIBase(customBaseURL ?? "https://api.openai.com", appendV1: appendV1Suffix)
            let v1Path = appendV1Suffix ? "/v1" : ""
            guard let u = URL(string: URLBuilding.join(base, v1Path, "/images/edits")) else {
                throw LLMError.providerError(message: "Invalid URL for /images/edits")
            }
            url = u
        }

        let boundary = "Boundary-\(UUID().uuidString)"
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        // [T-image-gen-timeout] 600s — see generateImage above. Per-request
        // timeoutInterval overrides the session budget, so /images/edits
        // needs the same bump or long edits still abort at 120s.
        request.timeoutInterval = 600

        let token = try await getToken()
        applyKeyAuth(&request, token: token)
        for (key, value) in extraHeaders {
            request.setValue(value, forHTTPHeaderField: key)
        }

        var body = Data()
        func appendField(_ name: String, _ value: String) {
            body.append("--\(boundary)\r\n".data(using: .utf8)!)
            body.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".data(using: .utf8)!)
            body.append("\(value)\r\n".data(using: .utf8)!)
        }
        func appendFile(_ name: String, filename: String, mimeType: String, data: Data) {
            body.append("--\(boundary)\r\n".data(using: .utf8)!)
            body.append("Content-Disposition: form-data; name=\"\(name)\"; filename=\"\(filename)\"\r\n".data(using: .utf8)!)
            body.append("Content-Type: \(mimeType)\r\n\r\n".data(using: .utf8)!)
            body.append(data)
            body.append("\r\n".data(using: .utf8)!)
        }

        appendField("model", model.id)
        appendField("prompt", prompt)
        appendField("n", "\(n)")
        appendField("response_format", "b64_json")
        if let size { appendField("size", size) }
        if let quality { appendField("quality", quality) }

        // Attach images — first image as "image", additional as "image[]"
        for (idx, img) in images.enumerated() {
            let ext = img.mimeType.split(separator: "/").last.map(String.init) ?? "png"
            let fieldName = idx == 0 ? "image" : "image[]"
            appendFile(fieldName, filename: "image\(idx).\(ext)", mimeType: img.mimeType, data: img.data)
        }

        body.append("--\(boundary)--\r\n".data(using: .utf8)!)
        request.httpBody = body

        #if DEBUG
        logger.debug("📤 OpenAI /images/edits request: model=\(model.id) prompt=\(prompt.prefix(100)) images=\(images.count)")
        // multipart bodies are mostly binary; record a JSON summary instead so Copy
        // Requests still shows something useful (model, prompt, image count, sizes).
        let editSummary: [String: Any] = [
            "_endpoint": "/v1/images/edits",
            "_note": "multipart/form-data — binary fields elided",
            "model": model.id,
            "prompt": prompt,
            "n": n,
            "size": size as Any,
            "quality": quality as Any,
            "images": images.enumerated().map { idx, img in
                ["index": idx, "mime_type": img.mimeType, "bytes": img.data.count]
            },
        ]
        if let summary = try? JSONSerialization.data(withJSONObject: editSummary, options: [.prettyPrinted, .sortedKeys]),
           let summaryStr = String(data: summary, encoding: .utf8) {
            LastAPIRequestBody.shared.set(summaryStr, provider: "OpenAI")
        }
        let editHeaders: [String: String] = (request.allHTTPHeaderFields ?? [:]).reduce(into: [:]) { acc, pair in
            acc[pair.key] = pair.key == "Authorization" ? "Bearer ***" : pair.value
        }
        LastAPIRequestBody.shared.setRequestMeta(
            url: url.absoluteString,
            method: "POST",
            headers: editHeaders
        )
        #endif

        // [T-image-gen-timeout] streamingSession (10-min request timeout)
        // — /images/edits is as slow as /images/generations; the 60s
        // default on URLSession.shared aborts long edits with -1001.
        let (data, response) = try await streamingSession.data(for: request)
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1

        #if DEBUG
        let httpResp = response as? HTTPURLResponse
        let respHeaders: [String: String]? = (httpResp?.allHeaderFields as? [String: Any])?
            .reduce(into: [String: String]()) { acc, pair in acc[pair.key] = "\(pair.value)" }
        LastAPIRequestBody.shared.setHTTPResponse(statusCode: statusCode, headers: respHeaders)
        if let preview = String(data: data.prefix(8 * 1024), encoding: .utf8) {
            LastAPIRequestBody.shared.appendResponseBody(preview)
        }
        #endif

        guard (200..<300).contains(statusCode) else {
            let responseBody = String(data: data, encoding: .utf8) ?? ""
            throw mapHTTPError(statusCode: statusCode, body: responseBody)
        }

        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        return try await parseImageGenerationsResult(json)
    }

    /// Detect image MIME type from magic bytes.
    private static func detectImageMime(_ data: Data) -> String {
        guard data.count >= 4 else { return "image/png" }
        let bytes = [UInt8](data.prefix(4))
        if bytes[0] == 0x89 && bytes[1] == 0x50 && bytes[2] == 0x4E && bytes[3] == 0x47 {
            return "image/png"
        }
        if bytes[0] == 0xFF && bytes[1] == 0xD8 {
            return "image/jpeg"
        }
        if bytes[0] == 0x52 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x46 {
            return "image/webp" // RIFF container (WebP)
        }
        if bytes[0] == 0x47 && bytes[1] == 0x49 && bytes[2] == 0x46 {
            return "image/gif"
        }
        return "image/png"
    }

    // MARK: - Image Generation (Codex OAuth image_generation tool)

    /// Generate (or edit) an image through the Codex OAuth `image_generation`
    /// tool. Codex OAuth only — the caller (ModelUseOffloadBridge) must ensure
    /// this provider is a Codex OAuth instance.
    ///
    /// Unlike the API-key `/v1/images/generations` path, this drives a Codex
    /// text model (gpt-5.5 etc.) on `chatgpt.com/backend-api/codex/responses`
    /// with the built-in `image_generation` tool, which invokes gpt-image-2
    /// server-side. Reuses `streamRaw(isResponsesAPI:true)` for the endpoint +
    /// full Codex auth header set, and crucially the OAuth token from
    /// CodexOAuthManager (NOT a chatgpt.com/api/auth/session web token, which
    /// 401s against the codex backend — see summary §8.1/§11.1).
    ///
    /// - Parameters:
    ///   - topLevelModel: Codex text model placed in `body["model"]` that
    ///     triggers the tool (e.g. the latest gpt-* model). nil → `model.id`.
    ///   - imageModel: [T-codex-gpt-image25-variants] the image model the tool
    ///     should run. nil → `model.id`, this provider's bound entry. For
    ///     `gpt-image-2` the tool object stays bare and the backend resolves it
    ///     by default (unchanged); for the 2.5 variants the id is written into
    ///     the tool object, which is the only way to select them.
    func generateImageViaCodexResponses(
        prompt: String,
        inputImages: [LLMMessage.ImageAttachment] = [],
        topLevelModel: String? = nil,
        imageModel: String? = nil,
        size: String? = nil,
        quality: String? = nil
    ) async throws -> LLMResponse {
        // The verified request shape (summary §4.1): a plain-text instruction
        // that asks the model to use the image_generation tool, the bare tool
        // entry, string tool_choice="auto", low reasoning effort. size/quality
        // are not part of this shape — the codex backend only does "auto"; the
        // caller logs that they're ignored.
        let userContent = "Use the image generation tool to create: \(prompt)"
        var input: [[String: Any]]
        if inputImages.isEmpty {
            input = [["role": "user", "content": userContent]]
        } else {
            // Image-to-image: send multimodal content (text + input_image data
            // URLs). Mirrors responsesAPIMessageDict's input_image shape.
            var parts: [[String: Any]] = [["type": "input_text", "text": userContent]]
            for img in inputImages {
                parts.append([
                    "type": "input_image",
                    "image_url": "data:\(img.mimeType);base64,\(img.data.base64EncodedString())",
                    "detail": "auto",
                ])
            }
            input = [["role": "user", "content": parts]]
        }

        // [T-codex-gpt-image25-variants] The tool object names the image model
        // only for the 2.5 variants. `body["model"]` is a different thing — the
        // Codex TEXT model that drives the tool — so the two must not be
        // conflated: writing the image id there would 400.
        let resolvedImageModel = imageModel ?? model.id
        var imageTool: [String: Any] = ["type": "image_generation"]
        if LLMModel.codexImageToolNeedsExplicitModel(resolvedImageModel) {
            imageTool["model"] = resolvedImageModel
        }

        let body: [String: Any] = [
            "model": topLevelModel ?? model.id,
            "instructions": "You are a helpful assistant. Use tools when available.",
            "input": input,
            "store": false,
            "tools": [imageTool],
            "reasoning": ["effort": "low"],
            "include": [],
            "tool_choice": "auto",
            "parallel_tool_calls": true,
            "stream": true,
        ]

        let (lineStream, _) = try await streamRaw(body: body, isResponsesAPI: true)
        return try await consumeCodexImageStream(lineStream)
    }

    /// Consume a Codex Responses SSE stream and extract a generated image,
    /// distinguishing the four documented failure modes (summary §5/§8/§11.3):
    ///   - auth (401/403): surfaced earlier by streamRaw's mapHTTPError as
    ///     `.invalidAPIKey`; not reached here.
    ///   - safety refusal: `image_generation_call` with status=failed, then an
    ///     output_text refusal → `.providerError("rejected by safety system…")`.
    ///   - no image data: stream completed but no base64 PNG → `.providerError`.
    ///   - network/interface: stream throws → propagated.
    private func consumeCodexImageStream(
        _ lineStream: AsyncThrowingStream<String, Error>
    ) async throws -> LLMResponse {
        var b64Result: String?
        var revisedPrompt: String?
        var imageCallFailed = false
        var refusalText: String?

        func scanItem(_ item: [String: Any]) {
            guard let type = item["type"] as? String else { return }
            if type == "image_generation_call" {
                if let status = item["status"] as? String, status == "failed" {
                    imageCallFailed = true
                }
                if let r = item["result"] as? String, !r.isEmpty { b64Result = r }
                if let rp = item["revised_prompt"] as? String { revisedPrompt = rp }
            } else if type == "message" || type == "output_text" {
                // Refusal/explanation text the model emits when it won't generate.
                if let content = item["content"] as? [[String: Any]] {
                    for c in content where (c["type"] as? String)?.contains("text") == true {
                        if let t = c["text"] as? String, !t.isEmpty { refusalText = t }
                    }
                } else if let t = item["text"] as? String, !t.isEmpty {
                    refusalText = t
                }
            }
        }

        do {
            for try await line in lineStream {
                guard let payload = Self.ssePayloadLocal(line) else { continue }
                if payload == "[DONE]" { break }
                guard let data = payload.data(using: .utf8),
                      let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                else { continue }

                switch event["type"] as? String {
                case "response.output_item.done":
                    if let item = event["item"] as? [String: Any] { scanItem(item) }
                case "response.output_text.done", "response.output_text.delta":
                    if let t = event["text"] as? String, !t.isEmpty { refusalText = t }
                    else if let delta = event["delta"] as? String, !delta.isEmpty {
                        refusalText = (refusalText ?? "") + delta
                    }
                case "response.completed":
                    if b64Result == nil,
                       let resp = event["response"] as? [String: Any],
                       let output = resp["output"] as? [[String: Any]] {
                        output.forEach(scanItem)
                    }
                case "response.failed", "error":
                    let msg = ((event["response"] as? [String: Any])?["error"] as? [String: Any])?["message"] as? String
                        ?? (event["error"] as? [String: Any])?["message"] as? String
                        ?? "Codex image generation failed"
                    throw LLMError.providerError(message: msg)
                default:
                    break
                }
            }
        } catch let e as LLMError {
            throw e
        } catch {
            // Network / interface error mid-stream.
            throw LLMError.networkError(underlying: error)
        }

        // Success: base64 image extracted.
        if let b64 = b64Result, let imgData = Data(base64Encoded: b64) {
            let mime = Self.detectImageMime(imgData)
            var response = LLMResponse(text: revisedPrompt ?? "", stopReason: "end_turn", usage: nil)
            response.mediaAttachments = [LLMMediaAttachment(type: .image, mimeType: mime, data: imgData)]
            return response
        }

        // Safety refusal: image call explicitly failed and/or the model gave a
        // refusal message instead of an image.
        if imageCallFailed || refusalText != nil {
            let reason = refusalText?.trimmingCharacters(in: .whitespacesAndNewlines)
            throw LLMError.providerError(
                message: "Image generation rejected by safety system" + (reason.map { ": \($0)" } ?? ""))
        }

        // Stream completed with neither an image nor a refusal.
        throw LLMError.providerError(message: "No image data in Codex response")
    }

    /// Local copy of OpenAIAgentProvider.ssePayload (avoids widening that type's
    /// access). Strips the `data:` SSE-line prefix.
    private static func ssePayloadLocal(_ line: String) -> String? {
        guard line.hasPrefix("data:") else { return nil }
        let after = line.dropFirst(5)
        return after.first == " " ? String(after.dropFirst()) : String(after)
    }

    // MARK: - Error Handling

    func streamLimitRejection(in event: [String: Any], payloadBytes: Int, responses: Bool) -> Error? {
        guard let failure = ProviderStreamLimitRejection.parse(event: event,
            payloadBytes: payloadBytes, responses: responses,
            allowCapacity: ProviderTurnRun.current != nil) else { return nil }
        if var capacity = failure as? ProviderContextCapacityRejection {
            if let context = turnCompactionContext {
                capacity.originIsCurrent = { await context.validate() }
            }
            return capacity
        }
        return failure
    }

    func mapError(_ error: Error) -> LLMError {
        if error is CancellationError { return .cancelled }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            if nsError.code == NSURLErrorCancelled { return .cancelled }
            return .networkError(underlying: error)
        }
        if let llmError = error as? LLMError { return llmError }
        return .providerError(message: error.localizedDescription)
    }

    func mapHTTPError(statusCode: Int, body: String) -> LLMError {
        // Keep the provider's complete reason, not the entire envelope (which
        // may echo headers or a request). Scrub before UI, copy and persistence.
        func safeReason() -> String {
            var text: String
            if let data = body.data(using: .utf8),
               let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                let envelope = (root["error"] as? [String: Any]) ?? root
                text = ["code", "type", "message"].compactMap { envelope[$0] as? String }.joined(separator: ": ")
                if text.isEmpty { text = "Provider returned an error without a message" }
            } else { text = body }
            if case .apiKey(let key) = authMode, !key.isEmpty {
                text = text.replacingOccurrences(of: key, with: "[已隐藏]")
            }
            for pattern in [#"(?i)\b(?:bearer|basic)\s+[^\s,;\"']+"#,
                            #"(?i)\b(?:authorization|cookie|set-cookie|x-api-key|api[_-]?key|access[_-]?token|refresh[_-]?token|password)\b[\"']?\s*[:=]\s*[^\r\n]+"#,
                            #"\bsk-[A-Za-z0-9_-]+"#] {
                text = text.replacingOccurrences(of: pattern, with: "[已隐藏]", options: .regularExpression)
            }
            return text
        }
        if statusCode == 401 { return .invalidAPIKey(detail: "HTTP 401: \(safeReason())") }
        if statusCode == 403 {
            // 403 is used both for key permissions and for a blocked egress IP.
            // Keep the HTTP cause so MultiKey can try another key WITHOUT
            // parking this one for five minutes.
            //
            // [T-codex-identity-selfheal] A sub-case needs its own marker: when
            // the relay refuses the *installation identity*, rotating keys is
            // useless and only deepens its risk scoring.
            if CodexClientMask.isIdentityRejection(statusCode: statusCode, body: body) {
                return .providerError(message: "[403] identity rejected: \(safeReason())")
            }
            return .providerError(message: "[403] access denied: \(safeReason())")
        }
        if statusCode == 429 { return ProviderServiceError.httpError(statusCode: statusCode, body: body) }
        if statusCode == 413 {
            return .providerError(message: "[413] request too large: \(safeReason())")
        }

        // A relay can answer 5xx when the MODEL has no channel in the account's
        // group. Retrying the same deployment is pointless; let the group
        // advance immediately instead of spending the 2/5 s capacity ladder.
        let lowerBody = body.lowercased()
        if [500, 502, 503].contains(statusCode),
           lowerBody.contains("model_not_found") || lowerBody.contains("no available channel")
            || lowerBody.contains("无可用渠道") {
            return .providerError(message: "[\(statusCode)] model has no available channel: \(safeReason())")
        }

        // Preserve structured code/type as well as message (including 400
        // relay billing errors and 503 routing errors). No error reason is
        // discarded before the request-scoped key classifier sees it.
        return ProviderServiceError.httpError(statusCode: statusCode, body: body)
    }
}

// BEGIN REQUEST FAILURE DIAGNOSTIC (standalone Foundation test extraction)
/// No new files/settings/network: a small failure-only event in the existing log.
/// All dynamic content is counted, classified, or keyed, never dumped.
enum OpenAIRequestFailureDiagnostic {
    enum Stage: String { case sizeGuard, encoding, transport, http, httpRead }
    final class Limiter: @unchecked Sendable {
        private let lock = NSLock()
        private var started: TimeInterval = -Double.infinity
        private var count = 0
        private var suppressed = 0
        func take(now: TimeInterval) -> Int? {
            lock.lock(); defer { lock.unlock() }
            if now < started || now - started >= 60 { started = now; count = 0 }
            guard count < 8 else { suppressed = min(suppressed + 1, 1_000_000); return nil }
            count += 1
            let previous = suppressed; suppressed = 0
            return previous
        }
    }
    static let limiter = Limiter()
    static let processID = UUID().uuidString
    private static let knownKeys = ["model", "messages", "input", "instructions", "tools", "stream",
        "stream_options", "max_tokens", "max_completion_tokens", "max_output_tokens", "reasoning_effort",
        "reasoning", "thinking", "temperature", "top_p", "store", "prompt_cache_key", "tool_choice",
        "parallel_tool_calls", "client_metadata"]
    // This ephemeral key is never exported, logged, persisted or read from credentials.
    // The public process tag is deliberately NOT the fingerprint key.
    private static let fingerprintKey = SymmetricKey(size: .bits256)
    private static func fingerprint(_ value: String?) -> String {
        guard let value else { return "absent" }
        let data = Data(value.utf8.prefix(256))
        return HMAC<SHA256>.authenticationCode(for: data, using: fingerprintKey)
            .prefix(8).map { String(format: "%02x", $0) }.joined()
    }
    private static func shape(_ value: Any?) -> String {
        guard let value else { return "absent" }
        if value is NSNull { return "null" }
        if value is String { return "string" }
        if let n = value as? NSNumber {
            return CFGetTypeID(n) == CFBooleanGetTypeID() ? "bool" : "number"
        }
        if value is [Any] { return "array" }
        if value is [String: Any] { return "object" }
        return "other"
    }
    private static func number(_ value: Any?) -> Any {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              n.doubleValue.isFinite, n.doubleValue >= 0, n.doubleValue <= 10_000_000 else { return "other" }
        return n
    }
    private static func classify(_ value: Any?, allowed: [String]) -> String {
        guard let s = value as? String else { return shape(value) }
        return allowed.contains(s) ? s : "other"
    }
    static func line(body: [String: Any], isResponsesAPI: Bool, providerId: String?, url: URL,
                     encodedBytes: Int?, stage: Stage, response: HTTPURLResponse? = nil,
                     responseBody: String? = nil, error: Error? = nil, identityRetry: Int = 0,
                     now: TimeInterval = ProcessInfo.processInfo.systemUptime,
                     gate: Limiter = limiter) -> String? {
        if Task.isCancelled || error is CancellationError { return nil }
        if let e = error as NSError?, e.domain == NSURLErrorDomain && e.code == NSURLErrorCancelled { return nil }
        guard let suppressed = gate.take(now: now) else { return nil }
        var event: [String: Any] = ["schema": 1, "process": processID, "event": UUID().uuidString,
            "stage": stage.rawValue, "route": isResponsesAPI ? "responses" : "chat_completions",
            "providerHash": fingerprint(providerId), "hostHash": fingerprint(url.host),
            "modelHash": fingerprint(body["model"] as? String), "suppressed": suppressed,
            "identityRetry": max(0, min(identityRetry, 2)), "bodyBytes": encodedBytes ?? -1,
            "jsonEncoded": encodedBytes != nil, "status": response?.statusCode ?? -1]
        var fields: [String: String] = [:]
        for key in knownKeys { fields[key] = shape(body[key]) }
        event["fields"] = fields
        event["modelEmpty"] = (body["model"] as? String)?.isEmpty ?? true
        if shape(body["stream"]) == "bool" { event["stream"] = body["stream"] }
        if let options = body["stream_options"] as? [String: Any], shape(options["include_usage"]) == "bool" {
            event["includeUsage"] = options["include_usage"]
        }
        event["unknownFieldCount"] = body.count - knownKeys.filter { body[$0] != nil }.count
        for key in ["max_tokens", "max_completion_tokens", "max_output_tokens"] where body[key] != nil {
            event[key] = number(body[key])
        }
        event["effort"] = classify(body["reasoning_effort"], allowed: ["none", "minimal", "low", "medium", "high", "xhigh", "max"])
        event["nestedEffort"] = classify((body["reasoning"] as? [String: Any])?["effort"], allowed: ["none", "minimal", "low", "medium", "high", "xhigh", "max"])
        if let e = error as NSError? {
            event["errorDomain"] = e.domain == NSURLErrorDomain ? "url" : "other"
            if e.domain == NSURLErrorDomain { event["urlErrorCode"] = e.code }
        }
        var requestID = response?.value(forHTTPHeaderField: "x-request-id")
            ?? response?.value(forHTTPHeaderField: "request-id")
        if let responseBody {
            let bytes = Data(responseBody.utf8.prefix(32769))
            event["errorBodyCapped"] = bytes.count > 32768
            if bytes.count <= 32768, let root = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any] {
                let detail = root["error"] as? [String: Any] ?? root
                let allowed = ["invalid_request", "invalid_request_error", "model_not_found", "rate_limit_exceeded",
                    "permission_error", "authentication_error", "context_length_exceeded", "server_error"]
                event["errorCode"] = classify(detail["code"], allowed: allowed)
                event["errorType"] = classify(detail["type"], allowed: allowed)
                requestID = requestID ?? (root["request_id"] as? String) ?? (detail["request_id"] as? String)
            }
        }
        if let requestID {
            event["requestIDPresent"] = true
            event["requestIDHash"] = fingerprint(requestID)
        }
        event["counts"] = counts(body: body, responses: isResponsesAPI)
        guard let data = try? JSONSerialization.data(withJSONObject: event, options: [.sortedKeys]), data.count <= 4096,
              let text = String(data: data, encoding: .utf8) else {
            return "{\"schema\":1,\"diagnosticOmitted\":true}"
        }
        return text
    }
    private static func counts(body: [String: Any], responses: Bool) -> [String: Int] {
        var out = ["messages": 0, "scanned": 0, "capped": 0, "invalidMessages": 0,
            "system": 0, "developer": 0, "user": 0, "assistant": 0, "tool": 0, "otherRole": 0,
            "textBytesSampled": 0, "textSamplesCapped": 0, "images": 0, "otherParts": 0,
            "toolCalls": 0, "toolResults": 0, "missingResults": 0, "orphanResults": 0,
            "duplicateCalls": 0, "invalidCallIDs": 0, "emptyContent": 0, "reasoningMessages": 0,
            "tools": 0, "toolsScanned": 0, "invalidToolDefinitions": 0, "contentPartsCapped": 0]
        func inc(_ key: String, _ n: Int = 1) { out[key, default: 0] += n }
        var remainingText = 65536
        func text(_ value: Any?) {
            guard let s = value as? String else { return }
            guard remainingText > 0 else { inc("textSamplesCapped"); return }
            let budget = min(8192, remainingText)
            let n = s.utf8.prefix(budget + 1).count
            let sampled = min(n, budget)
            inc("textBytesSampled", sampled); remainingText -= sampled
            if n > budget { inc("textSamplesCapped") }
            if n == 0 { inc("emptyContent") }
        }
        func content(_ value: Any?) {
            if let s = value as? String { text(s); return }
            guard let parts = value as? [Any] else {
                if value == nil || value is NSNull { inc("emptyContent") } else { inc("otherParts") }
                return
            }
            if parts.count > 64 { inc("contentPartsCapped") }
            for item in parts.prefix(64) {
                guard let part = item as? [String: Any] else { inc("otherParts"); continue }
                switch part["type"] as? String {
                case "text", "input_text", "output_text": text(part["text"])
                case "image_url", "input_image": inc("images")
                default: inc("otherParts")
                }
            }
        }
        var pending = Set<String>()
        var seen = Set<String>()
        var remainingCalls = 256
        func callID(_ value: Any?) -> String? {
            guard let s = value as? String, !s.isEmpty, s.utf8.prefix(257).count <= 256 else {
                inc("invalidCallIDs"); return nil
            }
            return s
        }
        func call(_ value: Any?) {
            guard remainingCalls > 0 else { inc("capped"); return }
            remainingCalls -= 1
            inc("toolCalls")
            guard let id = callID(value) else { return }
            if !seen.insert(id).inserted { inc("duplicateCalls") }
            pending.insert(id)
        }
        func result(_ value: Any?) {
            inc("toolResults")
            guard let id = callID(value) else { return }
            if pending.remove(id) == nil { inc("orphanResults") }
        }
        if let tools = body["tools"] as? [Any] {
            out["tools"] = tools.count
            out["toolsScanned"] = min(tools.count, 128)
            if tools.count > 128 { inc("capped") }
            for item in tools.prefix(128) {
                guard let tool = item as? [String: Any], let type = tool["type"] as? String else {
                    inc("invalidToolDefinitions"); continue
                }
                if type == "function" {
                    let f = responses ? tool : tool["function"] as? [String: Any]
                    if !(f?["name"] is String) { inc("invalidToolDefinitions") }
                }
            }
        }
        text(body["instructions"])
        let raw = responses ? body["input"] : body["messages"]
        if let s = raw as? String { text(s); return out }
        guard let messages = raw as? [Any] else { inc("invalidMessages"); return out }
        out["messages"] = messages.count
        out["scanned"] = min(messages.count, 256)
        if messages.count > 256 { inc("capped") }
        for item in messages.prefix(256) {
            guard let message = item as? [String: Any] else { inc("invalidMessages"); continue }
            let type = message["type"] as? String
            if responses && type == "function_call" { call(message["call_id"]); continue }
            if responses && type == "function_call_output" { result(message["call_id"]); text(message["output"]); continue }
            if responses && type == "reasoning" { inc("reasoningMessages"); continue }
            let role = message["role"] as? String ?? ""
            if ["system", "developer", "user", "assistant", "tool"].contains(role) { inc(role) }
            else { inc("otherRole") }
            // Chat results must immediately follow the assistant tool-call group.
            // A capped scan is only a partial view; the event explicitly says so.
            if !responses && role != "tool" && !pending.isEmpty {
                inc("missingResults", pending.count); pending.removeAll(keepingCapacity: true)
            }
            if role == "tool" { result(message["tool_call_id"]) }
            content(message["content"])
            if message["reasoning_content"] != nil || message["reasoning_details"] != nil { inc("reasoningMessages") }
            if let calls = message["tool_calls"] as? [Any] {
                let sampled = min(64, remainingCalls)
                if calls.count > sampled { inc("capped") }
                for item in calls.prefix(sampled) {
                    let c = item as? [String: Any]
                    call(c?["id"])
                    text((c?["function"] as? [String: Any])?["arguments"])
                }
            }
        }
        inc("missingResults", pending.count)
        return out
    }
}
// END REQUEST FAILURE DIAGNOSTIC

// MARK: - Codex client mask ("伪装 Codex 端") [T-codex-client-mask]
//
// Why this exists: some relays forward only to the official Codex backend and
// gate access on the caller looking like the real Codex client. A normal
// Responses request from this app is rejected with `403 codex_access_restricted`
// even with a valid API key.
//
// What the gate actually checks (measured 2026-11-22 against
// new.sharedchat.cc/codex, replaying a real codex 0.171.0 capture):
//   • body `client_metadata` — REQUIRED. Absent → 403; an empty object → 403;
//     three keys were already enough. Everything else was tested and is NOT
//     checked: our own tools, a tool set with no Codex tools at all, no tools,
//     a one-line developer message instead of the 20 KB base instructions, and
//     a body with none of the Codex message scaffolding all returned 200 with
//     a real model reply. The header subset barely matters either — only
//     User-Agent + originator was still accepted.
//
// So this deliberately does NOT replace the caller's tools, instructions or
// message list: that would break this app's agent loop (the model would call
// `exec_command`, which we cannot run) for no benefit. We add the identity
// fields only, and send the full header set anyway so the mask keeps working
// if the relay tightens its check later.
//
// Deliberately no embedded base_instructions / Codex toolset: ~39 KB of Swift
// string constants that would have to track a moving CLI, and the measurement
// above shows it buys nothing.

/// Builds the Codex client identity for one request, used when the user turned
/// on "伪装 Codex 端" for an openAIResponses instance.
enum CodexClientMask {

    /// Wire version the capture came from. Kept separate from
    /// `OpenAIProvider.codexClientVersion` (the ChatGPT-OAuth client version),
    /// which tracks a different upstream.
    static let clientVersion = "0.171.0"
    static let userAgent = "codex_exec/\(clientVersion) (Ubuntu 24.04.3 LTS; x86_64) xterm-256color"
    static let originator = "codex_exec"

    /// Everything that varies per request. Built once per request so headers and
    /// the body `client_metadata` carry identical ids — the real client derives
    /// both from the same turn.
    struct Context {
        let installationId: String
        let threadId: String
        let turnId: String
        let contextWindowId: String
        let model: String
        let startedAtMillis: Int

        var windowId: String { "\(threadId):0" }

        /// The JSON string real Codex duplicates into both the
        /// `x-codex-turn-metadata` header and `client_metadata`.
        var turnMetadataJSON: String {
            let dict: [String: Any] = [
                "installation_id": installationId,
                "session_id": threadId,
                "thread_id": threadId,
                "agent_name": "/root",
                "turn_id": turnId,
                "window_id": windowId,
                "window_number": 0,
                "context_window_id": contextWindowId,
                "request_kind": "turn",
                "history_initialization": "new",
                "root_turn_id": turnId,
                "thread_source": "user",
                "turn_trigger": "exec",
                "sandbox": "seccomp",
                "sandbox_mode": "read-only",
                "auto_review_enabled": false,
                "node_repl_auto_review_required": false,
                "node_repl_disabled": false,
                "turn_started_at_unix_ms": startedAtMillis,
                "analytics_enabled": true,
                "model": model,
            ]
            guard let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]),
                  let json = String(data: data, encoding: .utf8) else { return "{}" }
            return json
        }

        /// Headers to add. Never includes Authorization — that stays on the
        /// normal key/OAuth path.
        func headers(streaming: Bool) -> [String: String] {
            [
                "originator": CodexClientMask.originator,
                "User-Agent": CodexClientMask.userAgent,
                "session-id": threadId,
                "thread-id": threadId,
                "x-client-request-id": turnId,
                "x-codex-window-id": windowId,
                "x-codex-turn-metadata": turnMetadataJSON,
                "x-codex-installation-id": installationId,
                "Accept": streaming ? "text/event-stream" : "application/json",
            ]
        }

        /// Adds the body-level identity block. Always replaces an existing one:
        /// a stale `client_metadata` would desync from the headers.
        func apply(to body: [String: Any]) -> [String: Any] {
            var out = body
            out["client_metadata"] = [
                "session_id": threadId,
                "thread_id": threadId,
                "turn_id": turnId,
                "root_turn_id": turnId,
                "x-codex-window-id": windowId,
                "x-codex-turn-metadata": turnMetadataJSON,
                "x-codex-installation-id": installationId,
            ]
            // Real Codex keys its server-side prompt cache on the thread id.
            // Only filled in when the caller has no key of its own, so the
            // conversation-stable key derived by the agent path always wins.
            if (out["prompt_cache_key"] as? String)?.isEmpty ?? true {
                out["prompt_cache_key"] = threadId
            }
            return out
        }
    }

    /// Builds the per-request context.
    ///
    /// `installationId` is stable per provider instance (persisted), like a real
    /// install that keeps one id across sessions. The thread id comes from the
    /// caller's `prompt_cache_key` when it is UUID-shaped — that value is
    /// already stable per conversation, so thread identity and the prompt cache
    /// agree, exactly like the real client. Anything else gets a deterministic
    /// UUID derived from it, so two turns of one conversation still land on one
    /// thread.
    static func context(providerId: String, body: [String: Any]) -> Context {
        let model = body["model"] as? String ?? ""
        let seed = (body["prompt_cache_key"] as? String) ?? ""
        let threadId = uuidShaped(seed)
            ? seed.lowercased()
            : derivedUUID(from: "thread:" + (seed.isEmpty ? providerId : seed))
        return Context(
            installationId: installationId(providerId: providerId),
            threadId: threadId,
            turnId: UUID().uuidString.lowercased(),
            contextWindowId: derivedUUID(from: "ctx:" + threadId),
            model: model,
            startedAtMillis: Int(Date().timeIntervalSince1970 * 1000)
        )
    }

    /// At most one identity swap per user request: if a brand-new id is refused
    /// straight away the relay is objecting to something else, and looping
    /// would recreate the very retry storm this guard exists to prevent.
    fileprivate static let identityRetryLimit = 1

    fileprivate static func logOutgoingRequestRejectedIdentity(statusCode: Int) {
        AppLogger(category: "Provider").info(
            "codexClientMask identity rejected (status \(statusCode)); rotated installation id once and retrying")
    }

    // MARK: Identity persistence

    private static let installationKeyPrefix = "codexClientMask.installationId."

    /// True when a 403 says *this installation identity* is refused, as opposed
    /// to the request merely lacking the Codex fingerprint. Measured on the
    /// relay: the same key answers 200 from a fresh identity, 403 from a
    /// blacklisted one.
    static func isIdentityRejection(statusCode: Int, body: String) -> Bool {
        guard statusCode == 403 else { return false }
        return body.lowercased().contains("cannot be processed for this account")
    }

    /// Burn the current identity and start a fresh one.
    ///
    /// Deliberately does NOT keep the old value around: the whole point is that
    /// the relay has refused it. A new UUID confirms the self-heal works while
    /// leaving the user's toggle on.
    @discardableResult
    static func resetInstallationId(providerId: String) -> String {
        let key = installationKeyPrefix + providerId
        UserDefaults.standard.removeObject(forKey: key)
        let fresh = UUID().uuidString.lowercased()
        UserDefaults.standard.set(fresh, forKey: key)
        return fresh
    }

    /// One installation id per provider instance, created on the first masked
    /// request and reused afterwards. Scoped by instance id, so deleting and
    /// re-adding a provider starts a clean identity.
    static func installationId(providerId: String) -> String {
        let key = installationKeyPrefix + providerId
        if let existing = UserDefaults.standard.string(forKey: key), uuidShaped(existing) {
            return existing
        }
        let fresh = UUID().uuidString.lowercased()
        UserDefaults.standard.set(fresh, forKey: key)
        return fresh
    }

    // MARK: UUID helpers

    static func uuidShaped(_ s: String) -> Bool {
        let parts = s.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.map({ $0.count }) == [8, 4, 4, 4, 12] else { return false }
        return parts.allSatisfy { $0.allSatisfy { $0.isHexDigit } }
    }

    /// Deterministic UUID-shaped id. Nothing security-sensitive: it only has to
    /// look like a UUID and stay stable for the same seed, so a dependency-free
    /// FNV-style mix is enough (and avoids pulling CryptoKit in for a cosmetic
    /// field). Kept in-tree because the file list is explicit — see the note at
    /// the top of this section.
    static func derivedUUID(from seed: String) -> String {
        var h1: UInt64 = 0xcbf2_9ce4_8422_2325
        var h2: UInt64 = 0x9e37_79b9_7f4a_7c15
        for byte in seed.utf8 {
            h1 = (h1 ^ UInt64(byte)) &* 0x0000_0100_0000_01b3
            h2 = (h2 &+ UInt64(byte)) &* 0x0000_0100_0000_01b3 ^ (h2 >> 29)
        }
        var bytes = [UInt8]()
        for shift in stride(from: 56, through: 0, by: -8) { bytes.append(UInt8((h1 >> UInt64(shift)) & 0xff)) }
        for shift in stride(from: 56, through: 0, by: -8) { bytes.append(UInt8((h2 >> UInt64(shift)) & 0xff)) }
        bytes[6] = (bytes[6] & 0x0f) | 0x70   // version 7, like the captured ids
        bytes[8] = (bytes[8] & 0x3f) | 0x80   // RFC 4122 variant
        let chars = Array(bytes.map { String(format: "%02x", $0) }.joined())
        func slice(_ from: Int, _ to: Int) -> String { String(chars[from..<to]) }
        return "\(slice(0, 8))-\(slice(8, 12))-\(slice(12, 16))-\(slice(16, 20))-\(slice(20, 32))"
    }
}
