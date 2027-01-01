import Foundation
import CryptoKit

// Independent of the existing capacity-based auto-compaction preference.
struct ProviderTurnLimitPreferences {
    static let enabledKey = "provider.turn-limit.autoContinue.enabled.v1"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var enabled: Bool {
        get { defaults.bool(forKey: Self.enabledKey) }
        nonmutating set { defaults.set(newValue, forKey: Self.enabledKey) }
    }
}

// A non-2xx, structured server rejection, before any parser/stream is opened.
// Never infer a retry from a generic 400, rate limit or a displayed substring.
struct ProviderTurnLimitRejection: LocalizedError, Sendable {
    let limit: Int?
    var responses = false
    var confirmedServerRejection = true
    enum Stop: String, Sendable {
        case unsupportedRoute = "当前接口不支持自动整理，未切换接口或重发"
        case invalidHistory = "历史记录不完整或编号重复，未重发"
        case unsupportedContent = "历史中有无法安全保留的内容，未重发"
        case externalHistory = "历史依赖服务端记录，无法在本机安全整理"
        case invalidEncoding = "历史数据无法完整转换，未重发"
        case brokenTools = "工具调用与结果不完整或编号重复，未重发"
        case duplicateRecord = "历史中已有续接记录，未重复整理"
        case noEarlierHistory = "没有可单独整理的早期记录"
        case noSafeCut = "找不到能保留当前任务和工具结果的分界点"
        case historyBudget = "历史超过安全整理范围，可尝试手动摘要"
        case requestSize = "整理后请求仍超过大小或内存限制，可尝试手动摘要"
        case streamStalled = "续接时等待后续回复超时，未再次发送"
        case partialReply = "续接收到流事件后中断（不代表已有可见正文或工具已执行），未自动重发"
        case recoveryUsed = "本次任务已尝试过轮数恢复，未再次发送"
        case notAttempted = "尚未完成压缩恢复"
        case unavailable = "没有可安全压缩的历史，或会话状态已变化"
        case summaryFailed = "生成摘要失败"
        case skipped = "压缩未执行（正在压缩或选区不可用）"
        case cancelled = "压缩已取消"
        case commitFailed = "摘要生成后未能安全保存或应用"
        case notReduced = "摘要后有效历史 token 或回复数未减少，未重发"
        case scopeChanged = "压缩期间会话或供应商配置已变化，未重发"
        case retryRejected = "压缩后重发仍被服务商轮数限制拒绝"
        case retryFailed = "整理后的请求失败"
        case retryIncomplete = "整理后的回复未正常完整结束"
        case firstOutputTimeout = "等待恢复后的首个回复超时"
        case summaryTimeout = "压缩摘要等待超时"
    }
    var stop: Stop = .notAttempted
    var causeCode: Int? = nil
    var httpStatus: Int? = nil
    var exposedOutput = false
    func afterOutput(_ exposed: Bool) -> Self {
        var copy = self
        copy.exposedOutput = exposedOutput || exposed
        return copy
    }
    func stopped(_ reason: Stop, code: Int? = nil) -> Self {
        var result = self
        result.stop = reason
        result.causeCode = code
        // Earlier 400/409/422 belongs to the initial refusal, not a later recovery/incomplete stage.
        if reason != .notAttempted && reason != .retryRejected {
            result.httpStatus = nil
        }
        return result
    }
    var traceStop: String {
        switch stop {
        case .unsupportedRoute: return "unsupported_route"
        case .invalidHistory: return "invalid_history"
        case .unsupportedContent: return "unsupported_content"
        case .externalHistory: return "external_history"
        case .invalidEncoding: return "invalid_encoding"
        case .brokenTools: return "broken_tools"
        case .duplicateRecord: return "duplicate_record"
        case .noEarlierHistory: return "no_earlier_history"
        case .noSafeCut: return "no_safe_cut"
        case .historyBudget: return "history_budget"
        case .requestSize: return "request_size"
        case .streamStalled: return "stream_stalled"
        case .partialReply: return "partial_reply"
        case .recoveryUsed: return "recovery_used"
        case .notAttempted: return "not_attempted"
        case .unavailable: return "unavailable"
        case .summaryFailed: return "summary_failed"
        case .skipped: return "skipped"
        case .cancelled: return "cancelled"
        case .commitFailed: return "commit_failed"
        case .notReduced: return "not_reduced"
        case .scopeChanged: return "scope_changed"
        case .retryRejected: return "retry_rejected"
        case .retryFailed: return "retry_failed"
        case .retryIncomplete: return "retry_incomplete"
        case .firstOutputTimeout: return "first_output_timeout"
        case .summaryTimeout: return "summary_overall"
        }
    }
    var errorDescription: String? {
        let detail = httpStatus.map {
            (200...299).contains($0) ? "（本次 HTTP \($0)，不代表回复已完整成功）" : "（HTTP \($0)）"
        } ?? causeCode.map { "（本地错误码 \($0)，不是 HTTP 状态）" } ?? ""
        let prefix: String
        if confirmedServerRejection && [.partialReply, .retryFailed, .retryIncomplete].contains(stop) {
            prefix = "先前请求曾被轮数限制拒绝；本次恢复未正常完成："
        } else {
            prefix = confirmedServerRejection ? "服务商明确拒绝：会话回复轮数已达上限。轮数与上下文占用率分开计算。" : "自动恢复已停止："
        }
        return "\(prefix)\(stop.rawValue)\(detail)，已停止；不会反复压缩或轮换 Key。"
    }
    static func parse(status: Int, body: String) -> Self? {
        guard [400,409,422].contains(status), body.utf8.count <= 16_384,
              let data = body.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String:Any],
              let error = root["error"] as? [String:Any] else { return nil }
        return parseError(error)
    }

    /// Shared structured evidence for HTTP and bounded SSE error envelopes.
    /// The transport gate belongs to each caller; never invent an HTTP 400.
    static func parseError(_ error: [String: Any]) -> Self? {
        let code = error["code"] as? String
        let type = error["type"] as? String
        let message = error["message"] as? String ?? ""
        let symbolic = [code, type].contains("session_turn_limit_exceeded")
        // Some compatible gateways preserve the turn-limit meaning but
        // downgrade both fields to invalid_request_error. Accept that only
        // with a strict message shape; never widen this to generic 400s.
        let genericFields = [code, type].compactMap { $0 }.filter { !$0.isEmpty }
        let compatibleInvalidRequest = genericFields.contains("invalid_request_error")
            && genericFields.allSatisfy { $0 == "invalid_request_error" }
            && Self.hasExplicitTurnLimitMessage(message)
        guard symbolic || compatibleInvalidRequest else { return nil }
        // The symbolic code permits recovery; the compatibility path also
        // stores a numeric limit when the message exposes one, but never
        // invents a universal default such as 100 when the server omitted it.
        var limit: Int?
        if let number = error["limit"] as? Int, (2...1_000_000).contains(number) { limit = number }
        if limit == nil {
            let patterns = [#"(?i)(?:replied|responded)\s+(\d{1,6})\s+turns"#,
                            #"(?i)(?:limit|maximum|max|cap)\s*(?:of|is|:)?\s*(\d{1,6})\s*turns"#,
                            #"(?:已回复|已响应|上限为|最多)\s*(\d{1,6})\s*轮"#,
            #"(?i)(?:reached|hit|exceeded)\s+(?:the\s+)?(\d{1,6})\s*-\s*turns?\s+(?:limit|maximum|cap)"#,
            #"(?:会话|对话|线程)\s*(?:已达|已达到|超过)\s*(\d{1,6})\s*(?:轮|回合|次)"#]
            for pattern in patterns {
                guard let regex = try? NSRegularExpression(pattern: pattern),
                      let match = regex.firstMatch(in: message, range: NSRange(message.startIndex..., in: message)),
                      let range = Range(match.range(at: 1), in: message),
                      let number = Int(message[range]), (2...1_000_000).contains(number) else { continue }
                limit = number; break
            }
        }
        return Self(limit: limit)
    }

    /// Exact compatibility-gateway wording accepted when code/type is only
    /// invalid_request_error. This is deliberately narrower than the numeric
    /// extraction patterns above: a bare "100 turns" or arbitrary 400 text is
    /// not enough to authorize compaction and replay.
    private static func hasExplicitTurnLimitMessage(_ message: String) -> Bool {
        let normalized = message
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .replacingOccurrences(of: "\u{3000}", with: " ")
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        // Generic error fields authorize recovery only for a complete, explicit
        // refusal. An arbitrary trailing clause can change the meaning (quota,
        // login or an uncertain diagnosis), so do not accept `.*` suffixes.
        let patterns = [
            #"(?i)^(?:当前\s*)?(?:会话|对话|线程)\s*(?:已达|已达到|超过)\s*(\d{1,6})\s*(?:轮|回合|次)\s*(?:上限|限制)(?:[，。.!！]\s*请(?:新开会话|新建会话|开启新会话)继续(?:[（(]前面已完成对话不受影响[）)])?)?[。.!！]?$"#,
            #"(?i)^(?:(?:the\s+)?current\s+|this\s+|the\s+)?(?:session|conversation|thread)\s+(?:has\s+)?(?:reached|hit|exceeded)\s+(?:(?:the|its)\s+)?(?:maximum|limit|cap)\s*(?:of|is|:)?\s*(\d{1,6})\s*-?\s*(?:turns?|rounds?)[.!]?$"#,
            #"(?i)^(?:(?:the\s+)?current\s+|this\s+|the\s+)?(?:session|conversation|thread)\s+(?:has\s+)?(?:reached|hit|exceeded)\s+(?:(?:the|its)\s+)?(\d{1,6})\s*-?\s*(?:turns?|rounds?)\s*(?:limit|maximum|cap)[.!]?$"#
        ]
        return patterns.contains { pattern in
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return false }
            let range = NSRange(normalized.startIndex..., in: normalized)
            guard let match = regex.firstMatch(in: normalized, range: range),
                  let digits = Range(match.range(at: 1), in: normalized),
                  let limit = Int(normalized[digits]) else { return false }
            return (2...1_000_000).contains(limit)
        }
    }
}

