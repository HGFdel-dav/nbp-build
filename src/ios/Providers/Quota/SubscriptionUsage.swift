import Foundation
import Combine
import CryptoKit
import SwiftUI

// No relay inference or cross-account pooling. Usage is scoped to the signed-in
// instance, not a provider title, model display name or arbitrary custom URL.
struct SubscriptionQuotaRoute: Equatable, Sendable {
    let id: String
    let vendor: QuotaVendor
    let endpoint: String
    let oauth: Bool

    init?(_ instance: ProviderInstance) {
        guard instance.isEnabled, !instance.azureMode, !instance.isOpenCodeChannel else { return nil }
        if instance.providerType == .kimiCode, instance.credentialType == .apiKey,
           ProviderMultiKeyManager.shared.isEnabled(for: instance.id) { return nil }
        id = instance.id
        oauth = instance.credentialType == .oauth
        var host: String?
        var path = ""
        if let base = instance.effectiveCustomBaseURL {
            guard let c = URLComponents(string: base), c.scheme == "https", c.port == nil || c.port == 443,
                  c.user == nil, c.password == nil, c.fragment == nil, c.query == nil,
                  let name = c.host?.lowercased(), !name.isEmpty else { return nil }
            host = name
            path = c.path
            while path.hasSuffix("/") { path.removeLast() }
            if instance.appendV1Suffix, !path.hasSuffix("/v1") { path += "/v1" }
        }
        switch instance.providerType {
        case .anthropic:
            guard oauth, host == nil || host == "api.anthropic.com",
                  host == nil || path == "/v1" else { return nil }
            vendor = .claudeSubscription
            endpoint = ClaudeSubscriptionQuotaAdapter.endpoint
        case .openAI, .openAIResponses:
            guard oauth, host == nil || host == "api.openai.com",
                  host == nil || path == "/v1" else { return nil }
            vendor = .codexSubscription
            endpoint = CodexSubscriptionQuotaAdapter.endpoint
        case .kimiCode:
            let kimiHost = host ?? "api.kimi.com"
            guard KimiCodeQuotaAdapter.hosts.contains(kimiHost),
                  host == nil || path == "/coding/v1" else { return nil }
            vendor = .kimiCode
            endpoint = KimiCodeQuotaAdapter.endpoint(host: kimiHost)
        default: return nil
        }
    }

    var subject: QuotaSubjectID { QuotaSubjectID(vendor: vendor, accountKey: "instance:" + id) }

    func parse(_ data: Data, at now: Date) throws -> UpstreamQuotaSnapshot {
        switch vendor {
        case .claudeSubscription: return try ClaudeSubscriptionQuotaAdapter.parseUsage(data, subjectId: subject, now: now)
        case .codexSubscription: return try CodexSubscriptionQuotaAdapter.parseUsage(data, subjectId: subject, now: now)
        case .kimiCode: return try KimiCodeQuotaAdapter.parse(data, endpoint: endpoint, subjectId: subject, now: now)
        default: throw URLError(.unsupportedURL)
        }
    }
}

// Only provider factories in a native OAuth branch issue this context. Never
// send it to the server or recover account identity from a model name.
struct SubscriptionObservation: Sendable {
    let route: SubscriptionQuotaRoute
    let auth: UInt

    @MainActor init?(_ instance: ProviderInstance) {
        guard let r = SubscriptionQuotaRoute(instance), r.oauth,
              r.vendor == .claudeSubscription || r.vendor == .codexSubscription else { return nil }
        route = r
        auth = ProviderConfigStore.shared.authRevision
    }

