import Foundation
import CryptoKit
import CoreFoundation

/// Numeric evidence is optional. The symbolic capacity code, not a number,
/// authorizes the recovery path. Never mine arbitrary digits from a tutorial,
/// request ID, byte count or the request's input-token count.
enum ProviderCapacityNumbers {
    static func limit(error: [String: Any]) -> Int? {
        for key in ["context_window", "context_window_tokens", "max_context_tokens", "limit"] {
            if key == "limit", (error["unit"] as? String)?.lowercased() != "tokens" { continue }
            if let value = error[key] as? NSNumber,
               CFGetTypeID(value) != CFBooleanGetTypeID(),
               let number = Int(value.stringValue), (1_000...100_000_000).contains(number) {
                return number
            }
        }
        return limit(in: error["message"] as? String ?? "")
    }
    static func limit(in text: String) -> Int? {
        let number = #"([0-9]{1,3}(?:,[0-9]{3})+|[0-9]+(?:\.[0-9]+)?)\s*(k|K|万)?(?![0-9.,A-Za-z_])"#
        let patterns = [
            #"(?i)(?:maximum|max)\s+context\s+(?:length|window|size)\s*(?:is|of|:|=)?\s*"# + number + #"\s*(?:tokens?\b)?"#,
            #"(?i)(?:context|conversation)\s+(?:token\s+)?(?:limit|window|capacity)\s*(?:is|of|:|=)?\s*"# + number + #"\s*(?:tokens?\b)?"#,
            #"(?:上下文|会话)(?:tokens?|令牌)?(?:容量|长度|窗口)?(?:的)?(?:上限|限制|最多|最大)(?:允许)?(?:为|是|[:：=])?\s*"# + number + #"\s*(?:个)?(?:tokens?|令牌)?"#,
            #"(?i)context\s+window\s*(?:of\s+this\s+model\s*)?\(\s*"# + number + #"\s*-?\s*tokens?\s*(?:limit\s*)?per\s+conversation\s*\)"#,
            #""# + number + #"\s*(?:个)?(?:tokens?|令牌)\s*(?:的(?:会话)?上限|[（(](?:单个|单)?会话上限[）)])"#
        ]
        var candidates = Set<Int>()
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let range = Range(match.range(at: 1), in: text),
                      let raw = Double(text[range].replacingOccurrences(of: ",", with: "")) else { continue }
                let suffix = String(text[range.upperBound...].prefix(32))
                if suffix.range(of: #"^\s*(?:k|万)?\s*bytes?\b"#, options: [.regularExpression, .caseInsensitive]) != nil { continue }
                let unit = Range(match.range(at: 2), in: text).map { String(text[$0]).lowercased() } ?? ""
                let value = raw * (unit == "k" ? 1_000 : unit == "万" ? 10_000 : 1)
                guard value.isFinite, value.rounded() == value, (1_000...100_000_000).contains(value) else { continue }
                candidates.insert(Int(value))
            }
        }
        // Conflicting explicit upper bounds are not a licence to guess.
        return candidates.count == 1 ? candidates.first : nil
    }
    static func requested(in text: String) -> Int? {
        let patterns = [
            #"(?i)(?:you\s+)?(?:requested|request(?:ed)?\s+(?:contains|uses|has))\s*([0-9][0-9,]*)\s*tokens?\b"#,
            #"(?i)(?:input|prompt)\s+(?:token\s+)?(?:count|tokens|length)\s*(?:is|:|=)?\s*([0-9][0-9,]*)\s*(?:tokens?\b)?"#,
            #"(?:本次请求|实际输入|输入令牌数|输入token数)(?:为|是|[:：=])?\s*([0-9][0-9,]*)\s*(?:tokens?|令牌)?"#
        ]
        var values = Set<Int>()
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let range = Range(match.range(at: 1), in: text),
                      let value = Int(text[range].replacingOccurrences(of: ",", with: "")),
                      (1_000...100_000_000).contains(value) else { continue }
                let suffix = String(text[range.upperBound...].prefix(32))
                if suffix.range(of: #"^\s*(?:k|万)?\s*bytes?\b"#, options: [.regularExpression, .caseInsensitive]) != nil { continue }
                values.insert(value)
            }
        }
        return values.count == 1 ? values.first : nil
    }
}