// MARK: - Bounded, metadata-only compaction lifecycle
// The same attempt follows recovery -> summary -> HTTP -> marker -> retry.
// No user text, summaries, keys, raw IDs/URLs/headers or error descriptions.
enum CompactLifecycle {
    @TaskLocal static var current: CompactLifecycleTrace?
    @TaskLocal static var trigger = "manual"
    @TaskLocal static var streamProgress: (@Sendable () async -> Void)?
}
final class CompactLifecycleTrace: @unchecked Sendable {
    private let lock = NSLock()
    private let attempt = UUID().uuidString
    private let sessionHash: String
    private let started = ProcessInfo.processInfo.systemUptime
    private var active = false, ended = false
    private var sequence = 0, segments = 0, networks = 0, lateNetworkEvents = 0
    private var origin = "unknown"
    private static let stages: Set<String> = ["begin", "rejected", "compact_begin", "compact_end", "segment_begin", "segment_end", "split", "candidate", "summary_begin", "summary_end", "network_start", "network_headers", "network_first_event", "network_end", "network_cancel", "commit_begin", "commit_end", "rollback", "history", "retry_begin", "rewrite_begin", "rewrite_end", "retry_headers", "retry_error", "verification", "cancel", "end"]
    private static let numeric: Set<String> = ["network", "segment", "depth", "count", "left", "right", "chars", "bytes", "http", "events", "text_events", "text_chars", "reasoning_events", "usage_events", "unknown_events", "malformed_events", "error_code", "elapsed_ms", "before", "after", "before_tokens", "after_tokens", "recorded", "persisted", "readback", "cancelled", "candidate", "candidates", "limit", "output_tokens", "retry"]
    private static let hashes: Set<String> = ["provider_hash", "model_hash", "host_hash", "request_hash", "error_domain_hash", "marker_hash", "parent_hash"]
    private static let labels: Set<String> = ["trigger", "purpose", "route", "finish", "outcome", "cancel_origin", "reason", "stage"]
    private static let words: Set<String> = ["unknown", "none", "manual", "before_send", "capacity", "turn_limit", "learned_limit", "summary", "compact_summary", "tool_calls", "recovery", "chat_completions", "responses", "other", "success", "failed", "skipped", "cancelled", "summary_saved", "restored", "not_restored", "not_attempted", "unavailable", "summary_failed", "not_reduced", "scope_changed", "empty_summary", "invalid_response", "incomplete_stream", "size", "retry_rejected", "retry_failed", "retry_incomplete", "user_stop", "model_switch", "first_output_timeout", "summary_stall", "summary_overall", "scope_invalidated", "parent_cancel", "network_cancel", "cancel", "eof", "done", "completed", "incomplete", "length", "stop", "content_filter", "refusal", "error", "timeout", "configuration_changed", "commit_failed", "rollback_failed", "output_limit", "output_retry",
        "unsupported_route", "invalid_history", "unsupported_content", "external_history", "invalid_encoding", "broken_tools", "duplicate_record", "no_earlier_history", "no_safe_cut", "history_budget", "request_size", "stream_stalled", "partial_reply", "recovery_used", "rewrite", "encode", "transport", "headers", "receive", "http", "http_read", "network", "provider", "decode", "transient", "stream", "stream_stall", "size_guard", "rewritten", "retry_open", "active_limit", "retry_body", "continuation_unsupported_api", "continuation_incomplete_history", "continuation_unsupported_item", "continuation_remote_reference", "continuation_invalid_json", "continuation_incomplete_tools", "continuation_already_rewritten", "continuation_no_history", "continuation_no_safe_boundary", "continuation_budget_exceeded", "continuation_no_reduction"]
    init(session: String?) { sessionHash = Self.fingerprint(session ?? "unknown") }
    static func fingerprint(_ value: String) -> String {
        String(SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined().prefix(16))
    }
    func nextSegment() -> Int {
        lock.lock(); defer { lock.unlock() }; segments += 1; return segments
    }
    func nextNetwork() -> Int {
        lock.lock(); defer { lock.unlock() }; networks += 1; return networks
    }
    func cancellation() -> String {
        lock.lock(); defer { lock.unlock() }; return origin
    }
    func cancel(_ value: String) {
        let ranks = ["unknown":0, "network_cancel":1, "parent_cancel":2, "scope_invalidated":3, "first_output_timeout":4, "stream_stall":4, "summary_stall":4, "summary_overall":4, "model_switch":5, "user_stop":6]
        lock.lock()
        guard !ended else { lock.unlock(); return }
        if let rank = ranks[value], rank > (ranks[origin] ?? 0) { origin = value }
        let selected = origin
        lock.unlock()
        event("cancel", ["cancel_origin": selected])
    }
    func event(_ stage: String, _ fields: [String:String] = [:]) {
        guard Self.stages.contains(stage) else { return }
        lock.lock()
        if stage == "begin" { if active { lock.unlock(); return }; active = true }
        let lateNetwork = ended && ["network_cancel", "network_end"].contains(stage) && lateNetworkEvents < 32
        guard active, (!ended || lateNetwork), (sequence < 256 || stage == "end" || lateNetwork) else { lock.unlock(); return }
        if lateNetwork { lateNetworkEvents += 1 }
        if stage == "end" { ended = true }
        sequence += 1
        var result = ["schema":"1", "attempt":attempt, "session_hash":sessionHash,
            "event":stage, "sequence":String(sequence), "elapsed_ms":String(Int(max(0, ProcessInfo.processInfo.systemUptime-started)*1000)), "cancel_origin":origin]
        if lateNetwork { result["late"] = "1" }
        for (key,value) in fields {
            if Self.numeric.contains(key), let number = Int64(value), (-1_000_000_000...9_000_000_000).contains(number) {
                result[key] = String(number)
            } else if Self.hashes.contains(key), value == "none" || ((16...64).contains(value.count) && value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })) {
                result[key] = value
            } else if Self.labels.contains(key), Self.words.contains(value) { result[key] = value }
        }
        lock.unlock()
        guard let data = try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]),
              let line = String(data: data, encoding: .utf8) else { return }
        AppLogger(category: "CompactTrace").info(line)
    }
}