    // Executed on the transport callback queue; no additional request, body,
    // arbitrary headers, cookies, logging or credential access.
    func receive(_ response: HTTPURLResponse) {
        guard (200..<300).contains(response.statusCode) || response.statusCode == 429,
              let url = response.url, url.scheme == "https", url.port == nil || url.port == 443,
              url.user == nil, url.password == nil, let host = url.host?.lowercased() else { return }
        let claude = route.vendor == .claudeSubscription
        if claude {
            guard host == "api.anthropic.com", url.path == "/v1/messages" else { return }
        } else {
            guard route.vendor == .codexSubscription, host == "chatgpt.com",
                  url.path == "/backend-api/codex/responses" else { return }
        }
        let prefix = claude ? ClaudeSubscriptionQuotaAdapter.headerPrefix : CodexSubscriptionQuotaAdapter.headerPrefix
        var fields: [String: String] = [:]
        for (raw, value) in response.allHeaderFields {
            guard let key = (raw as? String)?.lowercased(), key.hasPrefix(prefix), key.utf8.count <= 96,
                  let text = value as? String, text.utf8.count <= 128 else { continue }
            let name = String(key.dropFirst(prefix.count))
            if claude {
                guard name == "status" || name == "representative-claim" || name.hasSuffix("-reset")
                        || name.hasSuffix("-utilization") || name.hasSuffix("-status") else { continue }
            } else {
                let slots = ["primary-", "secondary-"]
                guard let slot = slots.first(where: { name.hasPrefix($0) }),
                      ["used-percent", "window-minutes", "reset-at", "reset-after-seconds"].contains(String(name.dropFirst(slot.count))) else { continue }
            }
            guard fields.count < 48, fields[key] == nil else { return }
            fields[key] = text
        }
        guard !fields.isEmpty else { return }
        let now = Date()
        let parsed = claude
            ? ClaudeSubscriptionQuotaAdapter.parseHeaders(fields, subjectId: route.subject, now: now)
            : CodexSubscriptionQuotaAdapter.parseHeaders(fields, subjectId: route.subject, now: now)
        guard let snapshot = parsed else { return }
        Task { @MainActor in SubscriptionQuotaStore.shared.observe(snapshot, source: self) }
    }
}

@MainActor final class SubscriptionQuotaStore: ObservableObject {
    static let shared = SubscriptionQuotaStore()
    struct Entry {
        let route: SubscriptionQuotaRoute
        let auth: UInt
        let snapshot: UpstreamQuotaSnapshot
        let lastFullRefresh: Date?
    }
    @Published private var entries: [String: Entry] = [:]
    @Published private(set) var busy: Set<String> = []
    @Published private(set) var errors: [String: String] = [:]
    @Published private(set) var retry: [String: Date] = [:]
    private var tickets: [String: UUID] = [:]
    // An instance keeps its public ID when edited. Never inherit a throttle
    // from a different endpoint, vendor or login.
    private struct RefreshScope {
        let route: SubscriptionQuotaRoute
        let auth: UInt
        var record: QuotaRefreshRecord?
        var archive: SubscriptionQuotaArchive?
        var owner: String?
    }
    private var scopes: [String: RefreshScope] = [:]
    private struct ResolvedRequest {
        let request: URLRequest
        let credentialFingerprint: String
    }
    private var observers = Set<AnyCancellable>()
    private let transport: URLSession

