import Foundation
import CryptoKit

// Ordinary chat only: image/voice/OAuth and legacy instances with no preference
// retain their existing wire path. No hostname guessing or background probes.
enum ProviderChatAPIFormat: String, Codable, CaseIterable, Sendable {
    case chatCompletions, responses
}
enum ProviderChatAPIMode: String, Codable, CaseIterable, Sendable {
    case automatic, chatCompletions, responses
}

// A structured capacity rejection occurs before any stream/parser/tool event.
// Preserve its sanitized cause through format correction; it is not a format error.
struct ProviderContextCapacityRejection: LocalizedError, Sendable {
    let message: String
    var exposedOutput = false
    var limitTokens: Int? = nil
    var originIsCurrent: (@MainActor @Sendable () async -> Bool)? = nil
    var errorDescription: String? { message }
    static func parse(status: Int, body: String, safeMessage: String) -> Self? {
        guard matches(status: status, body: body), let data = body.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let error = root["error"] as? [String: Any] else { return nil }
        return Self(message: safeMessage, limitTokens: ProviderCapacityNumbers.limit(error: error))
    }
    static func matches(status: Int, body: String) -> Bool {
        guard [400, 413].contains(status), body.utf8.count <= 16_384,
              let data = body.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let error = root["error"] as? [String: Any] else { return false }
        return matchesError(error)
    }
    static func matchesError(_ error: [String: Any]) -> Bool {
        let code = (error["code"] as? String)?.lowercased()
        let type = (error["type"] as? String)?.lowercased()
        let codes = [code, type].compactMap { $0 }
        if codes.contains(where: { $0 == "context_length_exceeded" || $0 == "context_window_exceeded" }) {
            return true
        }
        // Some compatible relays use the generic OpenAI `invalid_request_error`
        // type even when the message explicitly says that this input exceeds a
        // numeric per-conversation context window. Accept only that narrow
        // wording plus an independently parsed token upper bound; ordinary
        // invalid requests, byte limits and rate/quota errors remain terminal.
        // A more-specific `code` always wins over the generic `type`.
        guard (code == nil || code == "invalid_request_error"),
              code == "invalid_request_error" || type == "invalid_request_error",
              let message = error["message"] as? String,
              ProviderCapacityNumbers.limit(error: error) != nil else { return false }
        let lowerMessage = message.lowercased()
        return lowerMessage.contains("input exceeds the context window")
            || lowerMessage.contains("input exceeded the context window")
            || lowerMessage.contains("本会话上下文已超过")
            || lowerMessage.contains("会话上下文已超过")
    }
}

// HTTP 200 may carry a terminal SSE error, not a completed answer. Accept
// only the same explicit limit evidence as HTTP, before generic LLM mapping.
// payloadBytes is measured from the actual SSE payload, not re-serialized JSON.
enum ProviderStreamLimitRejection {
    static func parse(event: [String: Any], payloadBytes: Int, responses: Bool,
                      allowCapacity: Bool) -> Error? {
        guard (1...16_384).contains(payloadBytes) else { return nil }
        let type = event["type"] as? String ?? ""
        let error: [String: Any]
        if let value = event["error"] as? [String: Any],
           type.isEmpty || type == "error" || type == "response.failed" {
            error = value
        } else if let response = event["response"] as? [String: Any],
                  type == "response.failed" || response["status"] as? String == "failed",
                  let value = response["error"] as? [String: Any] {
            error = value
        } else if type == "error" {
            error = event
        } else {
            return nil
        }
        if var rejection = ProviderTurnLimitRejection.parseError(error) {
            rejection.responses = responses
            rejection.httpStatus = 200
            return rejection
        }
        if allowCapacity, ProviderContextCapacityRejection.matchesError(error) {
            return ProviderContextCapacityRejection(
                message: "服务商在流中明确拒绝：本会话上下文已超过上限（本次 HTTP 200，不代表回复成功）。",
                limitTokens: ProviderCapacityNumbers.limit(error: error))
        }
        return nil
    }
}

enum ProviderChatAPIError: LocalizedError {
    case unavailable, unverified, correctionFailed, requestScopeChanged, scopeChanged
    var errorDescription: String? {
        switch self {
        case .unavailable: return "此配置暂不支持自动识别，原来的接口方式没有改变。"
        case .unverified: return "没有收到有效的模型回复，未保存接口模式；不会继续尝试其它入口。"
        case .correctionFailed: return "按站点明确要求纠正接口后仍未成功，已停止，不会反复换接口或换 Key。"
        case .requestScopeChanged: return "本次请求的配置或 Key 已变化，已停止；未自动重发。"
        case .scopeChanged: return "配置或 Key 已变化，未保存本次接口模式记忆；原有设置未改。"
        }
    }
}
// Keeps the original non-format cause after any exposed event or the single
// correction, while explicitly forbidding downstream key/group replay.
struct ProviderChatAPINoReplayFailure: LocalizedError, CustomStringConvertible, CustomDebugStringConvertible {
    let underlying: Error
    let recoveryContext: String?
    let exposedOutput: Bool