// Empty output is NOT evidence that a smaller input would succeed.
// Keep a typed error so it cannot fall into generic provider-size splitting.
enum CompactSummaryFailure: Int, LocalizedError, Sendable {
    case empty = -2, incomplete = -3, outputLimit = -4, refused = -5, invalidResponse = -6
    var traceReason: String {
        switch self {
        case .empty: return "empty_summary"
        case .incomplete: return "incomplete_stream"
        case .outputLimit: return "output_limit"
        case .refused: return "refusal"
        case .invalidResponse: return "invalid_response"
        }
    }
    var errorDescription: String? {
        switch self {
        case .empty: return "摘要没有返回有效文字，已暂停；未保存摘要，也未恢复任务。"
        case .incomplete: return "摘要响应未完整结束，已暂停；原聊天保留。"
        case .outputLimit: return "摘要达到了本次输出额度，原聊天保留。"
        case .refused: return "服务商未提供可用摘要，原聊天保留。"
        case .invalidResponse: return "摘要响应内容不一致，未保存不完整结果。"
        }
    }
}

// BEGIN COMPACT SUMMARY BUDGET
// Summary output is local to this operation. Never raise a user's model cap,
// never mutate provider settings, and retry ONLY an explicit output-limit stop.
enum CompactSummaryBudget {
    static func ceiling(window: Int, input: Int, declared: Int?) -> Int {
        let headroom = window > 0 ? max(0, window - max(0, input)) : 32768
        let modelCap = declared.map { max(0, $0) } ?? 32768
        return min(32768, min(headroom, modelCap))
    }
    static func initial(ceiling: Int) -> Int { min(8192, max(0, ceiling)) }
    static func retry(after error: Error, used: Int, ceiling: Int) -> Int? {
        guard let failure = error as? CompactSummaryFailure, failure == .outputLimit,
              used > 0, ceiling > used else { return nil }
        let next = min(ceiling, used <= Int.max / 2 ? used * 2 : Int.max)
        return next > used ? next : nil
    }
}
// END COMPACT SUMMARY BUDGET

struct ProviderTurnObservation: Codable, Sendable {
    let scope: String // SHA256(provider + config + credential + model + actual endpoint)
    let limit: Int?
    let rejectedCount: Int // outbound assistant rows: proxy, NOT server accounting
    let observationId: UUID
    var verified: Bool
    // Old summary verification is not proof that request-record continuation works.
    var continuationVerified: Bool? = nil
    let date: Date
    var trigger: Int? {
        guard verified, rejectedCount >= 6 else { return nil }
        let boundary = min(rejectedCount, limit ?? rejectedCount)
        guard boundary >= 6 else { return nil }
        return boundary - max(2, boundary / 10)
    }
    var continuationTrigger: Int? {
        guard continuationVerified == true, let limit, limit >= 6 else { return nil }
        // The count is an outbound proxy, never advertised as server accounting.
        let boundary = min(rejectedCount, limit)
        guard boundary >= 6 else { return nil }
        return boundary - max(2, boundary / 10)
    }
}