    private init() {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 18
        transport = URLSession(configuration: config, delegate: RelayQuotaRedirectGuard(), delegateQueue: nil)
        ProviderConfigStore.shared.$authRevision.dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.invalidate() }.store(in: &observers)
        NotificationCenter.default.publisher(for: ProviderMultiKeyManager.didChange)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in self?.invalidate() }.store(in: &observers)
    }

    // One timer for the whole app, not one task per picker row. A view can
    // be remounted with a different account before its previous read exits.
    private var viewers: [UUID: String] = [:]
    private var foregroundTask: Task<Void, Never>?
    private var started = false

    func start() {
        guard !started else { return }
        started = true
        AppLifecycle.publisher(for: AppLifecycle.didBecomeActive)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in self?.startForeground() }.store(in: &observers)
        AppLifecycle.publisher(for: AppLifecycle.willResignActive)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in
                self?.foregroundTask?.cancel()
                self?.foregroundTask = nil
                // Discard the generation of any view-owned request, too.
                self?.tickets.removeAll()
                self?.busy.removeAll()
                // Require a fresh identity check when returning to the app.
                self?.entries.removeAll(); self?.retry.removeAll(); self?.errors.removeAll()
                self?.scopes.removeAll()
            }.store(in: &observers)
        if AppLifecycle.isActive { startForeground() }
    }

    private func startForeground() {
        foregroundTask?.cancel()
        foregroundTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: 3_000_000_000)
                while !Task.isCancelled, AppLifecycle.isActive {
                    await self?.refreshDue()
                    try await Task.sleep(nanoseconds: 60_000_000_000)
                }
            } catch { return }
        }
    }

    func watch(_ route: SubscriptionQuotaRoute) async {
        let token = UUID()
        viewers[token] = route.id
        defer { viewers[token] = nil }
        await refresh(route)
        // SwiftUI cancels .task when the view leaves or the route changes.
        while !Task.isCancelled {
            do { try await Task.sleep(nanoseconds: 3_600_000_000_000) } catch { break }
        }
    }

    private func refreshDue() async {
        guard AppLifecycle.isActive, !SessionLockStore.shared.appIsLocked,
              !SessionLockStore.shared.showPrivacyScreen else { return }
        let watched = Set(viewers.values)
        let routes = ProviderConfigStore.shared.instances.compactMap { SubscriptionQuotaRoute($0) }
        // Use the existing single-flight gate. Visit visible accounts first.
        SubscriptionQuotaArchive.prune(keeping: Set(routes.map(\.id)))
        for route in routes.sorted(by: { watched.contains($0.id) && !watched.contains($1.id) }) {
            guard !Task.isCancelled, AppLifecycle.isActive else { break }
            await refresh(route, unattended: !viewers.values.contains(route.id))
        }
    }

    private func invalidate() {
        entries.removeAll(); tickets.removeAll(); busy.removeAll(); errors.removeAll(); retry.removeAll(); scopes.removeAll()
    }

    private func current(_ route: SubscriptionQuotaRoute, auth: UInt) -> Bool {
        let config = ProviderConfigStore.shared
        guard config.authRevision == auth, let live = config.instance(for: route.id),
              SubscriptionQuotaRoute(live) == route else { return false }
        return !SessionLockStore.shared.appIsLocked && !SessionLockStore.shared.showPrivacyScreen
    }

    func snapshot(_ route: SubscriptionQuotaRoute) -> UpstreamQuotaSnapshot? {
        guard AppLifecycle.isActive, let value = entries[route.id], value.route == route,
              current(route, auth: value.auth) else { return nil }
        return value.snapshot
    }

    private func request(_ route: SubscriptionQuotaRoute) async throws -> ResolvedRequest {
        guard let url = URL(string: "https://" + route.endpoint) else { throw URLError(.badURL) }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 14)
        req.httpShouldHandleCookies = false
        let id = route.id
        let bearer: String
        switch route.vendor {
        case .claudeSubscription:
            if route.oauth, let manual = await Self.manualBearer(instanceId: id) { bearer = manual }
            else { bearer = try await ClaudeOAuthManager.shared.validAccessToken(instanceId: id) }
            req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
            for (name, value) in ClaudeCLIMimicry.headers { req.setValue(value, forHTTPHeaderField: name) }
        case .codexSubscription:
            if route.oauth, let manual = await Self.manualBearer(instanceId: id) { bearer = manual }
            else {
                bearer = try await CodexOAuthManager.shared.validAccessToken(instanceId: id)
                req.setValue(CodexOAuthManager.shared.accountId(instanceId: id), forHTTPHeaderField: "ChatGPT-Account-Id")
                req.setValue("codex_cli_rs/\(OpenAIProvider.codexClientVersion) (iOS; arm64)", forHTTPHeaderField: "User-Agent")
                req.setValue("codex_cli_rs", forHTTPHeaderField: "Originator")
            }
        case .kimiCode:
            if route.oauth, let manual = await Self.manualBearer(instanceId: id) { bearer = manual }
            else if route.oauth {
                bearer = try await KimiOAuthManager.shared.validAccessToken(instanceId: id)
            } else {
                // Never label a rotating ring with an arbitrary key's subscription.
                let value = await Task.detached(priority: .utility) { () -> String? in
                    guard !ProviderMultiKeyManager.shared.isEnabled(for: id) else { return nil }
                    return ProviderKeychainHelper.loadAPIKey(instanceId: id)
                }.value
                guard let value else { throw URLError(.userAuthenticationRequired) }
                bearer = value
            }
        default: throw URLError(.unsupportedURL)
        }
        guard !bearer.isEmpty else { throw URLError(.userAuthenticationRequired) }
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("Bearer " + bearer, forHTTPHeaderField: "Authorization")
        let account = req.value(forHTTPHeaderField: "ChatGPT-Account-Id") ?? ""
        let digest = Self.identity(bearer, account)
        return ResolvedRequest(request: req, credentialFingerprint: digest)
    }

    private static func manualBearer(instanceId: String) async -> String? {
        await Task.detached(priority: .utility) { () -> String? in
            guard let raw = ProviderKeychainHelper.loadOAuthString(instanceId: instanceId, account: "manual-oauth-token")?
                    .trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
            return raw
        }.value
    }

    nonisolated private static func identity(_ bearer: String, _ account: String) -> String {
        SHA256.hash(data: Data((String(bearer.utf8.count) + ":" + bearer + account).utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    // This lookup must never renew a credential, probe an endpoint or choose a
    // different key from a rotating ring just to display cached data.
    private static func localOwner(_ route: SubscriptionQuotaRoute) async -> String? {
        let id = route.id
        if route.oauth, let manual = await manualBearer(instanceId: id) { return identity(manual, "") }
        return await Task.detached(priority: .utility) { () -> String? in
            let value: String?
            var account = ""
            switch route.vendor {
            case .claudeSubscription:
                value = ProviderKeychainHelper.loadOAuthToken(instanceId: id, as: ClaudeTokenStorage.self)?.accessToken
            case .codexSubscription:
                let token = ProviderKeychainHelper.loadOAuthToken(instanceId: id, as: CodexTokenStorage.self)
                value = token?.accessToken
                account = token?.accountId ?? ""
            case .kimiCode:
                if route.oauth {
                    value = ProviderKeychainHelper.loadOAuthToken(instanceId: id, as: KimiTokenStorage.self)?.accessToken
                } else {
                    guard !ProviderMultiKeyManager.shared.isEnabled(for: id) else { return nil }
                    value = ProviderKeychainHelper.loadAPIKey(instanceId: id)
                }
            default: return nil
            }
            guard let value, !value.isEmpty else { return nil }
            return identity(value, account)
        }.value
    }

    private func persistUsage(_ route: SubscriptionQuotaRoute, auth: UInt) {
        let id = route.id
        guard current(route, auth: auth), let scope = scopes[id], scope.auth == auth,
              scope.route == route, let archive = scope.archive else { return }
        let value = snapshot(route)
        archive.write(.init(savedAt: Date(), snapshot: value,
                            lastFullRefresh: value == nil ? nil : entries[id]?.lastFullRefresh, record: scope.record))
    }

    private func restoreUsage(_ route: SubscriptionQuotaRoute, auth: UInt, ticket: UUID) async {
        let id = route.id
        let local = await Self.localOwner(route)
        guard !Task.isCancelled, AppLifecycle.isActive, tickets[id] == ticket, current(route, auth: auth) else { return }
        if let prior = scopes[id]?.owner {
            if prior == local { return }
            entries[id] = nil; retry[id] = nil; errors[id] = nil
            scopes[id] = RefreshScope(route: route, auth: auth, record: nil)
        }
        guard let owner = local else { return }
        let archive = SubscriptionQuotaArchive(route: route, owner: owner)
        let row = await archive.read()
        guard !Task.isCancelled, AppLifecycle.isActive, tickets[id] == ticket, current(route, auth: auth),
              await Self.localOwner(route) == owner, tickets[id] == ticket, !Task.isCancelled,
              AppLifecycle.isActive, current(route, auth: auth) else { return }
        scopes[id]?.owner = owner
        scopes[id]?.archive = archive
        // Headers may arrive before (or during) this read. Replay them over
        // the cached full snapshot, never replace their more recent windows.
        let observed = snapshot(route)
        if let row {
            if let existing = row.snapshot {
                entries[id] = Entry(route: route, auth: auth, snapshot: existing, lastFullRefresh: row.lastFullRefresh)
                if let observed { merge(observed, route: route, auth: auth, authoritative: false) }
            }
            if let r = row.record {
                scopes[id]?.record = r
                let end = max(r.serverCooldownUntil ?? .distantPast,
                              r.lastForcedAt?.addingTimeInterval(QuotaRefreshPolicy().forcedMinInterval) ?? .distantPast)
                retry[id] = end > Date() ? end : nil
                if r.error != nil { errors[id] = "上次未能更新额度" }
            }
        }
        if observed != nil { persistUsage(route, auth: auth) }
    }

    func observe(_ incoming: UpstreamQuotaSnapshot, source: SubscriptionObservation) {
        let route = source.route
        guard AppLifecycle.isActive, current(route, auth: source.auth), incoming.subjectId == route.subject,
              incoming.provenance.source == .officialHeaders, !incoming.pools.isEmpty,
              incoming.pools.allSatisfy({ $0.subjectId == route.subject }) else { return }
        // An observation never clears a throttle, changes an active request's
        // ticket, or retires an unreported window (e.g. a model-only week).
        merge(incoming, route: route, auth: source.auth, authoritative: false)
        persistUsage(route, auth: source.auth)
    }

    private func merge(_ incoming: UpstreamQuotaSnapshot, route: SubscriptionQuotaRoute,
                       auth: UInt, authoritative: Bool) {
        let old = snapshot(route)
        var pools = Dictionary((old?.pools ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var bindings = old?.bindings ?? []
        let newer = (old?.capturedAt ?? .distantPast) > incoming.capturedAt
        if newer && !authoritative && old?.provenance.source == .providerDashboardAPI { return }
        QuotaMerge.ingest(incoming, authoritative: authoritative && !newer, pools: &pools, bindings: &bindings)
        var value = newer ? (old ?? incoming) : incoming
        value.plan = value.plan ?? incoming.plan ?? old?.plan
        value.pools = pools.values.sorted { $0.id.rawValue < $1.id.rawValue }
        value.bindings = bindings
        let lastFull = old == nil ? nil : entries[route.id]?.lastFullRefresh
        entries[route.id] = Entry(route: route, auth: auth, snapshot: value,
                                  lastFullRefresh: authoritative ? max(lastFull ?? .distantPast, incoming.capturedAt) : lastFull)
    }

    func refresh(_ route: SubscriptionQuotaRoute, force: Bool = false, unattended: Bool = false) async {
        let id = route.id, auth = ProviderConfigStore.shared.authRevision
        guard !Task.isCancelled, AppLifecycle.isActive, current(route, auth: auth), tickets[id] == nil else { return }
        if scopes[id]?.route != route || scopes[id]?.auth != auth {
            scopes[id] = RefreshScope(route: route, auth: auth, record: nil)
            retry[id] = nil; errors[id] = nil
            if entries[id]?.route != route || entries[id]?.auth != auth { entries[id] = nil }
        }
        let ticket = UUID()
        tickets[id] = ticket
        busy.insert(id)
        defer {
            // Every exit, including cancellation, 429 and a failed parse, releases
            // this attempt only. A stale completion must never clear a newer one.
            if tickets[id] == ticket { tickets[id] = nil; busy.remove(id) }
        }
        await restoreUsage(route, auth: auth, ticket: ticket)
        guard AppLifecycle.isActive, !Task.isCancelled, tickets[id] == ticket, current(route, auth: auth) else { return }
        let now = Date()
        let cacheTTL: TimeInterval = route.vendor == .kimiCode ? 600 : 300
        var policy = QuotaRefreshPolicy()
        policy.normalInterval = cacheTTL
        let prior = scopes[id]?.record
        // Passive headers can cover just one window. They must not indefinitely
        // postpone full queries or bypass a server cooldown. Only the latter
        // and the user's own previous tap block a manual refresh.
        if force, let next = retry[id], next > now { return }
        guard QuotaRefreshGate.decide(prior, now: now, forced: force, policy: policy,
                                      attended: !unattended, subscriptionProbe: QuotaCapabilityRules.isSubscription(route.vendor)).isAllowed else { return }
        if !force, snapshot(route) != nil, let lastFull = entries[id]?.lastFullRefresh,
           now.timeIntervalSince(lastFull) >= 0,
           now.timeIntervalSince(lastFull) < (unattended ? policy.unattendedInterval : cacheTTL) { return }
        func publish(_ record: QuotaRefreshRecord) {
            scopes[id]?.record = record
            persistUsage(route, auth: auth)
            let until = max(record.serverCooldownUntil ?? .distantPast,
                            record.lastForcedAt?.addingTimeInterval(policy.forcedMinInterval) ?? .distantPast)
            retry[id] = until > Date() ? until : nil
        }
        func failed(_ kind: QuotaError.Kind, _ hint: String, status: Int? = nil, after: Date? = nil) {
            let at = Date()
            let error = QuotaError(kind: kind, detail: kind.rawValue, httpStatus: status, at: at, retryAfter: after)
            var next = QuotaRefreshGate.recordFailure(prior, error: error, now: at, forced: force, policy: policy)
            if QuotaCapabilityRules.failureDisablesEndpoint(kind, vendor: route.vendor) {
                let until = at.addingTimeInterval(policy.capabilityProbeInterval)
                next.nextAllowedAt = max(next.nextAllowedAt ?? .distantPast, until)
            }
            publish(next)
            errors[id] = hint
        }
        do {
            guard AppLifecycle.isActive, !Task.isCancelled, tickets[id] == ticket, current(route, auth: auth) else { return }
            let resolved = try await request(route)
            guard AppLifecycle.isActive, !Task.isCancelled, tickets[id] == ticket, current(route, auth: auth) else { return }
            if let known = scopes[id]?.owner, known != resolved.credentialFingerprint {
                entries[id] = nil; errors[id] = nil; retry[id] = nil; scopes[id] = nil
                return
            }
            scopes[id]?.owner = resolved.credentialFingerprint
            scopes[id]?.archive = SubscriptionQuotaArchive(route: route, owner: resolved.credentialFingerprint)
            let (data, response) = try await transport.data(for: resolved.request)
            guard AppLifecycle.isActive, !Task.isCancelled, tickets[id] == ticket, current(route, auth: auth) else { return }
            guard let http = response as? HTTPURLResponse, http.url == resolved.request.url else { throw URLError(.badServerResponse) }
            let retryAfter = QuotaHTTP.retryAfter(http.value(forHTTPHeaderField: "Retry-After"), now: Date())
            switch http.statusCode {
            case 200: break
            case 429:
                failed(.rateLimited, "请求过于频繁，请稍后再试", status: 429,
                       after: retryAfter ?? Date().addingTimeInterval(60))
                return
            case 401, 403:
                entries[id] = nil
                failed(http.statusCode == 401 ? .unauthorized : .forbidden,
                       "当前账户无权查询此订阅额度", status: http.statusCode, after: retryAfter)
                return
            case 404:
                failed(.notFound, "服务商未提供此额度接口", status: 404, after: retryAfter)
                return
            default:
                failed(.server, "服务商暂时无法更新额度", status: http.statusCode, after: retryAfter)
                return
            }
            guard data.count <= 1_048_576 else { throw URLError(.badServerResponse) }
            let receivedAt = Date()
            let parsed = await Task.detached(priority: .utility) { try? route.parse(data, at: receivedAt) }.value
            guard AppLifecycle.isActive, !Task.isCancelled, tickets[id] == ticket, current(route, auth: auth) else { return }
            guard let result = parsed else {
                failed(.unsupportedResponse, "服务商返回的额度格式暂不支持")
                return
            }
            let confirmed = try await request(route)
            guard AppLifecycle.isActive, !Task.isCancelled, tickets[id] == ticket, current(route, auth: auth),
                  confirmed.credentialFingerprint == resolved.credentialFingerprint,
                  result.subjectId == route.subject else { return }
            merge(result, route: route, auth: auth, authoritative: true)
            errors[id] = nil
            publish(QuotaRefreshGate.recordSuccess(prior, now: Date(), forced: force, policy: policy))
        } catch {
            guard AppLifecycle.isActive, !Task.isCancelled, tickets[id] == ticket, current(route, auth: auth) else { return }
            failed(.network, "本次未能更新，请检查登录状态或稍后重试")
        }
    }
}

enum SubscriptionDisplay {
    static func remaining(_ usage: QuotaUtilization?) -> String? {
        guard let usage else { return nil }
        let percent = NSDecimalNumber(decimal: usage.percent).doubleValue
        guard percent.isFinite, percent >= 0 else { return nil }
        let left = max(0, 100 - percent)
        if left > 0 && left < 1 { return "<1%" }
        return "\(Int(left.rounded(.down)))%"
    }

    static func date(_ reset: Date) -> String {
        DateFormatter.localizedString(from: reset, dateStyle: .short, timeStyle: .short)
    }

    static func lines(_ snapshot: UpstreamQuotaSnapshot, model: String?, now: Date) -> [(String, Bool)] {
        var result: [(String, Bool)] = []
        for pool in snapshot.pools where pool.subjectId == snapshot.subjectId && !pool.windows.isEmpty {
            let binding = snapshot.bindings.first { $0.poolKey == pool.id }
            let target: String
            var applies = false
            switch binding?.target {
            case .subject?: target = "账户共享"; applies = true
            case .model(let key)?:
                target = "模型专属 · " + String(key.prefix(60))
                applies = model.map { QuotaModelKey.normalize(key) == QuotaModelKey.normalize($0) } ?? true
            case .modelFamily(let pattern)?:
                target = "系列共享 · " + String(pattern.prefix(60))
                applies = model.map { QuotaModelKey.matches(pattern: pattern, key: QuotaModelKey.normalize($0)) } ?? true
            case .product?: target = "产品专属"; applies = model == nil
            case nil: continue
            }
            guard applies else { continue }
            for window in pool.windows {
                let freshness = QuotaFreshnessPolicy().freshness(of: window, now: now)
                if freshness == .expired { result.append(("\(target) · \(window.id) · 已过期", false)); continue }
                if pool.verdict == .rejected {
                    result.append(("\(target) · \(window.id) · 服务商已拒绝", true))
                    continue
                }
                let utilization = window.utilization(poolKind: pool.kind, unlimited: pool.unlimited)
                let reset = window.resetsAt.map { " · " + Self.date($0) + " 重置" } ?? ""
                let stale = freshness == .stale ? " · 旧值" : ""
                let value = Self.remaining(utilization)
                if let value {
                    let high = utilization.map { $0.percent >= QuotaThresholds().lowPercent } ?? false
                    result.append(("\(target) · \(window.id) · 余 \(value)\(reset)\(stale)", high))
                } else if pool.unlimited {
                    result.append(("\(target) · \(window.id) · 不限量\(reset)", false))
                } else { result.append(("\(target) · \(window.id) · 余量未知\(reset)\(stale)", false)) }
            }
        }
        return result
    }

    static func hint(_ snapshot: UpstreamQuotaSnapshot, model: String?, now: Date) -> (String, Bool)? {
        let pools = Dictionary(snapshot.pools.filter { $0.kind == .usageWindow }.map { ($0.id, $0) },
                               uniquingKeysWith: { a, b in a.observedAt >= b.observedAt ? a : b })
        let bindings = model == nil ? snapshot.bindings.filter { $0.target == .subject } : snapshot.bindings
        let view = QuotaModelResolver.view(instanceId: snapshot.subjectId.accountKey, modelId: model ?? "",
            subjectId: snapshot.subjectId, pools: pools, bindings: bindings, manualBindings: [], now: now)
        guard let deciding = view.deciding, let pool = pools[deciding.poolKey] else { return nil }
        let status = deciding.status
        let scope = deciding.isShared ? "共享" : "专属"
        let amount = status.status == .exhausted ? "已用尽" : Self.remaining(status.utilization).map { "余 " + $0 }
        guard let amount else { return nil }
        let reset = pool.windows.first { $0.id == status.decidingWindowId }?.resetsAt.map {
            " · " + Self.date($0) + " 重置"
        } ?? ""
        let stale = status.freshness == .stale ? " · 旧值" : ""
        let rejected = pool.verdict == .rejected ? " · 服务商拒绝" : ""
        return ("\(scope) \(amount)\(reset)\(stale)\(rejected)",
                status.status >= .low)
    }

}

@MainActor struct SubscriptionQuotaHint: View {
    let route: SubscriptionQuotaRoute
    let model: String?
    @ObservedObject private var store = SubscriptionQuotaStore.shared
    @ObservedObject private var lock = SessionLockStore.shared
    var body: some View {
        // Mount a watcher even while the conditional Text is empty. Group
        // alone has no child to receive .task on a cold cache.
        ZStack {
            Color.clear.frame(width: 0, height: 0)
            if !lock.appIsLocked, !lock.showPrivacyScreen, let snapshot = store.snapshot(route) {
                TimelineView(.periodic(from: .now, by: 30)) { tick in
                    if let hint = SubscriptionDisplay.hint(snapshot, model: model, now: tick.date) {
                        Text(verbatim: hint.0 + (store.errors[route.id] == nil ? "" : " · 未更新"))
                            .font(.caption2.monospacedDigit())
                            .foregroundColor(hint.1 ? .orange : .secondary).lineLimit(1)
                    }
                }
            }
        }
        .task(id: route) {
            await store.watch(route)
        }
        .onReceive(ProviderConfigStore.shared.$authRevision.dropFirst().receive(on: DispatchQueue.main)) { _ in
            guard !lock.appIsLocked, !lock.showPrivacyScreen else { return }
            Task { await store.refresh(route) }
        }
    }
}

@MainActor struct SubscriptionQuotaPanel: View {
    let route: SubscriptionQuotaRoute
    @ObservedObject private var store = SubscriptionQuotaStore.shared
    @ObservedObject private var lock = SessionLockStore.shared
    var body: some View {
        if lock.appIsLocked || lock.showPrivacyScreen {
            EmptyView()
        } else {
            if let snapshot = store.snapshot(route) {
                if let error = store.errors[route.id] {
                    Text(error + " · 下方为旧值").font(.caption).foregroundStyle(.secondary)
                }
                TimelineView(.periodic(from: .now, by: 30)) { tick in
                    let rows = SubscriptionDisplay.lines(snapshot, model: nil, now: tick.date)
                    if rows.isEmpty {
                        Text("服务商未返回订阅窗口余量").font(.caption).foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                            Text(verbatim: row.0).font(.caption.monospacedDigit())
                                .foregroundColor(row.1 ? .orange : .secondary).lineLimit(2)
                        }
                    }
                }
            } else if let error = store.errors[route.id] {
                Text(error).font(.caption).foregroundStyle(.secondary)
            } else { Text("尚无额度记录").font(.caption).foregroundStyle(.secondary) }
            HStack {
                if store.busy.contains(route.id) {
                    Text("正在查询…").foregroundStyle(.secondary)
                } else if let next = store.retry[route.id], next > Date() {
                    // Wake once when the same limiter used by refresh() expires.
                    TimelineView(.explicit([Date(), next])) { tick in
                        if tick.date < next {
                            HStack(spacing: 4) {
                                Text(next, style: .timer).monospacedDigit()
                                Text("后可刷新")
                            }.foregroundStyle(.secondary)
                        } else { refreshButton }
                    }
                } else { refreshButton }
            }
            .task(id: route) { await store.watch(route) }
            .onReceive(ProviderConfigStore.shared.$authRevision.dropFirst().receive(on: DispatchQueue.main)) { _ in
                guard !lock.appIsLocked, !lock.showPrivacyScreen else { return }
                Task { await store.refresh(route) }
            }
        }
    }

    private var refreshButton: some View {
        Button("刷新订阅额度") { Task { await store.refresh(route, force: true) } }
    }
}