    init(underlying: Error, recoveryContext: String? = nil, exposedOutput: Bool = false) {
        if let prior = underlying as? Self {
            self.underlying = prior.underlying
            self.recoveryContext = recoveryContext ?? prior.recoveryContext
            self.exposedOutput = exposedOutput || prior.exposedOutput
        } else {
            self.underlying = underlying
            self.recoveryContext = recoveryContext
            self.exposedOutput = exposedOutput
        }
    }

    func afterSummaryToolStep(exposed: Bool, status: Int?) -> Self {
        let receipt = status.map { "（HTTP \($0)）" } ?? ""
        let reason = exposed ? "接收回复时中断" : "请求未完成"
        return Self(underlying: self, recoveryContext: "后续任务\(reason)\(receipt)。",
                    exposedOutput: exposed)
    }

    // Only fixed client context and numeric HTTP metadata; never a response body.
    func recovering(afterTurnRejection: Bool, exposedOutput: Bool, stage: String? = nil, httpStatus: Int? = nil) -> Self {
        let earlier = afterTurnRejection ? "先前请求曾被轮数限制拒绝；" : "按已记录的轮数限制整理后，"
        let current = stage == "receive" ? "本次恢复请求在接收回复时失败" : "本次恢复请求失败"
        let http = httpStatus.map {
            (200...299).contains($0) ? "（本次 HTTP \($0)，不代表回复已完整成功）" : "（本次 HTTP \($0)）"
        } ?? ""
        return Self(underlying: self, recoveryContext: recoveryContext ?? "\(earlier)\(current)\(http)。", exposedOutput: exposedOutput)
    }

    var errorDescription: String? {
        let original = (underlying as? LocalizedError)?.errorDescription ?? underlying.localizedDescription
        guard let recoveryContext else { return original } // Ordinary error display is unchanged.
        let safeOriginal = Self.safeRecoveryReason(original)
        let events = exposedOutput ? "已收到流事件（不代表已有可见正文或工具已执行）；" : ""
        return "\(recoveryContext)\(events)已停止，不再自动重发或轮换 Key。原始错误：\(safeOriginal)（本地错误码 \((underlying as NSError).code)，不是 HTTP 状态）。"
    }

    // Mirror mapHTTPError's credential filters for in-stream and local errors too.
    static func safeRecoveryReason(_ value: String, limit: Int = 4096) -> String {
        var text = String(value.prefix(limit))
        for pattern in ["(?i)\\b(?:bearer|basic)\\s+[^\\s,;\"']+",
                        "(?i)\\b(?:authorization|cookie|set-cookie|x-api-key|api[_-]?key|access[_-]?token|refresh[_-]?token|password|token|secret)\\b[\"']?\\s*[:=]\\s*[^\\r\\n]+",
                        "(?i)\\bsk-[A-Za-z0-9_-]+"] {
            text = text.replacingOccurrences(of: pattern, with: "[已隐藏]", options: .regularExpression)
        }
        return text
    }

    // AIChatVM logs String(describing:) / debug descriptions. Do not reflect
    // the retained Error: it may contain raw provider bodies or credentials.
    var description: String {
        "ProviderChatAPINoReplayFailure(recovery: \(recoveryContext != nil), exposedEvents: \(exposedOutput), localCode: \((underlying as NSError).code))"
    }
    var debugDescription: String { description }
}