/// Metadata only: a transport failure without HTTP is not a capacity refusal.
/// Unknown provider/decode errors are diagnosable but never auto-replayable.
enum ProviderRequestFailure {
    static func kind(_ error: Error) -> String {
        // Diagnose the original cause without granting the no-replay envelope
        // a second retry/key ladder. Action permission stays below, unwrapped.
        if let failure = error as? ProviderChatAPINoReplayFailure { return kind(failure.underlying) }
        if error is CancellationError { return "cancelled" }
        if error is ProviderContextCapacityRejection { return "capacity" }
        if let failure = error as? ProviderTurnLimitRejection {
            if failure.confirmedServerRejection { return "turn_limit" }
            if let status = failure.httpStatus, (500...599).contains(status) { return "http_5xx" }
            return failure.traceStop
        }
        if let llm = error as? LLMError {
            switch llm {
            case .networkError: return "transport"
            case .decodingError: return "decode"
            case .rateLimited: return "rate_limit"
            case .transientError(_, let status): return status.map { (500...599).contains($0) ? "http_5xx" : "http" } ?? "transient"
            default: return "provider"
            }
        }
        return (error as NSError).domain == NSURLErrorDomain ? "transport" : "unknown"
    }
    static func mayRetryBeforeFirstEvent(_ error: Error) -> Bool {
        if error is CancellationError || error is ProviderContextCapacityRejection || error is ProviderChatAPINoReplayFailure { return false }
        if let failure = error as? ProviderTurnLimitRejection {
            return !failure.confirmedServerRejection && !failure.exposedOutput
                && failure.httpStatus.map { [502, 503, 504].contains($0) } == true
        }
        if let llm = error as? LLMError {
            switch llm {
            case .networkError(let underlying): return safeTransport(underlying as NSError)
            case .transientError(_, let status): return status == nil || status.map { [502, 503, 504].contains($0) } == true
            default: return false
            }
        }
        return safeTransport(error as NSError)
    }
    private static func safeTransport(_ error: NSError) -> Bool {
        error.domain == NSURLErrorDomain && [NSURLErrorTimedOut, NSURLErrorNetworkConnectionLost,
            NSURLErrorCannotConnectToHost, NSURLErrorDNSLookupFailed, NSURLErrorNotConnectedToInternet,
            NSURLErrorCannotParseResponse].contains(error.code)
    }
    static func underlying(_ error: Error) -> NSError {
        if let failure = error as? ProviderChatAPINoReplayFailure { return underlying(failure.underlying) }
        var current: NSError
        if let llm = error as? LLMError {
            switch llm {
            case .networkError(let cause), .decodingError(let cause): current = cause as NSError
            case .unknown(let cause): current = (cause ?? error) as NSError
            default: current = error as NSError
            }
        } else { current = error as NSError }
        for _ in 0..<4 {
            guard let next = current.userInfo[NSUnderlyingErrorKey] as? NSError, next !== current else { break }
            current = next
        }
        return current
    }
    static func trace(_ error: Error, veto: String, events: Bool) {
        let ns = underlying(error)
        AppLogger(category: "CapacityRecovery").info("kind=\(kind(error)) veto=\(veto) events=\(events ? 1 : 0) code=\(ns.code) domain_hash=\(CompactLifecycleTrace.fingerprint(ns.domain))")
    }
}

/// Exact persisted task/tool contents, not just row IDs/order. Opaque native
/// reasoningEcho is deliberately absent: it is not persisted by ChatStore.
/// Unsupported/non-JSON tool arguments fail closed instead of granting a lease.
enum ProviderTaskHistoryFingerprint {
    static func make(_ history: ArraySlice<AgentMessage>) -> String? {
        var hash = SHA256()
        func field(_ text: String) {
            let data = Data(text.utf8)
            hash.update(data: Data("\(data.count):".utf8)); hash.update(data: data)
        }
        func bytes(_ data: Data?) { field(data.map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() } ?? "nil") }
        for message in history {
            guard let raw = message.dbMessageId else { return nil }
            field(raw); field(message.role.rawValue); field(message.reasoningContent ?? "")
            for part in message.parts {
                switch part {
                case .text(let text): field("text"); field(text)
                case .toolUse(let id, let name, let input, let offloaded):
                    guard JSONSerialization.isValidJSONObject(input),
                          let data = try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys]) else { return nil }
                    field("call"); field(id); field(name); field(String(offloaded)); bytes(data)
                case .toolResult(let id, let name, let content, let error, let data, let mime, let url, let path, let offloaded):
                    field("result"); field(id); field(name); field(content); field(String(error)); bytes(data)
                    field(mime ?? ""); field(url ?? ""); field(path ?? ""); field(String(offloaded))
                case .imageData(let data, let mime, let path):
                    field("image"); bytes(data); field(mime); field(path ?? "")
                }
            }
            field("end_message")
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
