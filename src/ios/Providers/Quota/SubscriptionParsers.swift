// OpenMinis 1.16: subscription-only parsing. Transport, keys and persistence
// are deliberately kept out of this Foundation unit.
import Foundation

struct QuotaHTTPResponse: Sendable {
    var status: Int
    var body: Data
    /// Lower-cased names.
    var headers: [String: String]
}
struct QuotaFetchError: Error, Sendable, Equatable {
    var kind: QuotaError.Kind
    var detail: String
    var httpStatus: Int?
    var retryAfter: Date?

    func persisted(at: Date) -> QuotaError {
        QuotaError(kind: kind, detail: detail, httpStatus: httpStatus, at: at, retryAfter: retryAfter)
    }
}

enum QuotaHTTP {
    /// Maps a non-2xx response to an error; nil for 2xx.
    static func error(for r: QuotaHTTPResponse, endpoint: String, now: Date) -> QuotaFetchError? {
        switch r.status {
        case 200..<300: return nil
        case 401: return QuotaFetchError(kind: .unauthorized, detail: "HTTP 401 \(endpoint)", httpStatus: 401)
        case 403: return QuotaFetchError(kind: .forbidden, detail: "HTTP 403 \(endpoint)", httpStatus: 403)
        case 404: return QuotaFetchError(kind: .notFound, detail: "HTTP 404 \(endpoint)", httpStatus: 404)
        case 429:
            return QuotaFetchError(kind: .rateLimited, detail: "HTTP 429 \(endpoint)", httpStatus: 429,
                                   retryAfter: retryAfter(r.headers["retry-after"], now: now))
        case 500..<600:
            return QuotaFetchError(kind: .server, detail: "HTTP \(r.status) \(endpoint)", httpStatus: r.status,
                                   retryAfter: retryAfter(r.headers["retry-after"], now: now))
        default:
            return QuotaFetchError(kind: .badResponse, detail: "HTTP \(r.status) \(endpoint)", httpStatus: r.status)
        }
    }

    /// `Retry-After` as delta-seconds or an HTTP-date. Capped at one day so a
    /// broken header cannot park a subject forever.
    static func retryAfter(_ raw: String?, now: Date) -> Date? {
        guard let raw = raw?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else { return nil }
        let cap: TimeInterval = 24 * 3600
        if let secs = TimeInterval(raw), secs >= 0 {
            return now.addingTimeInterval(min(secs, cap))
        }
        guard let date = httpDate(raw) else { return nil }
        return min(max(date, now), now.addingTimeInterval(cap))
    }

    static func httpDate(_ raw: String?) -> Date? {
        guard let raw else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return f.date(from: raw)
    }

    /// server − local, when the response carries a `Date` header.
    static func clockOffset(_ r: QuotaHTTPResponse, now: Date) -> TimeInterval? {
        httpDate(r.headers["date"]).map { $0.timeIntervalSince(now) }
    }

    static func jsonObject(_ data: Data, endpoint: String) throws -> [String: Any] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw QuotaFetchError(kind: .unsupportedResponse, detail: "unreadable JSON \(endpoint)")
        }
        return obj
    }
}

enum ClaudeSubscriptionQuotaAdapter {
    static let endpoint = "api.anthropic.com/api/oauth/usage"
    /// Also this adapter's refresh interval: an active query is skipped while
    /// any source updated the data within it (product decision 2026-09-27).
    static let freshWindow: TimeInterval = 5 * 60
    // MARK: Window mapping (shared by both sources)

    struct WindowSpec: Equatable {
        var poolFamily: String
        var windowId: String
        var duration: TimeInterval?
        var target: QuotaPoolBinding.Target
        var evidence: QuotaPoolBinding.Evidence
        /// Pool name as shown.
        var label: String
    }

    private static func normalized(_ rawName: String) -> String {
        rawName.lowercased().replacingOccurrences(of: "-", with: "_")
    }