struct ProviderChatEndpointRejection: Error, Sendable {
    let target: ProviderChatAPIFormat
    // A relay can name just its only usable endpoint, without spelling out
    // the rejected one. Match an entire short instruction, not an echoed URL,
    // a model name or a passing reference in a parameter/billing error.
    private static func requiresOtherEndpoint(_ text: String, fromChat: Bool) -> Bool {
        guard !text.isEmpty, text.utf8.count <= 1024 else { return false }
        let line = text.precomposedStringWithCompatibilityMapping
        let responses = #"(?:/?(?:v1/)?responses|responses api)"#
        let chat = #"(?:/?(?:v1/)?chat/completions|chat[ _-]?completions(?: api)?)"#
        let target = fromChat ? responses : chat
        let source = fromChat ? chat : responses
        let endpoint = #"(?:openai )?"# + target + #"(?: *(?:api|接口|协议|模式|端点|endpoint)){0,2}"#
            + #"(?: *\( *"# + target + #" *\))?"#
        let site = #"(?:本站|该站点|本平台|该渠道|当前渠道|此模型|该模型|本模型|当前模型|当前站点|此服务|该服务|此接口|该接口)?(?:当前|目前|暂时)? *"#
        let change = #"请(?:在客户端)?(?:切换(?:至|到)|改用|使用) *"# + endpoint
        let zh = site + #"(?:仅开放|只开放|仅支持|只支持|仅允许|只允许|仅接受|只接受|必须使用) *"# + endpoint
            + #"(?: *[,;。.]? *"# + change + #"(?: *\(如 [a-z0-9 /._+-]{1,80}\))?)?"#
        let zhPair = site + #"(?:不支持|未开放) *"# + source + #"(?:接口|协议)? *[,;。.] *"# + change
        let en = #"(?:(?:this |the )?(?:site|server|service|model|endpoint|provider|gateway) )?(?:(?:currently )?only supports?|supports? only|requires?|only accepts?) (?:the )?"# + endpoint
        let enOnly = #"(?:only (?:the )?"# + endpoint + #" (?:is supported|is available|is enabled)|(?:this |the )?model is only supported (?:on|in|via) (?:the )?"# + endpoint + #")"#
        let directive = #"(?:please (?:switch to|use) (?:the )?"# + endpoint + #"(?: instead)?|"# + change + #")"#
        return [zh, zhPair, en, enOnly, directive].contains { pattern in
            line.range(of: "^" + pattern + #"[.!。]?\z"#, options: .regularExpression) != nil
        }
    }

    // Only explicit interface evidence permits one pre-event correction.
    // Authentication, admission, billing, capacity and transport are NOT evidence.
    static func target(status: Int, body: String, fromChat: Bool) -> ProviderChatAPIFormat? {
        guard ([400,403,404,405].contains(status) || status == 422), body.utf8.count <= 16_384,
              let data = body.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let error = root["error"] as? [String: Any] else { return nil }
        let codes = [error["code"], error["type"]].compactMap { ($0 as? String)?.lowercased() }
        let denied = ["client_not_allowed", "permission_denied", "permission_error", "authorization_error",
                      "access_denied", "authentication_error", "invalid_api_key", "insufficient_quota",
                      "insufficient_balance", "billing_error", "quota_exceeded", "rate_limit_exceeded",
                      "context_length_exceeded", "context_window_exceeded"]
        guard !codes.contains(where: { denied.contains($0) }) else { return nil }
        let text = ((error["message"] as? String) ?? "").lowercased()
            .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        let nonFormatReasons = ["client_not_allowed", "permission denied", "access denied", "invalid api key",
            "unauthorized", "insufficient quota", "insufficient balance", "rate limit", "context length",
            "context window", "权限不足", "余额不足", "额度不足", "上下文超限"]
        guard !nonFormatReasons.contains(where: { text.contains($0) }) else { return nil }
        let current = fromChat ? "/v1/chat/completions" : "/v1/responses"
        let other = fromChat ? "/v1/responses" : "/v1/chat/completions"
        let currentName = fromChat ? "chat completions" : "responses api"
        let otherName = fromChat ? "responses api" : "chat completions"
        let otherPaths = [other, String(other.dropFirst()), String(other.dropFirst(3)), otherName]
        let onlyOther = otherPaths.contains { endpoint in
            ["only supports ", "only supports the ", "only supported in the ", "only supported on "].contains {
                text.contains($0 + endpoint)
            }
        } || text.contains("only the " + otherName + " is supported")
        let currentPaths = [current, String(current.dropFirst()), String(current.dropFirst(3)), currentName]
        let currentDisabled = currentPaths.contains { endpoint in
            [" is disabled", " is not supported", " is unsupported", " is not available",
             " endpoint is disabled", " endpoint is not supported", " endpoint is unsupported"].contains {
                text.contains(endpoint + $0)
            } || text.contains("not in the " + endpoint)
        }
        let directsOther = otherPaths.contains { endpoint in
            ["use ", "use the ", "please switch to "].contains { text.contains($0 + endpoint) }
        }
        let specificCodes = fromChat
            ? ["chat_completions_not_supported", "chat_completions_unsupported", "chat_completions_disabled", "responses_api_required"]
            : ["responses_not_supported", "responses_unsupported", "responses_disabled", "chat_completions_required"]
        let genericCode = codes.contains { ["unsupported_endpoint", "endpoint_not_supported", "endpoint_disabled", "unsupported_api"].contains($0) }
        let supported = [error["supported_endpoint"], error["supported_api"], root["supported_endpoint"]]
            .compactMap { ($0 as? String)?.lowercased() }
        let structuredOther = supported.contains { $0 == other || $0 == String(other.dropFirst(3))
            || $0 == (fromChat ? "responses" : "chat_completions") }
        // A bare/ordinary 403 is never a permission to change API. Explicit
        // disabled-interface 403s remain supported for legacy gateway wording.
        let legacyPair = text.contains("only supports " + other) && text.contains(current + " is disabled")
        let explicitPair = legacyPair || (onlyOther && currentDisabled)
        let structuredChoice = codes.contains(where: { specificCodes.contains($0) }) || (genericCode && structuredOther)
        // Do not broaden 403 or override a specific non-format error, an
        // explicitly different supported endpoint, or a parameter error.
        let plainEnvelope = [error["code"], error["type"]].allSatisfy { value in
            guard let value, !(value is NSNull) else { return true }
            guard let code = value as? String else { return false }
            return ["invalid_request_error", "invalid_request", "bad_request", "unsupported_endpoint",
                    "endpoint_not_supported", "endpoint_disabled", "unsupported_api"].contains(code.lowercased())
        }
        let directed = status != 403 && plainEnvelope && (error["param"] == nil || error["param"] is NSNull)
            && supported.allSatisfy { otherPaths.contains($0) || $0 == (fromChat ? "responses" : "chat_completions") }
            && requiresOtherEndpoint(text, fromChat: fromChat)
        // A Chat relay can accept a short prompt but reject historical reasoning.
        // This is a candidate for ONE pre-stream correction, not proof of support.
        // Do not remove history or redirect to a URL supplied by an error.
        let incompatibleHistory = fromChat && status == 400 && plainEnvelope
            && (error["type"] as? String)?.lowercased() == "invalid_request_error"
            && (error["param"] == nil || error["param"] is NSNull)
            && (error["code"] == nil || error["code"] is NSNull
                || (error["code"] as? String)?.lowercased() == "invalid_request_error")
            && [error["supported_endpoint"], error["supported_api"], root["supported_endpoint"], root["supported_api"]]
                .allSatisfy { $0 == nil || $0 is NSNull }
            && (text == "cannot preserve chat reasoning or refusal history on this route"
                || text == "cannot preserve chat reasoning or refusal history on this route.")
        guard incompatibleHistory || explicitPair || structuredChoice || directed || (status != 403 && currentDisabled && directsOther) else { return nil }
        return fromChat ? .responses : .chatCompletions
    }
}

// This reference travels with the request worker, including rebuilt key
// providers. At most one compatibility correction, never one per key.
final class ProviderChatAPIBudget: @unchecked Sendable {
    @TaskLocal static var current: ProviderChatAPIBudget?
    private let lock=NSLock()
    private var spent=false
    // Read-only fence: a failed one-shot endpoint correction must never
    // turn into five new negotiations at the ordinary chat layer.
    var didCorrectEndpoint: Bool {
        lock.lock(); defer { lock.unlock() }; return spent
    }
    private var working: [String: ProviderChatAPIFormat] = [:]
    func workingFormat(_ scope: String) -> ProviderChatAPIFormat? {
        lock.lock(); defer { lock.unlock() }; return working[scope]
    }
    func acceptWorkingFormat(_ format: ProviderChatAPIFormat, scope: String) {
        lock.lock(); defer { lock.unlock() }; working[scope] = format
    }
    func take() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !spent else { return false }; spent=true; return true
    }
    static func worker(using supplied: ProviderChatAPIBudget? = nil,
                       _ operation: @escaping @Sendable () async -> Void) -> Task<Void,Never> {
        let budget=supplied ?? current ?? ProviderChatAPIBudget()
        return Task { await $current.withValue(budget) { await operation() } }
    }
}