// App-local bounded history. Persist only fingerprints and numeric evidence,
// never the response body, key, URL, prompt, local chat ID or server identity.
final class ProviderTurnHistory: @unchecked Sendable {
    static let shared = ProviderTurnHistory()
    private let lock = NSLock()
    private let writes = DispatchQueue(label: "minis.turn-limit.writes", qos: .utility)
    private let defaults: UserDefaults
    private let key = "provider.turn-limit.observations.v1"
    private var rows: [String:ProviderTurnObservation] = [:]
    // A scope can have multiple live sessions at once. Keep the in-flight
    // observation by id so a rejection from another session does not revoke
    // this task's already-started recovery before it verifies its own reduced
    // request. `rows` remains the latest durable learning row used by future
    // turns; `pendingObservations` is process-local handoff state only.
    private var pendingObservations: [UUID: ProviderTurnObservation] = [:]
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: key), data.count <= 128*1024,
           let values = try? JSONDecoder().decode([ProviderTurnObservation].self, from: data) {
            for row in values.sorted(by: { $0.date > $1.date }).prefix(128)
                where row.scope.count == 64 && (0...1_000_000).contains(row.rejectedCount) &&
                      (row.limit == nil || (2...1_000_000).contains(row.limit!)) { rows[row.scope] = row }
        }
    }
    func row(_ scope: String) -> ProviderTurnObservation? {
        lock.lock(); defer { lock.unlock() }; return rows[scope]
    }
    @discardableResult
    func observe(scope: String, limit: Int?, count: Int) -> ProviderTurnObservation {
        lock.lock(); defer { lock.unlock() }
        // A new real rejection revokes prior verification immediately.
        let row = ProviderTurnObservation(scope: scope, limit: limit, rejectedCount: min(max(0,count),1_000_000), observationId: UUID(), verified: false, date: Date())
        rows[scope] = row
        pendingObservations[row.observationId] = row
        if pendingObservations.count > 256 {
            for stale in pendingObservations.values.sorted(by: { $0.date > $1.date }).dropFirst(256) {
                pendingObservations[stale.observationId] = nil
            }
        }
        enqueueLocked(); return row
    }
    @discardableResult
    func verify(_ observation: ProviderTurnObservation, reducedCount: Int, continuation: Bool = false) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !Task.isCancelled, reducedCount < observation.rejectedCount,
              let pending = pendingObservations.removeValue(forKey: observation.observationId),
              pending.scope == observation.scope,
              pending.rejectedCount == observation.rejectedCount else { return false }
        var row = observation
        if continuation { row.continuationVerified = true } else { row.verified = true }
        // Another live session may have recorded a newer rejection for the same
        // provider scope while this recovery was summarizing. That newer row
        // must remain the durable learning row, but it must not invalidate this
        // task's own verified recovery. Update only when this ticket is still
        // the current row; otherwise return success for the current task and
        // leave the newer learning evidence untouched.
        if rows[observation.scope]?.observationId == observation.observationId {
            rows[row.scope] = row
            enqueueLocked()
        } else {
            AppLogger(category: "TurnCompact").info("verification accepted from concurrent observation; durable row was newer")
        }
        return true
    }
    private func enqueueLocked() {
        if rows.count > 128 {
            for row in rows.values.sorted(by: { $0.date > $1.date }).dropFirst(128) { rows[row.scope] = nil }
        }
        let snapshot = Array(rows.values), defaults = self.defaults, key = self.key
        writes.async {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            defaults.set(data, forKey: key)
            // Read-back failure is not reported as persisted success.
            guard defaults.data(forKey: key) == data else {
                AppLogger(category: "TurnCompact").error("learning persistence readback failed")
                return
            }
        }
    }
}

// BEGIN TURN CONTINUATION RECEIPTS
struct ProviderTurnContinuationReceipt: Codable, Sendable {
    let id: UUID
    let sessionHash: String
    let scope: String
    let date: Date
    let before: Int
    let after: Int
    // Optional v1 additions: hashes/ordinals only, never UI UUIDs or text.
    var firstDate: Date? = nil
    var anchorMessageHash: String? = nil
    var anchorSortOrder: Int? = nil
    var pendingAnchor: Bool? = nil
    var method: String? = nil
    var rangeFirstMessageHash: String? = nil
    var rangeLastMessageHash: String? = nil
    var summaryMarkerHash: String? = nil
}

/// UI-only metadata: no conversation text, keys or server session identities.
@MainActor
final class ProviderTurnContinuationReceipts {
    static let shared = ProviderTurnContinuationReceipts()
    private let defaults: UserDefaults
    private let key = "provider.turn-limit.receipts.v1"
    private var rows: [ProviderTurnContinuationReceipt] = []
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let stored = defaults.data(forKey: key), stored.count <= 131_072,
           let decoded = try? JSONDecoder().decode([ProviderTurnContinuationReceipt].self, from: stored) {
            // Old versions stored multiple successes. Keep the latest result,
            // but preserve the FIRST recorded location, including unknown.
            for value in decoded.suffix(128) where Self.valid(value) {
                if let index = rows.firstIndex(where: { $0.sessionHash == value.sessionHash }) {
                    let old = rows[index]
                    var latest = value.date >= old.date ? value : old
                    let first = (value.firstDate ?? value.date) < (old.firstDate ?? old.date) ? value : old
                    latest.firstDate = first.firstDate ?? first.date
                    // Nil is provenance too: never replace an unknown FIRST
                    // location with a later success's known location.
                    latest.anchorMessageHash = first.anchorMessageHash
                    latest.anchorSortOrder = first.anchorSortOrder
                    latest.pendingAnchor = first.pendingAnchor
                    rows[index] = latest
                } else { rows.append(value) }
            }
        }
    }
    private static func valid(_ value: ProviderTurnContinuationReceipt) -> Bool {
        value.sessionHash.count == 16 && value.scope.count == 64 &&
        value.before > value.after && value.after >= 0 && value.before <= 1_000_000 &&
        [value.anchorMessageHash, value.rangeFirstMessageHash, value.rangeLastMessageHash,
         value.summaryMarkerHash].allSatisfy { $0 == nil || $0?.count == 16 } &&
        (value.anchorSortOrder == nil || value.anchorSortOrder! >= 0) &&
        (value.method == nil || value.method == "request_repack" || value.method == "summary")
    }
    @discardableResult
    func save(session: String, scope: String, before: Int, after: Int,
              pendingAnchor: Bool = false, rangeFirstMessageHash: String? = nil,
              rangeLastMessageHash: String? = nil) -> ProviderTurnContinuationReceipt? {
        let hash = CompactLifecycleTrace.fingerprint(session)
        let old = rows.first { $0.sessionHash == hash }
        let value = ProviderTurnContinuationReceipt(id: UUID(), sessionHash: hash,
            scope: scope, date: Date(), before: before, after: after,
            firstDate: old?.firstDate ?? old?.date ?? Date(),
            anchorMessageHash: old?.anchorMessageHash, anchorSortOrder: old?.anchorSortOrder,
            pendingAnchor: old == nil ? pendingAnchor : old?.pendingAnchor,
            method: "request_repack", rangeFirstMessageHash: rangeFirstMessageHash,
            rangeLastMessageHash: rangeLastMessageHash)
        guard Self.valid(value) else { return nil }
        return write(value) ? value : nil
    }
    /// Only the live owner may fill a pending anchor. A reload/Retry cannot
    /// invent one, and a later success cannot replace an existing anchor.
    @discardableResult
    func bindAnchor(session: String, receiptId: UUID, messageHash: String,
                    sortOrder: Int? = nil) -> ProviderTurnContinuationReceipt? {
        guard var value = records(for: session).last, value.id == receiptId,
              value.pendingAnchor == true, value.anchorMessageHash == nil,
              messageHash.count == 16, sortOrder == nil || sortOrder! >= 0 else { return nil }
        value.anchorMessageHash = messageHash
        value.anchorSortOrder = sortOrder
        value.pendingAnchor = false
        return write(value) ? value : nil
    }
    private func write(_ value: ProviderTurnContinuationReceipt) -> Bool {
        let next = Array((rows.filter { $0.sessionHash != value.sessionHash } + [value]).suffix(128))
        guard let data = try? JSONEncoder().encode(next), data.count <= 131_072 else { return false }
        defaults.set(data, forKey: key)
        guard defaults.data(forKey: key) == data else { return false }
        rows = next
        return true
    }
    /// Clear this chat's display metadata without touching conversation rows.
    @discardableResult
    func remove(session: String) -> Bool {
        let hash = CompactLifecycleTrace.fingerprint(session)
        let next = rows.filter { $0.sessionHash != hash }
        guard let data = try? JSONEncoder().encode(next), data.count <= 131_072 else { return false }
        defaults.set(data, forKey: key)
        guard defaults.data(forKey: key) == data else { return false }
        rows = next
        return true
    }
    func records(for session: String) -> [ProviderTurnContinuationReceipt] {
        let hash = CompactLifecycleTrace.fingerprint(session)
        return rows.filter { $0.sessionHash == hash }
    }
}
// END TURN CONTINUATION RECEIPTS