    /// The window an upstream name starts with and what qualifies it:
    /// `seven_day_opus` → (`7d`, `opus`). nil for a name that is no usage window.
    private static func parsedWindow(_ normalizedName: String) -> (id: String, qualifier: String)? {
        for (name, id) in [("five_hour", "5h"), ("5h", "5h"), ("seven_day", "7d"), ("7d", "7d")] {
            if normalizedName == name { return (id, "") }
            if normalizedName.hasPrefix(name + "_") { return (id, String(normalizedName.dropFirst(name.count + 1))) }
        }
        return nil
    }

    /// False for the neighbours sharing the same prefix or naming scheme, which
    /// are not subscription windows: `overage` and `overage-period-*` (usage
    /// credits), `slow-budget`, `grace-5h`, `grace-7d`, `extra_usage`.
    static func isUsageWindow(_ rawName: String) -> Bool {
        parsedWindow(normalized(rawName)) != nil
    }

    private static func duration(ofWindow id: String) -> TimeInterval? {
        id == "5h" ? 5 * 3600 : (id == "7d" ? 7 * 86400 : nil)
    }

    private static func modelSpec(family: String, windowId: String) -> WindowSpec {
        WindowSpec(poolFamily: "model:\(family)", windowId: windowId, duration: duration(ofWindow: windowId),
                   target: .modelFamily(pattern: "claude-\(family)*"), evidence: .explicitUpstream,
                   label: family.prefix(1).uppercased() + family.dropFirst())
    }

    private static func productSpec(name: String, label: String, windowId: String) -> WindowSpec {
        WindowSpec(poolFamily: "product:\(name)", windowId: windowId, duration: duration(ofWindow: windowId),
                   target: .product(name: name), evidence: .explicitUpstream, label: label)
    }

    /// Maps an upstream window name — API key (`five_hour`, `seven_day_opus`)
    /// or header segment (`5h`, `7d`, `7d_opus`, `7d_oi`) — to its pool / window.
    /// A qualifier always leaves the account pool: `7d_oi` read as plain `7d`
    /// would overwrite the all-models weekly figure with Fable's.
    static func spec(for rawName: String) -> WindowSpec {
        let n = normalized(rawName)
        let (id, qualifier) = parsedWindow(n) ?? (n, "")
        // "Overage included" is the Fable bucket: the official CLI names this
        // window "Fable limit", and its usage row carries the model by name.
        if qualifier == "oi" || qualifier == "overage_included" { return modelSpec(family: "fable", windowId: id) }
        for f in ["opus", "sonnet", "haiku"] where qualifier == f || qualifier.hasSuffix("_" + f) {
            return modelSpec(family: f, windowId: id)
        }
        if !qualifier.isEmpty { return productSpec(name: qualifier, label: qualifier, windowId: id) }
        return WindowSpec(poolFamily: "subscription", windowId: id, duration: duration(ofWindow: id),
                          target: .subject, evidence: .assumedSubjectWide, label: "Claude subscription")
    }