struct ProviderChatAPIRecord: Codable, Sendable {
    let instanceId: String
    let configuration: String
    let credentialFingerprint: String
    let modelId: String
    let scope: String
    let format: ProviderChatAPIFormat
    let date: Date
}
final class ProviderChatAPIHistory: @unchecked Sendable {
    static let shared=ProviderChatAPIHistory()
    private let lock=NSLock()
    private let writes=DispatchQueue(label:"minis.chat-api.success-writes",qos:.utility)
    private var rows: [String:ProviderChatAPIRecord]=[:]
    private var epochs: [String:UUID]=[:]
    private let defaults: UserDefaults
    static let didChange=Notification.Name("ProviderChatAPIChoicesChanged")
    private let storageKey="provider.chat-api.verified.v2"
    private var observer:NSObjectProtocol?
    init(defaults: UserDefaults = .standard) {
        self.defaults=defaults
        if let data=defaults.data(forKey:storageKey),data.count<=256*1024,
           let decoded=try? JSONDecoder().decode([ProviderChatAPIRecord].self,from:data) {
            for row in decoded.sorted(by:{$0.date > $1.date}).prefix(128) { rows[row.scope]=row }
        }
        observer=NotificationCenter.default.addObserver(forName:Notification.Name("ProviderMultiKeyManager.didChange"),object:nil,queue:nil) { [weak self] note in
            guard note.userInfo?["quotaCredentialsUnchanged"] as? Bool != true,
                  let id=note.object as? String else{return}
            self?.invalidate(id)
        }
    }
    deinit {if let observer {NotificationCenter.default.removeObserver(observer)}}
    func epoch(_ id:String) -> UUID {
        lock.lock();defer{lock.unlock()}
        if let value=epochs[id] { return value }
        let value=UUID();epochs[id]=value;return value
    }
    func cached(_ scope:String) -> ProviderChatAPIFormat? {
        lock.lock();defer{lock.unlock()};return rows[scope]?.format
    }
    func invalidate(_ id:String) {
        lock.lock();epochs[id]=UUID();rows=rows.filter{$0.value.instanceId != id}
        enqueueSnapshotLocked();lock.unlock()
    }
    func save(scope:String,instanceId:String,epoch:UUID,format:ProviderChatAPIFormat,
              configuration:String,credentialFingerprint:String,modelId:String) -> Bool {
        lock.lock();defer{lock.unlock()}
        guard !Task.isCancelled,epochs[instanceId]==epoch else { return false }
        if let old=rows[scope],old.format==format {return true}
        rows[scope]=ProviderChatAPIRecord(instanceId:instanceId,configuration:configuration,
            credentialFingerprint:credentialFingerprint,modelId:modelId,scope:scope,format:format,date:Date())
        if rows.count>128 {
            for row in rows.values.sorted(by:{$0.date > $1.date}).dropFirst(128) { rows[row.scope]=nil }
        }
        enqueueSnapshotLocked();return true
    }
    func formats(instanceId:String,configuration:String,credentials:Set<String>) -> Set<ProviderChatAPIFormat> {
        lock.lock();defer{lock.unlock()}
        return Set(rows.values.filter {
            $0.instanceId==instanceId && $0.configuration==configuration && credentials.contains($0.credentialFingerprint)
        }.map(\.format))
    }
    func invalidateAll() {
        lock.lock()
        for id in Array(epochs.keys) {epochs[id]=UUID()}
        rows.removeAll();enqueueSnapshotLocked();lock.unlock()
    }
    private func enqueueSnapshotLocked() {
        let snapshot=Array(rows.values);let defaults=self.defaults;let key=storageKey
        // Only enqueue under lock. UserDefaults I/O never holds a cache lock.
        // One queue preserves mutation order, so an old write cannot resurrect
        // an invalidated choice. Read-back is verified before notification.
        writes.async {
            guard let data=try? JSONEncoder().encode(snapshot) else{return}
            defaults.set(data,forKey:key)
            guard defaults.data(forKey:key)==data else{return}
            DispatchQueue.main.async {
                NotificationCenter.default.post(name:Self.didChange,object:nil)
            }
        }
    }
}