// BEGIN TURN CONTINUATION REQUEST
/// Request metadata only. No body, messages, credentials or headers retained.
final class ProviderTurnContinuationRequest: @unchecked Sendable {
    private let lock = NSLock()
    let forceRewrite: Bool
    private var sent: (before: Int, after: Int, rewritten: Bool)?
    private var taskIndices: [Int] = []
    func recordTaskIndices(_ indices: [Int]) { lock.lock(); defer { lock.unlock() }; taskIndices = indices }
    func originalTaskIndices() -> [Int] { lock.lock(); defer { lock.unlock() }; return taskIndices }
    let trace: CompactLifecycleTrace?
    init(rewrite: Bool, trace: CompactLifecycleTrace? = nil) {
        self.forceRewrite = rewrite
        self.trace = trace
    }
    // One object per actual attempt. Never recover stage data from another task.
    private var phase = "retry_open"
    private var status: Int?
    // A format correction already opened a second transport. Never stack
    // partial input recovery onto it, or an ordinary retry onto a broken repair.
    private var transports = 0
    private var partialInputClosed = false
    func closePartialInput() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !partialInputClosed else { return false }
        partialInputClosed = true  // even a veto must not fall through to a generic retry
        return !forceRewrite && transports == 1 && phase == "receive" && status == 200
    }
    func blocksPartialReplay() -> Bool {
        lock.lock(); defer { lock.unlock() }; return partialInputClosed
    }
    func beginTransport() {
        lock.lock(); defer { lock.unlock() }
        transports += 1
        phase = "transport"
        status = nil
    }
    func step(_ value: String, http: Int? = nil) {
        lock.lock(); defer { lock.unlock() }
        phase = value
        if let http { status = (100...599).contains(http) ? http : nil }
    }
    func diagnostic() -> (stage: String, http: Int?) {
        lock.lock(); defer { lock.unlock() }; return (phase, status)
    }
    func record(before: Int, after: Int, rewritten: Bool) {
        lock.lock(); defer { lock.unlock() }
        sent = (before, after, rewritten)
    }
    func snapshot() -> (before: Int, after: Int, rewritten: Bool)? {
        lock.lock(); defer { lock.unlock() }; return sent
    }
}
// END TURN CONTINUATION REQUEST

// BEGIN TURN TASK BUDGET
/// Shared only by an explicitly owned in-memory compaction handoff. Never
/// reconstructed from history/receipts; a handoff cannot buy 200 more turns.
final class ProviderTurnTaskBudget: @unchecked Sendable {
    // A single user task (including tool rounds and automatic resume) keeps
    // one Codex turn id; a new task gets a new id. Not a client identity.
    let codexCompatibilityTurnId = UUID().uuidString.lowercased()
    private let lock = NSLock()
    private var completedTurns = 0
    private var recoverySpent = false
    private var handoffSpent = false
    private var transientRetries = 0
    private var partialInputRepairUsed = false
    // One per user task, including automatic handoffs. Also consumes a slot
    // in the existing transient budget; never adds a second retry ladder.
    func takePartialInputRepair() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !partialInputRepairUsed, transientRetries < 2 else { return false }
        partialInputRepairUsed = true; transientRetries += 1
        return true
    }
    // Ordinary chat owns a separate consecutive-failure window. Do not reset
    // on open, metadata, transient text, a context repair, or an auto-handoff.
    private var ordinaryFailures = 0
    func takeOrdinaryRetry(limit: Int) -> Int? {
        lock.lock(); defer { lock.unlock() }
        guard ordinaryFailures < min(5, limit) else { return nil }
        ordinaryFailures += 1
        return ordinaryFailures
    }
    var hasOrdinaryRetries: Bool {
        lock.lock(); defer { lock.unlock() }
        return ordinaryFailures > 0
    }
    func ordinaryStepCommitted() {
        lock.lock(); defer { lock.unlock() }
        ordinaryFailures = 0
    }
    private var entryRepairSpent = false
    func takeEntryRepair() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !entryRepairSpent else { return false }; entryRepairSpent = true; return true
    }
    /// Task-wide; an automatic handoff cannot buy another retry ladder.
    func takeTransientRetry() -> Int? {
        lock.lock(); defer { lock.unlock() }
        guard transientRetries < 2 else { return nil }
        transientRetries += 1; return transientRetries
    }
    var turns: Int {
        lock.lock(); defer { lock.unlock() }; return completedTurns
    }
    func recordTurns(_ value: Int) {
        lock.lock(); defer { lock.unlock() }; completedTurns = max(completedTurns, value)
    }
    func takeRecovery() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !recoverySpent else { return false }; recoverySpent = true; return true
    }
    func takeHandoff() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !handoffSpent else { return false }; handoffSpent = true; return true
    }
}
// END TURN TASK BUDGET