    /// `Fable 5.1` → `fable`.
    private static func modelFamily(displayName: String) -> String? {
        displayName.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init).first { $0 != "claude" }
    }

    /// One row of the usage reply's `limits[]`. Which rows exist is the
    /// server's call and a new meter needs no client release, so a row of an
    /// unknown kind is still shown, as a product pool: it never binds to a model
    /// or moves the account's status. nil only for a row without a usable name.
    static func spec(forLimitRow row: [String: Any]) -> WindowSpec? {
        guard let kind = (row["kind"] as? String)?.lowercased(), !kind.isEmpty else { return nil }
        if kind == "session" { return spec(for: "five_hour") }
        if kind == "weekly_all" { return spec(for: "seven_day") }
        let group = (row["group"] as? String)?.lowercased() ?? ""
        let windowId = group == "session" ? "5h" : (group == "weekly" || group.isEmpty ? "7d" : group)
        let scope = row["scope"] as? [String: Any]
        func displayName(_ key: String) -> String? {
            ((scope?[key] as? [String: Any])?["display_name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        }
        if let family = displayName("model").flatMap(modelFamily(displayName:)) {
            return modelSpec(family: family, windowId: windowId)
        }
        let label = displayName("surface") ?? kind
        let name = label.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: "_")
        return name.isEmpty ? nil : productSpec(name: name, label: label, windowId: windowId)
    }

    /// Utilization as a 0…1 fraction. The API reports percent (0–100) and the
    /// headers a fraction (0–1). A header value above 2 is read as a percent
    /// too, so a format change degrades to the right number, not 100×.
    static func fraction(_ value: Decimal, isPercent: Bool) -> Decimal {
        if isPercent || value > 2 { return value / 100 }
        return value
    }

    // MARK: Active: /api/oauth/usage

    /// `{"five_hour":{"utilization":6.0,"resets_at":"2025-11-04T04:59:59.94+00:00"},
    ///   "seven_day":{…}, "seven_day_opus":{…}|null, "seven_day_oauth_apps":null, "extra_usage":{…},
    ///   "limits":[{"kind":"weekly_scoped","group":"weekly","percent":40,"resets_at":"…",
    ///              "scope":{"model":{"display_name":"Fable"}},"severity":"normal","is_active":false}]}`
    ///
    /// Bodies without `limits` still parse. When both forms name a window the
    /// named field wins: it is the same figure with more precision (`percent`
    /// is whole). Two rows for one model family keep the fuller one.
    static func parseUsage(_ data: Data, subjectId: QuotaSubjectID, adapterId: String = "claude.oauth-usage",
                           now: Date) throws -> UpstreamQuotaSnapshot {
        let obj = try QuotaHTTP.jsonObject(data, endpoint: endpoint)
        let prov = QuotaProvenance(source: .providerDashboardAPI, confidence: .observedClient,
                                   adapterId: adapterId, endpoint: endpoint, relayHost: nil)
        func window(_ spec: WindowSpec, percent: Decimal, resetsAt: Any?) -> QuotaWindow {
            QuotaWindow(id: spec.windowId, duration: spec.duration, isRolling: true,
                        reportedUsedFraction: fraction(percent, isPercent: true),
                        resetsAt: (resetsAt as? String).flatMap(parseISODate), observedAt: now, provenance: prov)
        }
        var windows: [(WindowSpec, QuotaWindow)] = []
        for (key, value) in obj {
            guard isUsageWindow(key),
                  let w = value as? [String: Any],
                  let u = QuotaDecimalParser.parse(w["utilization"]) else { continue }
            let spec = spec(for: key)
            windows.append((spec, window(spec, percent: u, resetsAt: w["resets_at"])))
        }
        let named = Set(windows.map { "\($0.0.poolFamily)|\($0.0.windowId)" })
        var fromRows: [String: (WindowSpec, QuotaWindow)] = [:]
        for row in (obj["limits"] as? [Any])?.compactMap({ $0 as? [String: Any] }) ?? [] {
            guard let spec = spec(forLimitRow: row), let percent = QuotaDecimalParser.parse(row["percent"]) else { continue }
            let key = "\(spec.poolFamily)|\(spec.windowId)"
            guard !named.contains(key) else { continue }
            let w = window(spec, percent: percent, resetsAt: row["resets_at"])
            if let held = fromRows[key]?.1.reportedUsedFraction, let new = w.reportedUsedFraction, held >= new { continue }
            fromRows[key] = (spec, w)
        }
        windows += fromRows.values
        guard !windows.isEmpty else {
            throw QuotaFetchError(kind: .unsupportedResponse, detail: "no usage windows in \(endpoint)")
        }
        return snapshot(windows, subjectId: subjectId, provenance: prov, verdict: nil, verdictFamily: "subscription", now: now)
    }

    // MARK: Passive: anthropic-ratelimit-unified-* headers

    static let headerPrefix = "anthropic-ratelimit-unified-"

    /// nil when the response carries no unified window. `headers` keys are
    /// matched case-insensitively.
    static func parseHeaders(_ headers: [String: String], subjectId: QuotaSubjectID,
                             adapterId: String = "claude.oauth-usage", now: Date) -> UpstreamQuotaSnapshot? {
        var byWindow: [String: [String: String]] = [:]
        var overallStatus: String?
        var claim: String?
        for (rawKey, value) in headers {
            let key = rawKey.lowercased()
            guard key.hasPrefix(headerPrefix) else { continue }
            let rest = String(key.dropFirst(headerPrefix.count))
            if rest == "status" { overallStatus = value.lowercased(); continue }
            if rest == "representative-claim" { claim = value; continue }
            for field in ["utilization", "reset", "status"] where rest.hasSuffix("-" + field) {
                let window = String(rest.dropLast(field.count + 1))
                byWindow[window, default: [:]][field] = value
            }
        }
        let prov = QuotaProvenance(source: .officialHeaders, confidence: .observedClient,
                                   adapterId: adapterId, endpoint: "response headers", relayHost: nil)
        var windows: [(WindowSpec, QuotaWindow)] = []
        for (name, fields) in byWindow where isUsageWindow(name) {
            guard let raw = fields["utilization"], let u = QuotaDecimalParser.parse(string: raw) else { continue }
            let spec = spec(for: name)
            guard u >= 0 else { continue }
            let resets = fields["reset"].flatMap { raw -> Date? in
                guard let seconds = TimeInterval(raw), seconds > 0, seconds < 253_402_300_800 else { return nil }
                return Date(timeIntervalSince1970: seconds)
            }
            windows.append((spec, QuotaWindow(id: spec.windowId, duration: spec.duration, isRolling: true,
                                              reportedUsedFraction: fraction(u, isPercent: false),
                                              resetsAt: resets, observedAt: now, provenance: prov)))
        }
        guard !windows.isEmpty else { return nil }
        let verdict: QuotaPool.Verdict? = {
            switch overallStatus {
            case "allowed": return .allowed
            case "allowed_warning": return .warning
            case "rejected": return .rejected
            default: return nil
            }
        }()
        // The overall status answers for the limit the claim names: Fable's
        // limit running out leaves every other model usable.
        let verdictFamily = claim.flatMap { isUsageWindow($0) ? spec(for: $0).poolFamily : nil } ?? "subscription"
        return snapshot(windows, subjectId: subjectId, provenance: prov, verdict: verdict,
                        verdictFamily: verdictFamily, now: now)
    }

    // MARK: Shared assembly

    private static func snapshot(_ windows: [(WindowSpec, QuotaWindow)], subjectId: QuotaSubjectID,
                                 provenance: QuotaProvenance, verdict: QuotaPool.Verdict?,
                                 verdictFamily: String, now: Date) -> UpstreamQuotaSnapshot {
        var pools: [QuotaPoolKey: QuotaPool] = [:]
        var bindings: [QuotaPoolBinding] = []
        for (spec, window) in windows.sorted(by: { $0.1.id < $1.1.id }) {
            let key = QuotaPoolKey(subject: subjectId, family: spec.poolFamily)
            if pools[key] == nil {
                pools[key] = QuotaPool(
                    id: key, subjectId: subjectId, kind: .usageWindow, unit: .percentOnly,
                    vendorLabel: spec.label,
                    amounts: nil, windows: [],
                    verdict: spec.poolFamily == verdictFamily ? verdict : nil,
                    unlimited: false, provenance: provenance, observedAt: now)
                bindings.append(QuotaPoolBinding(poolKey: key, target: spec.target, evidence: spec.evidence))
            }
            pools[key]?.windows.append(window)
        }
        return UpstreamQuotaSnapshot(id: UUID(), subjectId: subjectId, provenance: provenance, capturedAt: now,
                                     serverClockOffset: nil, plan: nil,
                                     pools: pools.values.sorted { $0.id.rawValue < $1.id.rawValue },
                                     bindings: bindings, accountAvailable: nil)
    }

    static func parseISODate(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }
}

enum CodexSubscriptionQuotaAdapter {
    static let endpoint = "chatgpt.com/backend-api/wham/usage"
    static let freshWindow: TimeInterval = 5 * 60
    static let headerPrefix = "x-codex-"
    static func windowId(minutes: Int) -> String {
        switch minutes {
        case 300: return "5h"
        case 10080: return "7d"
        case let m where m % 1440 == 0: return "\(m / 1440)d"
        case let m where m % 60 == 0: return "\(m / 60)h"
        default: return "\(minutes)m"
        }
    }

    // MARK: Active: /backend-api/wham/usage

    /// `{"plan_type":"plus","rate_limit":{"allowed":true,"limit_reached":false,
    ///   "primary_window":{"used_percent":42,"limit_window_seconds":18000,"reset_after_seconds":3600,"reset_at":1735693200},
    ///   "secondary_window":{…}},"credits":{"has_credits":true,"unlimited":false,"balance":"12.5"},
    ///   "additional_rate_limits":[{"limit_name":"GPT-5.3-Codex-Spark","rate_limit":{"primary_window":{…}}}]}`
    static func parseUsage(_ data: Data, subjectId: QuotaSubjectID, adapterId: String = "codex.wham-usage",
                           now: Date) throws -> UpstreamQuotaSnapshot {
        let obj = try QuotaHTTP.jsonObject(data, endpoint: endpoint)
        let prov = QuotaProvenance(source: .providerDashboardAPI, confidence: .observedClient,
                                   adapterId: adapterId, endpoint: endpoint, relayHost: nil)
        var groups: [(family: String, target: QuotaPoolBinding.Target, evidence: QuotaPoolBinding.Evidence,
                      windows: [QuotaWindow], verdict: QuotaPool.Verdict?)] = []

        func windows(of rateLimit: [String: Any]) -> [QuotaWindow] {
            ["primary_window", "secondary_window"].compactMap { key in
                guard let w = rateLimit[key] as? [String: Any],
                      let used = QuotaDecimalParser.parse(w["used_percent"]) else { return nil }
                let seconds = QuotaDecimalParser.parse(w["limit_window_seconds"])
                    .flatMap { $0 > 0 && $0 <= 315_576_000 ? NSDecimalNumber(decimal: $0).intValue : nil }
                let id = seconds.map { windowId(minutes: $0 / 60) } ?? (key == "primary_window" ? "primary" : "secondary")
                let reset: Date? = {
                    if let at = QuotaDecimalParser.parse(w["reset_at"]), at > 0, at < 253_402_300_800 {
                        return Date(timeIntervalSince1970: NSDecimalNumber(decimal: at).doubleValue)
                    }
                    if let after = QuotaDecimalParser.parse(w["reset_after_seconds"]), after >= 0, after <= 315_576_000 {
                        return now.addingTimeInterval(NSDecimalNumber(decimal: after).doubleValue)
                    }
                    return nil
                }()
                return QuotaWindow(id: id, duration: seconds.map(TimeInterval.init), isRolling: true,
                                   reportedUsedFraction: used / 100, resetsAt: reset, observedAt: now, provenance: prov)
            }
        }
        func verdict(of rateLimit: [String: Any]) -> QuotaPool.Verdict? {
            if (rateLimit["limit_reached"] as? Bool) == true || (rateLimit["allowed"] as? Bool) == false { return .rejected }
            return rateLimit["allowed"] as? Bool == true ? .allowed : nil
        }

        if let rl = obj["rate_limit"] as? [String: Any] {
            let ws = windows(of: rl)
            if !ws.isEmpty { groups.append(("codex", .subject, .assumedSubjectWide, ws, verdict(of: rl))) }
        }
        for extra in (obj["additional_rate_limits"] as? [[String: Any]]) ?? [] {
            guard let name = extra["limit_name"] as? String, !name.isEmpty,
                  let rl = extra["rate_limit"] as? [String: Any] else { continue }
            let ws = windows(of: rl)
            if !ws.isEmpty {
                groups.append(("model:\(QuotaModelKey.normalize(name))", .model(key: QuotaModelKey.normalize(name)),
                               .explicitUpstream, ws, verdict(of: rl)))
            }
        }

        var pools: [QuotaPool] = []
        var bindings: [QuotaPoolBinding] = []
        for g in groups {
            let key = QuotaPoolKey(subject: subjectId, family: g.family)
            pools.append(QuotaPool(id: key, subjectId: subjectId, kind: .usageWindow, unit: .percentOnly,
                                   vendorLabel: g.family == "codex" ? "ChatGPT subscription" : g.family,
                                   amounts: nil, windows: g.windows, verdict: g.verdict, unlimited: false,
                                   provenance: prov, observedAt: now))
            bindings.append(QuotaPoolBinding(poolKey: key, target: g.target, evidence: g.evidence))
        }
        if let credits = obj["credits"] as? [String: Any], (credits["has_credits"] as? Bool) == true {
            let unlimited = (credits["unlimited"] as? Bool) == true
            let balance = QuotaDecimalParser.parse(credits["balance"])
            if balance != nil || unlimited {
                let key = QuotaPoolKey(subject: subjectId, family: "credits")
                pools.append(QuotaPool(id: key, subjectId: subjectId, kind: .prepaidBalance, unit: .credits(name: nil),
                                       vendorLabel: "Credits", amounts: balance.map { QuotaAmounts(remaining: $0) },
                                       windows: [], verdict: nil, unlimited: unlimited, provenance: prov, observedAt: now))
                bindings.append(QuotaPoolBinding(poolKey: key, target: .subject, evidence: .assumedSubjectWide))
            }
        }
        guard !pools.isEmpty else {
            throw QuotaFetchError(kind: .unsupportedResponse, detail: "no rate_limit windows in \(endpoint)")
        }
        let plan = (obj["plan_type"] as? String).map { QuotaPlan(rawId: $0, tierName: nil) }
        return UpstreamQuotaSnapshot(id: UUID(), subjectId: subjectId, provenance: prov, capturedAt: now,
                                     serverClockOffset: nil, plan: plan, pools: pools, bindings: bindings,
                                     accountAvailable: nil)
    }

    // MARK: Passive: x-codex-* headers

    /// `x-codex-primary-used-percent: 12.0`, `x-codex-primary-window-minutes: 300`,
    /// `x-codex-primary-reset-at: <epoch>` or `x-codex-primary-reset-after-seconds: <n>`,
    /// same for `secondary`. nil when the reply carries none.
    static func parseHeaders(_ headers: [String: String], subjectId: QuotaSubjectID,
                             adapterId: String = "codex.wham-usage", now: Date) -> UpstreamQuotaSnapshot? {
        var h: [String: String] = [:]
        for (k, v) in headers { h[k.lowercased()] = v }
        let prov = QuotaProvenance(source: .officialHeaders, confidence: .observedClient,
                                   adapterId: adapterId, endpoint: "response headers", relayHost: nil)
        var windows: [QuotaWindow] = []
        for slot in ["primary", "secondary"] {
            guard let raw = h["x-codex-\(slot)-used-percent"], let used = QuotaDecimalParser.parse(string: raw) else { continue }
            guard used >= 0 else { continue }
            let minutes = h["x-codex-\(slot)-window-minutes"].flatMap { raw -> Int? in
                guard let value = Int(raw.trimmingCharacters(in: .whitespaces)), (1...5_259_600).contains(value) else { return nil }
                return value
            }
            let reset: Date? = {
                if let at = h["x-codex-\(slot)-reset-at"].flatMap({ TimeInterval($0) }), at > 0, at < 253_402_300_800 { return Date(timeIntervalSince1970: at) }
                if let after = h["x-codex-\(slot)-reset-after-seconds"].flatMap({ TimeInterval($0) }), after >= 0, after <= 315_576_000 {
                    return now.addingTimeInterval(after)
                }
                return nil
            }()
            windows.append(QuotaWindow(id: minutes.map(windowId(minutes:)) ?? slot,
                                       duration: minutes.map { TimeInterval($0) * 60 }, isRolling: true,
                                       reportedUsedFraction: used / 100, resetsAt: reset, observedAt: now,
                                       provenance: prov))
        }
        guard !windows.isEmpty else { return nil }
        let key = QuotaPoolKey(subject: subjectId, family: "codex")
        let pool = QuotaPool(id: key, subjectId: subjectId, kind: .usageWindow, unit: .percentOnly,
                             vendorLabel: "ChatGPT subscription", amounts: nil, windows: windows, verdict: nil,
                             unlimited: false, provenance: prov, observedAt: now)
        return UpstreamQuotaSnapshot(id: UUID(), subjectId: subjectId, provenance: prov, capturedAt: now,
                                     serverClockOffset: nil, plan: nil, pools: [pool],
                                     bindings: [QuotaPoolBinding(poolKey: key, target: .subject, evidence: .assumedSubjectWide)],
                                     accountAvailable: nil)
    }
}

enum KimiCodeQuotaAdapter {
    static let hosts = ["api.kimi.com", "api.kimi.ai"]

    static func endpoint(host: String) -> String { "\(host)/coding/v1/usages" }
    static func parse(_ data: Data, endpoint: String = "api.kimi.com/coding/v1/usages",
                      subjectId: QuotaSubjectID, adapterId: String = "kimicode.usages",
                      now: Date) throws -> UpstreamQuotaSnapshot {
        let obj = try QuotaHTTP.jsonObject(data, endpoint: endpoint)
        let prov = QuotaProvenance(source: .providerDashboardAPI, confidence: .observedClient,
                                   adapterId: adapterId, endpoint: endpoint, relayHost: nil)
        var windows: [QuotaWindow] = []
        var usedIds: [String: Int] = [:]
        func uniqueId(_ id: String) -> String {
            let n = (usedIds[id] ?? 0) + 1
            usedIds[id] = n
            return n == 1 ? id : "\(id) #\(n)"
        }

        // Top-level `usage`: the CLI's default label for it is "Weekly limit".
        if let usage = obj["usage"] as? [String: Any], let amounts = amounts(usage) {
            let name = label(usage)
            windows.append(QuotaWindow(id: uniqueId(name ?? "weekly"), duration: nil,
                                       calendarPeriod: name == nil ? .week : nil, isRolling: false,
                                       amounts: amounts, resetsAt: resetsAt(usage, now: now),
                                       observedAt: now, provenance: prov))
        }
        // `limits[]`: each with its own window; `detail` holds the counts when present.
        for (index, element) in ((obj["limits"] as? [Any]) ?? []).enumerated() {
            guard let item = element as? [String: Any] else { continue }
            let detail = (item["detail"] as? [String: Any]) ?? item
            guard let amounts = amounts(detail) else { continue }
            let window = (item["window"] as? [String: Any]) ?? [:]
            let seconds = durationSeconds(window: window, item: item, detail: detail)
            let id = label(item) ?? label(detail)
                ?? seconds.flatMap { $0.isFinite && $0 >= 60 && $0 < 315_576_000 ? CodexSubscriptionQuotaAdapter.windowId(minutes: Int($0 / 60)) : nil }
                ?? "limit \(index + 1)"
            windows.append(QuotaWindow(id: uniqueId(id), duration: seconds, isRolling: seconds != nil,
                                       amounts: amounts, resetsAt: resetsAt(detail, now: now) ?? resetsAt(item, now: now) ?? resetsAt(window, now: now),
                                       observedAt: now, provenance: prov))
        }
        guard !windows.isEmpty else {
            throw QuotaFetchError(kind: .unsupportedResponse,
                                  detail: "no usable usage/limits in \(endpoint)")
        }
        let key = QuotaPoolKey(subject: subjectId, family: "subscription")
        let pool = QuotaPool(id: key, subjectId: subjectId, kind: .usageWindow,
                             unit: .custom(name: "Kimi Code usage"), vendorLabel: "Kimi Code",
                             amounts: nil, windows: windows, verdict: nil, unlimited: false,
                             provenance: prov, observedAt: now)
        return UpstreamQuotaSnapshot(id: UUID(), subjectId: subjectId, provenance: prov, capturedAt: now,
                                     serverClockOffset: nil, plan: nil, pools: [pool],
                                     bindings: [QuotaPoolBinding(poolKey: key, target: .subject,
                                                                 evidence: .assumedSubjectWide)],
                                     accountAvailable: nil)
    }

    /// limit + used, or limit + remaining (the CLI derives used = limit - remaining).
    /// nil when there is no positive limit or neither count, or a count is negative.
    static func amounts(_ d: [String: Any]) -> QuotaAmounts? {
        guard let limit = QuotaDecimalParser.parse(d["limit"]), limit > 0 else { return nil }
        let used = QuotaDecimalParser.parse(d["used"])
        let remaining = QuotaDecimalParser.parse(d["remaining"])
        guard used != nil || remaining != nil else { return nil }
        if let used, used < 0 { return nil }
        if let remaining, remaining < 0 { return nil }
        return QuotaAmounts(total: limit, used: used, remaining: remaining)
    }

    static func label(_ d: [String: Any]) -> String? {
        for key in ["name", "title", "scope"] {
            if let s = d[key] as? String {
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { return String(t.prefix(40)) }
            }
        }
        return nil
    }

    /// `duration` + `timeUnit` (MINUTE / HOUR / DAY; anything else = seconds,
    /// as in the CLI), looked up in window, then item, then detail.
    static func durationSeconds(window: [String: Any], item: [String: Any], detail: [String: Any]) -> TimeInterval? {
        let raw = QuotaDecimalParser.parse(window["duration"]) ?? QuotaDecimalParser.parse(item["duration"])
            ?? QuotaDecimalParser.parse(detail["duration"])
        guard let raw, raw > 0 else { return nil }
        let value = NSDecimalNumber(decimal: raw).doubleValue
        let unit = ((window["timeUnit"] ?? item["timeUnit"] ?? detail["timeUnit"]) as? String ?? "").uppercased()
        if unit.contains("MINUTE") { return value * 60 }
        if unit.contains("HOUR") { return value * 3600 }
        if unit.contains("DAY") { return value * 86400 }
        return value
    }

    /// An absolute reset (ISO 8601 - the CLI trims nanoseconds - or epoch
    /// seconds / milliseconds), else a relative one in seconds.
    static func resetsAt(_ d: [String: Any], now: Date) -> Date? {
        for key in ["reset_at", "resetAt", "reset_time", "resetTime"] {
            guard let v = d[key], !(v is NSNull) else { continue }
            if let s = v as? String {
                if let date = parseISO(s), date.timeIntervalSince1970 > 0 { return date }
                if let n = Double(s.trimmingCharacters(in: .whitespaces)), let date = epoch(n) { return date }
                continue
            }
            if let n = QuotaDecimalParser.parse(v), let date = epoch(NSDecimalNumber(decimal: n).doubleValue) { return date }
        }
        for key in ["reset_in", "resetIn", "ttl", "window"] {
            guard let n = QuotaDecimalParser.parse(d[key]) else { continue }
            let seconds = NSDecimalNumber(decimal: n).doubleValue
            if seconds.isFinite, seconds > 0, seconds <= 315_576_000 {
                return now.addingTimeInterval(seconds)
            }
        }
        return nil
    }

    private static func epoch(_ n: Double) -> Date? {
        let seconds = n >= 1e12 ? n / 1000 : n
        guard seconds.isFinite, seconds > 0, seconds < 253_402_300_800 else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    /// "2025-12-23T05:24:18.443553353Z" included: the fraction is cut to
    /// milliseconds first, which ISO8601DateFormatter accepts.
    static func parseISO(_ raw: String) -> Date? {
        var s = raw.trimmingCharacters(in: .whitespaces)
        if let dot = s.firstIndex(of: "."),
           let end = s[dot...].firstIndex(where: { !$0.isNumber && $0 != "." }) {
            let fraction = s[s.index(after: dot)..<end]
            if fraction.count > 3 { s = String(s[..<dot]) + "." + fraction.prefix(3) + String(s[end...]) }
        }
        return ClaudeSubscriptionQuotaAdapter.parseISODate(s)
    }
}