final class ProviderChatAPIContext: @unchecked Sendable {
    let instance:ProviderInstance
    let scope:String
    let epoch:UUID
    let configuration:String
    let credentialFingerprint:String
    let modelId:String
    private let fallback: ProviderChatAPIFormat
    var catalogDefault: (@Sendable () -> ProviderChatAPIFormat?)?
    var initial:ProviderChatAPIFormat { catalogDefault?() ?? fallback }
    private let workingLock = NSLock()
    private var working: ProviderChatAPIFormat?
    var workingFormat: ProviderChatAPIFormat? {
        if let raw = ProviderTurnRun.current?.workingChatFormat(scope),
           let format = ProviderChatAPIFormat(rawValue: raw) { return format }
        if let format = ProviderChatAPIBudget.current?.workingFormat(scope) { return format }
        workingLock.lock(); defer { workingLock.unlock() }; return working
    }
    func acceptWorkingFormat(_ format: ProviderChatAPIFormat) {
        ProviderTurnRun.current?.acceptWorkingChatFormat(format.rawValue, scope: scope)
        ProviderChatAPIBudget.current?.acceptWorkingFormat(format, scope: scope)
        workingLock.lock(); defer { workingLock.unlock() }; working = format
    }
    let validate:@MainActor () async -> Bool
    init(instance:ProviderInstance,scope:String,configuration:String,credentialFingerprint:String,
         modelId:String,initial:ProviderChatAPIFormat,validate:@escaping @MainActor () async -> Bool) {
        self.instance=instance;self.scope=scope;self.configuration=configuration
        self.credentialFingerprint=credentialFingerprint;self.modelId=modelId;self.fallback=initial
        epoch=ProviderChatAPIHistory.shared.epoch(instance.id);self.validate=validate
    }
    func record(_ format:ProviderChatAPIFormat) async throws {
        try Task.checkCancellation()
        guard await validate() else {throw ProviderChatAPIError.scopeChanged}
        try Task.checkCancellation()
        guard ProviderChatAPIHistory.shared.save(scope:scope,instanceId:instance.id,epoch:epoch,format:format,
                configuration:configuration,credentialFingerprint:credentialFingerprint,modelId:modelId) else {
            throw ProviderChatAPIError.scopeChanged
        }
    }
}