// Bound to ONE agent run and inherited by nested unstructured workers. The
// compaction request is explicitly run with current=nil to prevent recursion.
final class ProviderTurnRun: @unchecked Sendable {
    @TaskLocal static var current: ProviderTurnRun?
    @TaskLocal static var isRecoverySummary = false
    // A summary may run with current=nil. Carry only the route required by
    // this one entry/credential scope, never a key or a global preference.
    struct SummaryRoute: Sendable {
        let entryId: String?
        let scope: String
        let credentialFingerprint: String
        let responses: Bool
    }
    @TaskLocal static var summaryRoute: SummaryRoute?
    let permitsFormatCorrection: @MainActor (Bool) -> Bool
    private var correctedScopes = Set<String>()
    private var toolCorrection = false
    func reserveFormatCorrection(_ scope: String, toolTail: Bool) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !streamEvents, !scope.isEmpty, correctedScopes.count < 64,
              correctedScopes.insert(scope).inserted else { return false }
        toolCorrection = toolCorrection || toolTail
        return true
    }
    func hasCorrectedToolTail() -> Bool {
        lock.lock(); defer { lock.unlock() }; return toolCorrection
    }
    @TaskLocal static var continuationRequest: ProviderTurnContinuationRequest?
    // Diagnostics only. Never bind this to the continuation codec or its rewrite policy.
    @TaskLocal static var summaryRequest: ProviderTurnContinuationRequest?
    let compact: @MainActor (String?) async -> [AgentMessage]?
    // The UI supplies the production context meter; legacy callers without a
    // token meter retain their row guard, never grant the main loop a bypass.
    let historyTokens: @Sendable ([AgentMessage]) -> Int
    let mayRetryTransient: @Sendable (Error) -> Bool
    let enabled: @MainActor () -> Bool
    /// Still owns the in-flight answer: same run/session, not stopped.
    /// Deliberately excludes a queued model switch or the feature toggle:
    /// those stop NEW recovery work, not the answer already on the wire.
    let ownsTurn: @MainActor () -> Bool
    let usesContinuation: Bool
    let continuationNotice: @MainActor (String, Int, Int) -> Void
    private let lock = NSLock()
    // Credential/model/config scope -> provisional format, for this task only.
    // Concrete providers may be rebuilt by the key wrapper between tool rounds.
    private var workingChatFormats: [String: String] = [:]
    func workingChatFormat(_ scope: String) -> String? {
        lock.lock(); defer { lock.unlock() }; return workingChatFormats[scope]
    }
    func acceptWorkingChatFormat(_ format: String, scope: String) {
        guard !scope.isEmpty, scope.utf8.count <= 128,
              format == "responses" || format == "chatCompletions" else { return }
        lock.lock(); defer { lock.unlock() }
        guard workingChatFormats[scope] != nil || workingChatFormats.count < 64 else { return }
        workingChatFormats[scope] = format
    }
    private var continuationScopes = Set<String>()
    private var continuationNotices = Set<String>()
    func continuationActive(_ scope: String) -> Bool {
        lock.lock(); defer { lock.unlock() }; return continuationScopes.contains(scope)
    }
    func activateContinuation(_ scope: String) {
        lock.lock(); defer { lock.unlock() }; continuationScopes.insert(scope)
    }
    private func takeContinuationNotice(_ scope: String) -> Bool {
        lock.lock(); defer { lock.unlock() }; return continuationNotices.insert(scope).inserted
    }
    @MainActor @discardableResult
    func reportContinuation(_ scope: String, before: Int, after: Int) -> Bool {
        guard enabled(), !Task.isCancelled, takeContinuationNotice(scope) else { return false }
        continuationNotice(scope, before, after)
        return true
    }
    // Per stream, unlike the recovery budget which lives for the whole agent run.
    // Set before starting a rewrite, including verified proactive continuation.
    private var rewritingStream = false
    private var summaryRecoveryActive = false
    func markSummaryRecovery() {
        lock.lock(); defer { lock.unlock() }
        summaryRecoveryActive = true; rewritingStream = true
    }
    func hasSummaryRecovery() -> Bool {
        lock.lock(); defer { lock.unlock() }; return summaryRecoveryActive
    }
    private var streamEvents = false
    func noteStreamEvent() {
        lock.lock(); defer { lock.unlock() }; streamEvents = true
    }
    func hasStreamEvents() -> Bool {
        lock.lock(); defer { lock.unlock() }; return streamEvents
    }
    func beginStream() {
        lock.lock(); defer { lock.unlock() }
        rewritingStream = summaryRecoveryActive
        streamEvents = false
        currentTrace = nil
    }
    func markRewritingStream() {
        lock.lock(); defer { lock.unlock() }; rewritingStream = true
    }
    func isRewritingStream() -> Bool {
        lock.lock(); defer { lock.unlock() }; return rewritingStream
    }
    private var recoverySpent = false
    let taskBudget: ProviderTurnTaskBudget
    let sessionForTrace: String?
    private var currentTrace: CompactLifecycleTrace?
    func installTrace(_ trace: CompactLifecycleTrace) {
        lock.lock(); currentTrace = trace; lock.unlock()
    }
    func lifecycle() -> CompactLifecycleTrace? {
        lock.lock(); defer { lock.unlock() }; return currentTrace
    }
    private var proactiveSpent = Set<String>()
    private var compacting = false
    private var compactionStarted: TimeInterval?
    private var compactionElapsed: TimeInterval = 0
    func compactionTime() -> TimeInterval {
        lock.lock(); defer { lock.unlock() }
        return compactionElapsed + (compactionStarted.map { max(0, ProcessInfo.processInfo.systemUptime - $0) } ?? 0)
    }
    private var compactFailure: ProviderTurnLimitRejection.Stop = .unavailable
    private var compactCause: Int?
    func noteCompactionFailure(_ stop: ProviderTurnLimitRejection.Stop, error: Error? = nil) {
        lock.lock(); defer { lock.unlock() }
        compactFailure = stop; compactCause = error.map { ($0 as NSError).code }
    }
    func compactionFailure(_ rejection: ProviderTurnLimitRejection) -> ProviderTurnLimitRejection {
        lock.lock(); defer { lock.unlock() }
        return rejection.stopped(compactFailure, code: compactCause)
    }
    func isCompacting() -> Bool {
        lock.lock(); defer { lock.unlock() }; return compacting
    }
    private func setCompacting(_ value: Bool) {
        lock.lock(); defer { lock.unlock() }
        compacting = value
        if value {
            compactionStarted = ProcessInfo.processInfo.systemUptime
            compactFailure = .unavailable; compactCause = nil
        } else if let started = compactionStarted {
            compactionElapsed += max(0, ProcessInfo.processInfo.systemUptime - started)
            compactionStarted = nil
        }
    }
    // Confirmed pre-output refusal only; no persistent marker or preference changes.
    @TaskLocal static var rejectedTurn: ProviderTurnLimitRejection?
    private var reducedMarker: (id: String, anchor: String)?
    func retainReducedMarker(_ id: String, anchor: String) {
        lock.lock(); defer { lock.unlock() }
        reducedMarker = (id, anchor)
    }
    func omitsWarmUp(session: String, marker: String, anchor: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return sessionForTrace == session && reducedMarker?.id == marker && reducedMarker?.anchor == anchor
    }
    func usesReducedMarker() -> Bool {
        lock.lock(); defer { lock.unlock() }; return reducedMarker != nil
    }
    @MainActor
    func performCompaction(_ entryId: String?, route: SummaryRoute? = nil,
                           refusal: ProviderTurnLimitRejection? = nil) async -> [AgentMessage]? {
        if let refusal {
            guard refusal.confirmedServerRejection, refusal.stop == .notAttempted,
                  !refusal.exposedOutput, !hasStreamEvents(), hasSpentRecovery(), !Task.isCancelled else {
                noteCompactionFailure(.scopeChanged); return nil
            }
        }
        lifecycle()?.event("begin", ["trigger":refusal == nil ? "learned_limit" : "turn_limit"])
        setCompacting(true); defer { setCompacting(false) }
        let reduced = await ProviderTurnRun.$rejectedTurn.withValue(refusal) {
            await ProviderTurnRun.$summaryRoute.withValue(route) { await compact(entryId) }
        }
        if reduced != nil { markSummaryRecovery() }
        return reduced
    }
    init(session: String? = nil, usesContinuation: Bool = false,
         taskBudget: ProviderTurnTaskBudget = ProviderTurnTaskBudget(),
         historyTokens: @escaping @Sendable ([AgentMessage]) -> Int = { ProviderTurnRun.count($0) },
         mayRetryTransient: @escaping @Sendable (Error) -> Bool = { _ in false },
         notice: @escaping @MainActor (String, Int, Int) -> Void = { _, _, _ in },
         enabled: @escaping @MainActor () -> Bool,
         permitsFormatCorrection: @escaping @MainActor (Bool) -> Bool = { !$0 },
         ownsTurn: (@MainActor () -> Bool)? = nil,
         compact: @escaping @MainActor (String?) async -> [AgentMessage]?) {
        self.permitsFormatCorrection = permitsFormatCorrection
        self.taskBudget = taskBudget; self.historyTokens = historyTokens
        self.mayRetryTransient = mayRetryTransient
        self.sessionForTrace = session; self.enabled = enabled; self.compact = compact
        // Default keeps older callers exactly as strict as before.
        self.ownsTurn = ownsTurn ?? enabled
        self.usesContinuation = usesContinuation; self.continuationNotice = notice
    }
    func takeRecovery() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !recoverySpent else { return false }
        guard taskBudget.takeRecovery() else { return false }
        recoverySpent = true; return true
    }
    func hasSpentRecovery() -> Bool {
        lock.lock(); defer { lock.unlock() }; return recoverySpent
    }
    func takeProactive(_ scope: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return proactiveSpent.insert(scope).inserted
    }
    static func count(_ messages: [AgentMessage]) -> Int { messages.filter { $0.role == .assistant }.count }
}