@MainActor
enum ProviderChatAPI {
    static func invalidate(instanceId:String) { ProviderChatAPIHistory.shared.invalidate(instanceId) }
    static func fingerprint(_ string:String) -> String {
        SHA256.hash(data:Data(string.utf8)).map{String(format:"%02x",$0)}.joined()
    }
    static func instanceConfiguration(_ instance:ProviderInstance) -> String {
        // Explicit material is stable across process restarts; Codable JSON
        // dictionary order is deliberately not used as cache identity.
        let fields=[instance.id,instance.providerType.rawValue,instance.credentialType.rawValue,
                    instance.customBaseURL ?? "",String(instance.appendV1Suffix),
                    instance.chatAPIFormatMode?.rawValue ?? "legacy",instance.effectiveCustomUserAgent ?? "",
                    String(instance.azureMode),String(instance.codexClientMask)]
        let legacyMaterial = fields.map{"\($0.utf8.count):\($0)"}.joined()
        let profile = instance.responsesCompatibilityMode.map { "\($0.utf8.count):\($0)" } ?? ""
        return fingerprint(legacyMaterial + profile)
    }
    static func codexCompatibilityConfiguration(_ instance: ProviderInstance) -> String {
        // Opening/closing the switch changes permission, not the verified wire
        // profile's station/model/credential identity. Other settings still fence it.
        var scoped = instance
        scoped.codexClientMask = false
        scoped.responsesCompatibilityMode = nil
        return instanceConfiguration(scoped)
    }
    static func configuration(instance:ProviderInstance,provider:OpenAIProvider) -> String? {
        guard let identity=provider.credentialResourceIdentity else{return nil}
        var data=Data(instanceConfiguration(instance).utf8)
        let suffix="\n\(provider.customBaseURL ?? "")\n\(provider.appendV1Suffix)\n\(provider.model.id)\n\(identity)"
        data.append(Data(suffix.utf8))
        // Model override headers/body also change applicability. Only the
        // fingerprint is retained; never persist raw user headers or a key.
        if let extra=try? JSONSerialization.data(withJSONObject:provider.extraHeaders,options:.sortedKeys) {data.append(extra)}
        if let encoded=try? JSONSerialization.data(withJSONObject:provider.overrideExtraBody,options:.sortedKeys) {data.append(encoded)}
        return SHA256.hash(data:data).map{String(format:"%02x",$0)}.joined()
    }
    @discardableResult
    static func configure(_ provider:OpenAIProvider,instance:ProviderInstance,entry:ModelEntry? = nil) -> OpenAIProvider {
        defer { ProviderTurnCompaction.configure(provider, instance: instance, entry: entry) }
        guard [.openAI,.openAIResponses].contains(instance.providerType),instance.credentialType == .apiKey else{return provider}
        guard let mode=instance.chatAPIFormatMode else{return provider} // Legacy fixed choice.
        if mode != .automatic {
            provider.forceResponsesAPI = mode == .responses
            // Keep non-chat, OAuth, special channels and legacy settings on
            // their existing fixed path. Only eligible relays can negotiate.
        }
        let modality=provider.model.modalityOverride ?? .textOnly
        guard modality.contains(.textInput),modality.contains(.textOutput),
              !instance.azureMode,!instance.isOpenCodeChannel,
              !provider.codexClientMask,
              provider.perRequestHeaders == nil,let raw=instance.effectiveCustomBaseURL,
              let url=URLComponents(string:raw),let host=url.host,!host.isEmpty,
              url.user==nil,url.password==nil,
              url.scheme?.lowercased()=="https" || (url.scheme?.lowercased()=="http" && ["localhost","127.0.0.1","::1"].contains(host)),
              case .apiKey(let key)=provider.authMode,
              !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else{return provider}
        let hint: ProviderChatAPIFormat?
        switch ChatEndpointCatalog.endpoint(raw) {
        case .responses?: hint = .responses
        case .chatCompletions?: hint = .chatCompletions
        case nil: hint = nil
        }
        if hint != nil {
            let source = ChatEndpointCatalog.listSource(raw, appendV1: instance.appendV1Suffix)
            provider.customBaseURL = source.base
            provider.appendV1Suffix = source.appendV1
        }
        guard let scope=configuration(instance:instance,provider:provider) else{return provider}
        let declared = ChatEndpointCatalog.hint(model: provider.model.id, base: raw,
            appendV1: instance.appendV1Suffix, key: key,
            userAgent: instance.supportsCustomUserAgent ? instance.effectiveCustomUserAgent : nil)
        let initial = ChatEndpointCatalog.initial(verified: ProviderChatAPIHistory.shared.cached(scope),
            url: hint, declaration: declared, preference: mode)
        let credentialKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let primaryEpoch = ProviderMultiKeyManager.shared.primaryKeyEpoch(for: instance.id)
        let matches: @MainActor () -> Bool = {
            guard !Task.isCancelled,
                  let current=ProviderConfigStore.shared.instance(for:instance.id),
                  instanceConfiguration(current)==instanceConfiguration(instance),current.isEnabled else{return false}
            if let entry, !entry.hasSameRequestConfiguration(as: ProviderConfigStore.shared.entry(for: entry.id)) { return false }
            return true
        }
        let context=ProviderChatAPIContext(instance:instance,scope:scope,
                configuration:instanceConfiguration(instance),credentialFingerprint:fingerprint(credentialKey),
                modelId:provider.model.id,initial:initial) {
            guard matches() else{return false}
            let manager = ProviderMultiKeyManager.shared
            guard let credentials = await manager.currentCredentialSnapshotAsync(for:instance.id) else{return false}
            // Validate the same selected credential, then reject a membership
            // edit that landed after the worker finished but before this resume.
            return !credentialKey.isEmpty && credentials.keys.contains(credentialKey) && matches()
                && manager.primaryKeyEpoch(for: instance.id) == primaryEpoch
                && manager.isCurrentCredentialSnapshot(credentials, for:instance.id)
        }
        if mode == .automatic, hint == nil, declared == nil {
            let id = ChatEndpointCatalog.catalogID(base: raw, appendV1: instance.appendV1Suffix, key: key,
                userAgent: instance.supportsCustomUserAgent ? instance.effectiveCustomUserAgent : nil)
            let model = provider.model.id
            context.catalogDefault = { ChatEndpointCatalog.hints(id: id)[model] == "responses" ? .responses : nil }
        }
        provider.chatAPIContext=context
        provider.forceResponsesAPI = initial == .responses
        return provider
    }

    static func status(for instance:ProviderInstance) async -> String {
        guard instance.chatAPIFormatMode == .automatic else {
            return instance.chatAPIFormatMode == .responses ||
                   (instance.chatAPIFormatMode == nil && instance.providerType == .openAIResponses)
                ? "Responses API" : "Chat Completions"
        }
        guard !Task.isCancelled else{return "自动"}
        let revision = ProviderConfigStore.shared.authRevision
        let manager = ProviderMultiKeyManager.shared
        guard let snapshot = await manager.currentCredentialSnapshotAsync(for:instance.id) else{return "自动"}
        let credentials=Set(snapshot.keys.map{fingerprint($0)})
        guard !Task.isCancelled, ProviderConfigStore.shared.authRevision == revision,
              ProviderConfigStore.shared.instance(for:instance.id)==instance else{return "自动"}
        let formats=ProviderChatAPIHistory.shared.formats(instanceId:instance.id,
                         configuration:instanceConfiguration(instance),credentials:credentials)
        guard manager.isCurrentCredentialSnapshot(snapshot, for:instance.id) else{return "自动"}
        if formats.count>1 {return "自动（按模型适配）"}
        if formats.first == .responses {return "自动（已识别：Responses）"}
        if formats.first == .chatCompletions {return "自动（已识别：普通聊天）"}
        return "自动"
    }

    // Directory evidence is advisory. Only a complete reply is verified.
    // Adding an instance never sends a synthetic chat.
}

// Preserve unknown DB extras and use the existing dirty/sync/save pipeline.
// Only mode preference syncs/backups; verified credential-bound results stay local.
enum ProviderChatAPIConfiguration {
    static func merging(_ instance:ProviderInstance,into old:String?) throws -> String? {
        var object:[String:Any]=[:]
        if let old {
            guard let data=old.data(using:.utf8),let value=try JSONSerialization.jsonObject(with:data) as? [String:Any] else {
                throw ProviderChatAPIError.scopeChanged
            }
            object=value
        }
        if let mode=instance.chatAPIFormatMode {object["chatAPIFormatMode"]=mode.rawValue}
        else {object.removeValue(forKey:"chatAPIFormatMode")}
        if let mode=instance.responsesCompatibilityMode {object["responsesCompatibilityMode"]=mode}
        else {object.removeValue(forKey:"responsesCompatibilityMode")}
        guard !object.isEmpty else{return nil}
        return String(data:try JSONSerialization.data(withJSONObject:object,options:.sortedKeys),encoding:.utf8)
    }
    static func applying(_ extras:String?,to original:ProviderInstance) throws -> ProviderInstance {
        var instance=original
        guard let extras else{return instance}
        guard let data=extras.data(using:.utf8),let object=try JSONSerialization.jsonObject(with:data) as? [String:Any] else{throw ProviderChatAPIError.scopeChanged}
        if let raw=object["chatAPIFormatMode"] as? String {instance.chatAPIFormatMode=ProviderChatAPIMode(rawValue:raw)}
        if let raw=object["responsesCompatibilityMode"] as? String {instance.responsesCompatibilityMode=raw}
        return instance
    }
}