final class ProviderTurnContext: @unchecked Sendable {
    let seed: String
    let entryId: String?
    let validate: @MainActor () async -> Bool
    let confirm: @MainActor () -> Bool
    let summaryRoute: @Sendable (Bool) -> ProviderTurnRun.SummaryRoute?
    let recoveredFormat: @MainActor (Bool, Bool) async -> Void
    init(seed: String, entryId: String?, confirm: @escaping @MainActor () -> Bool = { true },
         summaryRoute: @escaping @Sendable (Bool) -> ProviderTurnRun.SummaryRoute? = { _ in nil },
         recoveredFormat: @escaping @MainActor (Bool, Bool) async -> Void = { _, _ in },
         validate: @escaping @MainActor () async -> Bool) {
        self.summaryRoute = summaryRoute; self.recoveredFormat = recoveredFormat
        self.seed = seed; self.entryId = entryId; self.validate = validate; self.confirm = confirm
    }
    @MainActor
    func observe(_ rejection: ProviderTurnLimitRejection, count: Int, run: ProviderTurnRun) async -> ProviderTurnObservation? {
        guard await validate(), confirm(), run.enabled(), !Task.isCancelled else { return nil }
        return ProviderTurnHistory.shared.observe(scope: scope(responses: rejection.responses), limit: rejection.limit, count: count)
    }
    @MainActor
    func verify(_ observation: ProviderTurnObservation, count: Int, run: ProviderTurnRun, continuation: Bool = false) async -> Bool {
        guard await validate(), confirm(), run.enabled(), !Task.isCancelled else { return false }
        return ProviderTurnHistory.shared.verify(observation, reducedCount: count, continuation: continuation)
    }
    func scope(responses: Bool) -> String {
        let material = seed + (responses ? "|responses" : "|chat/completions")
        return SHA256.hash(data: Data(material.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

@MainActor
enum ProviderTurnCompaction {
    static func configure(_ provider: OpenAIProvider, instance: ProviderInstance, entry: ModelEntry?) {
        guard [.openAI,.openAIResponses].contains(instance.providerType), instance.credentialType == .apiKey,
              provider.perRequestHeaders == nil, case .apiKey(let key) = provider.authMode,
              let seed = ProviderChatAPI.configuration(instance: instance, provider: provider) else { return }
        // Check-in/other provider edits also bump the store's UI cache counter.
        // Fence the actual instance instead, retaining asynchronous membership checks.
        let primaryEpoch = ProviderMultiKeyManager.shared.primaryKeyEpoch(for: instance.id)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let overrides = entry.flatMap { try? encoder.encode($0.overrides) } ?? Data()
        let scopedSeed = ProviderChatAPI.fingerprint(seed + String(decoding: overrides, as: UTF8.self))
        let scopeVeto: @MainActor () -> String? = {
            if ProviderMultiKeyManager.shared.primaryKeyEpoch(for: instance.id) != primaryEpoch { return "primary_key_changed" }
            guard let current = ProviderConfigStore.shared.instance(for: instance.id) else { return "instance_removed" }
            if !current.isEnabled { return "instance_disabled" }
            if ProviderChatAPI.instanceConfiguration(current) != ProviderChatAPI.instanceConfiguration(instance) { return "instance_configuration" }
            if let entry, !entry.hasSameRequestConfiguration(as: ProviderConfigStore.shared.entry(for: entry.id)) { return "entry_configuration" }
            return nil
        }
        let matches: @MainActor () -> Bool = {
            guard let reason = scopeVeto() else { return true }
            AppLogger(category: "CapacityRecovery").info("scope_veto=\(reason) scope_hash=\(scopedSeed)")
            return false
        }
        let credentialKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let automatic = provider.chatAPIContext
        let entryID = entry?.id
        provider.turnCompactionContext = ProviderTurnContext(seed: scopedSeed, entryId: entryID, confirm: matches,
            summaryRoute: { responses in
                guard let automatic else { return nil }
                return ProviderTurnRun.SummaryRoute(entryId: entryID, scope: automatic.scope,
                    credentialFingerprint: automatic.credentialFingerprint, responses: responses)
            }, recoveredFormat: { responses, completeText in
                guard let automatic, !Task.isCancelled, matches(), await automatic.validate() else { return }
                let format: ProviderChatAPIFormat = responses ? .responses : .chatCompletions
                automatic.acceptWorkingFormat(format)
                if completeText { try? await automatic.record(format) }
            }) {
            guard !Task.isCancelled, matches() else { return false }
            let manager = ProviderMultiKeyManager.shared
            guard let credentials = await manager.currentCredentialSnapshotAsync(for: instance.id) else {
                AppLogger(category: "CapacityRecovery").info("scope_veto=credential_readback scope_hash=\(scopedSeed)")
                return false
            }
            guard !credentialKey.isEmpty, credentials.keys.contains(credentialKey) else {
                AppLogger(category: "CapacityRecovery").info("scope_veto=credential_membership scope_hash=\(scopedSeed)")
                return false
            }
            guard manager.isCurrentCredentialSnapshot(credentials, for: instance.id) else {
                AppLogger(category: "CapacityRecovery").info("scope_veto=credential_revision scope_hash=\(scopedSeed)")
                return false
            }
            return matches() && !Task.isCancelled
        }
    }
}

// Do not hand a stream to the fixed-index UI consumer while recovery can
// still insert a compact divider. First event/error closes that recovery window.
final class ProviderTurnOpenGate: @unchecked Sendable {
    private let lock = NSLock()
    private enum First { case pending, recordingTimeout, event, empty, failed(Error) }
    private var first: First = .pending
    private var waiter: CheckedContinuation<Void,Never>?
    private var worker: Task<Void,Never>?
    private var cancelled = false
    func install(_ task: Task<Void,Never>) {
        lock.lock(); worker = task; let cancel = cancelled; lock.unlock()
        if cancel { task.cancel() }
    }
    func wait() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            switch first {
            case .pending, .recordingTimeout: waiter = continuation; lock.unlock()
            default: lock.unlock(); continuation.resume()
            }
        }
    }
    /// Buffer before waking prime. Holding the lock also excludes a timeout
    /// claiming a pre-event failure between the buffer and the state change.
    func yield(_ event: AgentStreamEvent, into output: AsyncThrowingStream<AgentStreamEvent,Error>.Continuation) -> Bool {
        lock.lock()
        guard !cancelled else { lock.unlock(); return false }
        if case .recordingTimeout = first { lock.unlock(); return false }
        if case .failed = first { lock.unlock(); return false }
        if case .empty = first { lock.unlock(); return false }
        output.yield(event)
        first = .event
        let continuation = waiter; waiter = nil
        lock.unlock(); continuation?.resume()
        return true
    }
    /// Only the first terminal result wins. A later error remains in the
    /// returned stream; it must NEVER be promoted into a replayable refusal.
    @discardableResult
    func finish(_ error: Error? = nil) -> Bool {
        lock.lock()
        guard case .pending = first else { lock.unlock(); return false }
        first = error.map { .failed($0) } ?? .empty
        let continuation = waiter; waiter = nil
        lock.unlock(); continuation?.resume()
        return true
    }
    /// Reserve the timeout before recording it. Never call tracing code under
    /// the gate lock; a late waiter must also wait until attribution completes.
    func finishTimeout(_ error: Error, trace: CompactLifecycleTrace?, summaryExpired: Bool) -> Bool {
        lock.lock()
        guard !cancelled, case .pending = first else { lock.unlock(); return false }
        first = .recordingTimeout
        lock.unlock()
        trace?.cancel(summaryExpired ? "summary_overall" : "first_output_timeout")
        lock.lock()
        first = .failed(error)
        let continuation = waiter; waiter = nil
        lock.unlock(); continuation?.resume()
        return true
    }
    func firstError() -> Error? {
        lock.lock(); defer { lock.unlock() }
        if case .failed(let error) = first { return error }
        return nil
    }
    func cancel() {
        lock.lock(); cancelled = true; let task = worker; lock.unlock()
        finish(CancellationError()); task?.cancel()
    }
    static func prime(_ upstream: AsyncThrowingStream<AgentStreamEvent,Error>,
                      firstOutputTimeout: TimeInterval = 120, summaryTimeout: TimeInterval = 900) async throws -> AsyncThrowingStream<AgentStreamEvent,Error> {
        let gate = ProviderTurnOpenGate()
        let run = ProviderTurnRun.current
        let result = AsyncThrowingStream<AgentStreamEvent,Error> { continuation in
            let worker = Task {
                // A first-event allowance, not a short total task deadline.
                // In-progress summaries keep their own existing watchdog.
                let timeout = Task {
                    let started = ProcessInfo.processInfo.systemUptime
                    let initialSummaryTime = run?.compactionTime() ?? 0
                    let tick = UInt64(max(0.001, min(0.1, min(firstOutputTimeout, summaryTimeout) / 4)) * 1_000_000_000)
                    while !Task.isCancelled {
                        do { try await Task.sleep(nanoseconds: tick); try Task.checkCancellation() }
                        catch { return }
                        let elapsed = max(0, ProcessInfo.processInfo.systemUptime - started)
                        let summary = max(0, (run?.compactionTime() ?? 0) - initialSummaryTime)
                        let summaryExpired = summary >= summaryTimeout
                        guard summaryExpired || max(0, elapsed - summary) >= firstOutputTimeout else { continue }
                        let error: Error
                        if run?.isRewritingStream() == true || (run?.usesContinuation == false && run?.hasSpentRecovery() == true) {
                            error = ProviderTurnLimitRejection(limit: nil, confirmedServerRejection: false).stopped(summaryExpired ? .summaryTimeout : .firstOutputTimeout)
                        } else {
                            error = LLMError.transientError(message: "等待模型首个回复超时，请重试。", statusCode: nil)
                        }
                        guard gate.finishTimeout(error, trace: run?.lifecycle(), summaryExpired: summaryExpired) else { return }
                        continuation.finish(throwing: error)
                        gate.cancel(); return
                    }
                }
                defer { timeout.cancel() }
                do {
                    for try await event in upstream {
                        try Task.checkCancellation()
                        guard gate.yield(event, into: continuation) else { return }
                        run?.noteStreamEvent()
                        timeout.cancel()
                    }
                    gate.finish()
                    continuation.finish()
                } catch {
                    gate.finish(error)
                    continuation.finish(throwing: error)
                }
            }
            gate.install(worker)
            continuation.onTermination = { _ in gate.cancel() }
        }
        await withTaskCancellationHandler(operation: { await gate.wait() }, onCancel: { gate.cancel() })
        try Task.checkCancellation()
        if let error = gate.firstError() { throw error } // Preserve the REAL typed upstream cause.
        return result
    }
}