// Independent opt-in; absence/unknown means the exact legacy path, not a migration.
// Never impersonate Codex/OpenCode or make sandbox/security assertions.
enum ProviderResponsesCompatibility: String, CaseIterable, Sendable {
    case legacy, standard
    static func hash(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    static func scope(_ fields: [String]) -> String {
        hash(fields.map { "\($0.utf8.count):\($0)" }.joined())
    }
    static func apply(to original: [String: Any], scope: String, session: String?) -> [String: Any] {
        var body = original
        body["store"] = false
        // Use the real Minis session when available. Offload callers without
        // a session may supply an affinity key; otherwise omit, never invent one.
        let seed = session ?? (original["prompt_cache_key"] as? String)
        if let seed, !seed.isEmpty {
            body["prompt_cache_key"] = "minis-" + String(Self.scope([scope, seed]).prefix(58))
        }
        return body
    }
    static func diagnostic(mode: String?, applied: Bool, ua: String, scope: String?,
                           status: Int?, body: String?) -> String {
        var code = "none", type = "none"
        if let body, body.utf8.count <= 16_384, let data = body.data(using: .utf8),
           let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let error = root["error"] as? [String: Any] {
            code = safeTag(error["code"] as? String) ?? "none"
            type = safeTag(error["type"] as? String) ?? "none"
        }
        let selection = mode == standard.rawValue ? "standard" : (mode == nil || mode == legacy.rawValue ? "legacy" : "unknown")
        return "mode=\(selection) applied=\(applied ? 1 : 0) ua_source=\(ua) scope=\(scope.map { String($0.prefix(16)) } ?? "none") http=\(status ?? -1) code=\(code) type=\(type)"
    }
    static func safeTag(_ value: String?) -> String? {
        guard let value, !value.isEmpty, value.utf8.count <= 64,
              value.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0)
                  || (97...122).contains($0) || [45,46,95].contains($0) }) else { return nil }
        let allowed: Set<String> = ["client_not_allowed", "invalid_request_error", "permission_denied", "permission_error",
            "authorization_error", "access_denied", "authentication_error", "invalid_api_key", "insufficient_quota",
            "insufficient_balance", "billing_error", "quota_exceeded", "rate_limit_exceeded", "server_error",
            "context_length_exceeded", "context_window_exceeded", "unsupported_endpoint", "endpoint_not_supported",
            "endpoint_disabled", "unsupported_api", "chat_completions_not_supported", "chat_completions_unsupported",
            "chat_completions_disabled", "responses_api_required", "responses_not_supported", "responses_unsupported",
            "responses_disabled", "chat_completions_required"]
        return allowed.contains(value.lowercased()) ? value.lowercased() : "other"
    }
}

// A real station admission denial is terminal, independent of API/capacity/key.
// Only the exact structured 403 code/type establishes this error. The caller
// supplies the existing credential-scrubbed full reason; diagnostics omit it.
struct ProviderClientAdmissionRejection: LocalizedError, Sendable {
    let message: String
    var errorDescription: String? { "站点不允许此客户端（HTTP 403 / client_not_allowed）。\n" + message }
    static func matches(status: Int, body: String) -> Bool {
        guard status == 403, body.utf8.count <= 16_384, let data = body.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let error = root["error"] as? [String: Any] else { return false }
        return [error["code"], error["type"]].contains { ($0 as? String)?.lowercased() == "client_not_allowed" }
    }
}

// This is a report of completed replies, not a second routing cache.
extension ProviderChatAPIHistory {
    func verifiedLabels(instanceID: String, configuration: String, credentials: Set<String>) -> [String:String] {
        lock.lock(); let snapshot = Array(rows.values); lock.unlock()
        var choices = [String:Set<ProviderChatAPIFormat>]()
        for row in snapshot where row.instanceId == instanceID && row.configuration == configuration
            && credentials.contains(row.credentialFingerprint) {
            choices[row.modelId, default: []].insert(row.format)
        }
        return choices.mapValues { formats in
            if formats.count > 1 { return "已验证：按配置适配" }
            return formats.first == .responses ? "已验证：Responses API" : "已验证：Chat Completions"
        }
    }
}
