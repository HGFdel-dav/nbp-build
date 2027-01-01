import SwiftUI

// BEGIN QUOTA_DETAIL_SNAPSHOT_LOADER
/// One coalescing projection worker plus one user-owned query. Revision and
/// threshold events project memory off-main; they never start quota requests.
@MainActor final class ProviderQuotaDetailSnapshotLoader: ObservableObject {
    struct Snapshot {
        var rows: [ProviderQuotaService.KeyQuota] = []
        var enabled = false
        var usage: [String: String] = [:]

        // Only values consumed by this page drive invalidation. Receipt dates
        // still advance in latestSnapshot and are used when opening a key.
        private struct DisplayRow: Equatable {
            let id: String
            let title: String
            let badge: String
            let masked: String
            let isMain: Bool
            let unavailable: Bool
            let hasInfo: Bool
            let isBalance: Bool
            let text: String?
            let amount: Double?
            let highlighted: Bool
            let secondary: String?
            let failure: String?
            let rowFailure: String?
        }
        private var displayRows: [DisplayRow] {
            rows.map { row in
                DisplayRow(id: row.id, title: row.title, badge: row.badge,
                    masked: row.masked, isMain: row.isMain, unavailable: row.isUnavailable,
                    hasInfo: row.info != nil, isBalance: row.info?.kind == .balance,
                    text: row.info?.displayText, amount: row.info?.amountUSD,
                    highlighted: row.info?.highlighted == true,
                    secondary: row.info?.secondaryText, failure: row.info?.failureText,
                    rowFailure: row.failureNote)
            }
        }
        func hasSameDisplay(as other: Snapshot) -> Bool {
            enabled == other.enabled && usage == other.usage && displayRows == other.displayRows
        }
    }
    private struct Request {
        let instance: ProviderInstance
        let generation: UInt64
        let scope: UInt64
    }
    @Published private(set) var snapshot = Snapshot()
    private var latestSnapshot = Snapshot()
    private func publish(_ value: Snapshot) {
        latestSnapshot = value
        if !snapshot.hasSameDisplay(as: value) { snapshot = value }
    }
    func row(for id: String) -> ProviderQuotaService.KeyQuota? {
        latestSnapshot.rows.first { $0.id == id }
    }
    @Published private(set) var refreshing = false
    @Published private(set) var message: String?
    private var instanceId: String?
    private var generation: UInt64 = 0
    private var scope: UInt64 = 0
    private var manualVersion: UInt64 = 0
    private var pending: Request?
    private var projectionTask: Task<Void, Never>?
    private var manualTask: Task<Void, Never>?

    func isShowing(_ id: String) -> Bool { instanceId == id }
    func cancel() {
        generation &+= 1; scope &+= 1; manualVersion &+= 1
        instanceId = nil; pending = nil
        projectionTask?.cancel(); manualTask?.cancel()
        refreshing = false; message = nil; publish(Snapshot())
        // Do not nil projectionTask before its detached read has returned.
        // A new appearance can replace pending, never spawn unlimited readers.
    }
    func reload(for instance: ProviderInstance) {
        cancel()
        instanceId = instance.id
        project(for: instance)
    }
    func project(for instance: ProviderInstance) {
        guard instanceId == instance.id else { return }
        generation &+= 1
        pending = Request(instance: instance, generation: generation, scope: scope)
        startProjection()
    }
    private func accepts(_ request: Request) -> Bool {
        instanceId == request.instance.id && scope == request.scope && generation == request.generation
    }
    private func startProjection() {
        guard projectionTask == nil, pending != nil else { return }
        projectionTask = Task {
            while !Task.isCancelled, let request = pending {
                pending = nil
                let value = await Self.buildSnapshot(for: request.instance)
                if !Task.isCancelled, accepts(request) { publish(value) }
            }
            projectionTask = nil
            // Cancellation/reload may have installed the latest pending request.
            startProjection()
        }
    }
    private func acceptsManual(_ instance: ProviderInstance, scope wantedScope: UInt64, version: UInt64) -> Bool {
        instanceId == instance.id && scope == wantedScope && manualVersion == version && !Task.isCancelled
    }
    func refresh(for instance: ProviderInstance, multi: Bool? = nil) {
        guard instanceId == instance.id, !refreshing, manualTask == nil else { return }
        manualVersion &+= 1
        let version = manualVersion, wantedScope = scope
        generation &+= 1; pending = nil // invalidate every older reload result
        refreshing = true; message = nil
        manualTask = Task {
            defer { manualTask = nil }
            let useMulti: Bool
            if let multi { useMulti = multi }
            else { useMulti = await ProviderMultiKeyManager.shared.isActiveAsync(for: instance.id) }
            guard acceptsManual(instance, scope: wantedScope, version: version) else { return }
            await Self.query(for: instance, multi: useMulti)
            guard acceptsManual(instance, scope: wantedScope, version: version) else { return }
            // Our own post-commit display notification may arrive while the
            // detached projection is reading. Keep the identity fence, but
            // recapture a bounded latest display instead of losing a successful
            // manual query's result. This never repeats the network query.
            var published = false
            for _ in 0..<3 {
                generation &+= 1; pending = nil
                let request = Request(instance: instance, generation: generation, scope: scope)
                let value = await Self.buildSnapshot(for: instance)
                guard acceptsManual(instance, scope: wantedScope, version: version) else { return }
                if accepts(request) {
                    publish(value)
                    message = Self.resultMessage(value.rows, multi: useMulti)
                    published = true
                    break
                }
            }
            if !published {
                // A continuing update storm gets one replaceable projection,
                // not an unbounded recapture loop or a stale manual snapshot.
                project(for: instance)
                message = AppLocalized("查询完成，正在更新显示")
            }
            refreshing = false
        }
    }
    nonisolated private static func buildSnapshot(for instance: ProviderInstance) async -> Snapshot {
        let worker = Task.detached(priority: .userInitiated) {
            let rows = ProviderQuotaService.shared.quotaRows(for: instance)
            let enabled = ProviderMultiKeyManager.shared.isEnabled(for: instance.id)
            let keys = ProviderMultiKeyManager.shared.keys(for: instance.id)
            var usage = ["main": AppLocalized("主凭据 · 轮询兜底")]
            for key in keys {
                var parts = ["成功 \(key.successCount) 次"]
                if let used = key.lastUsed { parts.append(Self.relativeUsage(used)) }
                usage[key.id] = parts.joined(separator: " · ")
            }
            return Snapshot(rows: rows, enabled: enabled, usage: usage)
        }
        return await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
    }
    nonisolated private static func query(for instance: ProviderInstance, multi: Bool) async {
        let worker = Task.detached(priority: .userInitiated) {
            guard !Task.isCancelled else { return }
            if multi { await ProviderQuotaService.shared.refreshAllKeys(for: instance) }
            else { await ProviderQuotaService.shared.refreshQuota(for: instance) }
        }
        await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
    }
    private static func resultMessage(_ rows: [ProviderQuotaService.KeyQuota], multi: Bool) -> String {
        if multi {
            let balances = rows.filter { $0.info?.kind == .balance }.count
            let used = rows.filter { $0.info?.kind == .used }.count
            let failed = rows.filter { $0.info == nil }.count
            var parts: [String] = []
            if balances > 0 { parts.append(String(format: AppLocalized("%lld 把有余额"), Int64(balances))) }
            if used > 0 { parts.append(String(format: AppLocalized("%lld 把只有用量"), Int64(used))) }
            if failed > 0 { parts.append(String(format: AppLocalized("%lld 把查询失败"), Int64(failed))) }
            let summary = parts.isEmpty ? AppLocalized("没有可查询的 Key") : parts.joined(separator: "，")
            return rows.compactMap { $0.failureNote }.first.map { "\(summary)：\($0)" } ?? summary
        }
        let row = rows.first { $0.isMain }
        if row?.info?.kind == .balance { return AppLocalized("已更新余额") }
        if row?.info?.kind == .used {
            return row?.failureNote.map { "\(AppLocalized("只查到用量"))：\($0)" }
                ?? AppLocalized("只查到用量，没有返回剩余余额")
        }
        return row?.failureNote.map { "\(AppLocalized("查询失败"))：\($0)" }
            ?? AppLocalized("查询失败，站点可能不支持余额查询")
    }
    nonisolated private static func relativeUsage(_ date: Date) -> String {
        let s = Date().timeIntervalSince(date)
        if s < 60 { return "刚刚用过" }
        if s < 3600 { return "\(Int(s / 60)) 分钟前" }
        if s < 86400 { return "\(Int(s / 3600)) 小时前" }
        return "\(Int(s / 86400)) 天前"
    }
}
// END QUOTA_DETAIL_SNAPSHOT_LOADER

// BEGIN PROVIDER_DETAIL_DISPLAY_LOADER
/// Rank scalar copies on a worker, reusing ModelReleaseIndex's existing order.
/// ModelEntry stays on MainActor; only indices and display text cross back.
@MainActor final class ProviderDetailDisplayLoader: ObservableObject {
    struct Snapshot: Equatable {
        var entries: [ModelEntry] = []
        var rateText = ""
        var siteRate: Double?
        var ready = false
    }
    private struct SortItem: Sendable {
        let offset: Int
        let id: String
        let name: String
        let context: Int?
    }
    private struct Work: Sendable {
        let instanceID: String
        let items: [SortItem]
    }
    private struct Value: Sendable {
        let order: [Int]
        let rateText: String
        let siteRate: Double?
    }
    private struct Request {
        let instance: ProviderInstance
        let entries: [ModelEntry]
        let pricingRevision: Int
        let generation: UInt64
    }
    @Published private(set) var snapshot = Snapshot()
    private var configured: Request?
    private var pending: Request?
    private var task: Task<Void, Never>?
    private var generation: UInt64 = 0

    func cancel() {
        generation &+= 1; configured = nil; pending = nil
        task?.cancel()
        if snapshot != Snapshot() { snapshot = Snapshot() }
        // Keep the physical slot until its worker has returned.
    }
    func project(for instance: ProviderInstance, entries: [ModelEntry], pricingRevision: Int, force: Bool = false) {
        if !force, let old = configured, old.instance == instance,
           old.entries == entries, old.pricingRevision == pricingRevision { return }
        if configured?.instance.id != instance.id { cancel() }
        generation &+= 1
        let request = Request(instance: instance, entries: entries,
                              pricingRevision: pricingRevision, generation: generation)
        configured = request; pending = request
        start()
    }
    private func start() {
        guard task == nil, let request = pending else { return }
        pending = nil
        let work = Work(instanceID: request.instance.id, items: request.entries.enumerated().map {
            SortItem(offset: $0.offset, id: $0.element.baseModel.id,
                     name: $0.element.baseModel.displayName, context: $0.element.baseModel.contextWindow)
        })
        task = Task { [weak self] in
            let value = await Self.build(work)
            guard let self else { return }
            self.task = nil
            if !Task.isCancelled, self.generation == request.generation,
               self.configured?.instance == request.instance,
               ProviderConfigStore.shared.instance(for: request.instance.id) == request.instance,
               ProviderConfigStore.shared.config.modelEntries.filter({ $0.providerInstanceId == request.instance.id }) == request.entries,
               ProviderPricingService.shared.displayRevision(for: request.instance.id) == request.pricingRevision {
                let result = Snapshot(entries: value.order.map { request.entries[$0] },
                                      rateText: value.rateText, siteRate: value.siteRate, ready: true)
                if self.snapshot != result { self.snapshot = result }
            }
            self.start()
        }
    }
    nonisolated private static func build(_ work: Work) async -> Value {
        let worker = Task.detached(priority: .userInitiated) {
            let pricing = ProviderPricingService.shared
            let manual = pricing.rateOverride(instanceId: work.instanceID)
            let site = pricing.pricing(for: work.instanceID)?.exchangeRate
            let text = manual.map { String(format: "%.2f · 手动", $0) }
                ?? site.map { String(format: "%.2f · 站点", $0) }
                ?? String(format: "%.2f · 默认", TurnCost.usdToCny)
            // Same decorate/sort/undecorate rule as sortedByReleaseRank,
            // without touching ProviderConfigStore or UI from this worker.
            let order: [Int]
            if work.items.count < 2 { order = work.items.map(\.offset) }
            else {
                let index = ModelsDevAPI.releaseIndex()
                order = work.items.map { item in
                    (item: item, rank: ModelReleaseIndex.rank(modelId: item.id,
                        displayName: item.name, contextWindow: item.context, index: index))
                }.sorted { a, b in
                    if a.rank < b.rank { return true }
                    if b.rank < a.rank { return false }
                    return a.item.id < b.item.id
                }.map { $0.item.offset }
            }
            return Value(order: order, rateText: text, siteRate: site)
        }
        return await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
    }
    nonisolated static func hasCachedPricing(for id: String) async -> Bool {
        let worker = Task.detached(priority: .utility) {
            ProviderPricingService.shared.summary(for: id) != nil
        }
        return await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
    }
}
// END PROVIDER_DETAIL_DISPLAY_LOADER

// BEGIN INLINE_CHAT_FORMAT_SELECTION
/// UI-only expansion and a single-use selection ticket. It never reads keys,
/// performs I/O or changes the global store; only an explicit new choice returns
/// an updated copy of the CURRENT instance supplied at commit time.
struct ProviderChatFormatSelection {
    private(set) var expandedInstanceID: String?

    static func supports(_ instance: ProviderInstance) -> Bool {
        (instance.providerType == .openAI || instance.providerType == .openAIResponses)
            && instance.credentialType == .apiKey
    }

    static func mode(for instance: ProviderInstance) -> ProviderChatAPIMode {
        instance.chatAPIFormatMode
            ?? (instance.providerType == .openAIResponses ? .responses : .chatCompletions)
    }

    mutating func toggle(for instance: ProviderInstance) {
        guard Self.supports(instance) else { cancel(); return }
        expandedInstanceID = expandedInstanceID == instance.id ? nil : instance.id
    }

    mutating func cancel() {
        expandedInstanceID = nil
    }

    mutating func takeSelection(_ mode: ProviderChatAPIMode, instanceID: String,
                               current: ProviderInstance?) -> ProviderInstance? {
        guard expandedInstanceID == instanceID else { return nil }
        // Consume before any publication; a repeated tap cannot save twice.
        expandedInstanceID = nil
        guard var updated = current, updated.id == instanceID,
              Self.supports(updated), Self.mode(for: updated) != mode else { return nil }
        // Preserve all unrelated, possibly concurrently edited settings.
        updated.chatAPIFormatMode = mode
        updated.providerType = mode == .responses ? .openAIResponses : .openAI
        return updated
    }
}
// END INLINE_CHAT_FORMAT_SELECTION

/// Detail view for a single ProviderInstance.
/// Allows editing label, managing credential, viewing/hiding models, and deleting.
struct ProviderInstanceDetailView: View {
    let instanceId: String
    @ObservedObject private var store = ProviderConfigStore.shared
    /// Display notifications are scoped to this instance. A balance update
    /// elsewhere must not invalidate the whole detail view.
    private let quotaService = ProviderQuotaService.shared
    @Environment(\.dismiss) private var dismiss

    @State private var formatEvidence = ProviderFormatEvidence()
    @State private var detectedChatFormat = "自动"
    @State private var chatFormatSelection = ProviderChatFormatSelection()
    private func chatFormatUpdates() -> AsyncStream<Void> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let observer = NotificationCenter.default.addObserver(forName: ProviderChatAPIHistory.didChange,
                object: nil, queue: .main) { _ in continuation.yield(()) }
            continuation.onTermination = { _ in NotificationCenter.default.removeObserver(observer) }
            continuation.yield(())
        }
    }
    @State private var editingLabel = ""
    @State private var showKimiLogin = false
    /// [T-copilot-provider] Same device-code shape as Kimi's.
    @State private var showCopilotLogin = false
    @State private var showSubscriptionLogin = false
    /// [T-subscription-multi-account] Slot-based sign-in. A nil request means
    /// "add a new account"; an existing slot means "sign that account in
    /// again". The legacy single-account flow above is kept for providers that
    /// are not domestic subscriptions.
    @State private var accountLoginRequest: SubscriptionAccountLoginRequest?
    @State private var pendingAccountRemoval: String?
    @State private var keyInputText = ""
    @State private var isFetchingModels = false
    /// [T-thinking-rules-ui-fix] Owned HERE, not inside ThinkingRulesSection: a .sheet on a
    /// Section inside a Form has no stable host and dismissed the whole settings stack.
    @State private var thinkingEditorRequest: ThinkingRuleEditorRequest?
    @State private var fetchError: String?
    @State private var fetchWarnings: [String] = []
    @State private var fetchSource: String?
    /// [T-model-refresh-summary] "Found N / added X / removed Y" for the last
    /// successful refresh, measured against the list that was on screen.
    @State private var fetchSummary: String?
    @State private var showDeleteConfirm = false
    @State private var showExportShare = false
    @State private var showAddCustomModel = false
    @State private var oauthRefreshTrigger = false
    @State private var editingCustomBaseURL = ""
    @State private var editingCustomUserAgent = ""
    @State private var showManualTokenInput = false
    @State private var manualTokenInputText = ""
    @State private var editingModelEntry: ModelEntry?
    @State private var pendingDeleteModelEntry: ModelEntry?
    @State private var showKeyRevealed = false
    // [T-quota-newapi-balance] Balance credentials (access token / site login).
    @State private var showQuotaLogin = false
    // [T-multikey] Key ring state shown in the credential area.
    @State private var multiKeyEnabled = false
    @State private var multiKeyCount = 0
    @StateObject private var quotaDetail = ProviderQuotaDetailSnapshotLoader()
    @State private var quotaVisible = false
    private var quotaRefreshing: Bool { quotaDetail.refreshing }
    private var quotaMessage: String? { quotaDetail.message }
    /// Cached projection only: no Keychain/ring/storage reads during body.
    private var quotaRowsSnapshot: [ProviderQuotaService.KeyQuota] { quotaDetail.snapshot.rows }
    private var keyUsageById: [String: String] { quotaDetail.snapshot.usage }
    private let pricingService = ProviderPricingService.shared
    @StateObject private var detailDisplay = ProviderDetailDisplayLoader()
    @AppStorage(TurnCost.rateKey) private var displayDefaultRate: Double = 7.3
    @State private var showRateOverride = false
    /// [T-quota-perkey-token] Which key's access token is being edited. Each
    /// key can belong to a DIFFERENT site account (the reported case: one
    /// registered through GitHub, one through linux.do), and
    /// `/api/user/self` answers per ACCOUNT, so a single instance-wide token
    /// can only ever be right for one of them.
    @State private var quotaTokenTarget: ProviderQuotaService.KeyQuota?
    /// [T-quota-threshold] Shared across providers; persisted in UserDefaults.
    @AppStorage(ProviderQuotaService.lowThresholdDefaultsKey) private var quotaLowThreshold: Double = 3

    private func pricingRateText(_ instance: ProviderInstance) -> String {
        detailDisplay.snapshot.rateText.isEmpty ? "读取中…" : detailDisplay.snapshot.rateText
    }

    private func projectDetailDisplay(_ instance: ProviderInstance, force: Bool = false) {
        guard quotaVisible else { return }
        // Capture value types once per data change. Never rank/sort in body.
        let entries = store.config.modelEntries.filter { $0.providerInstanceId == instance.id }
        detailDisplay.project(for: instance, entries: entries,
            pricingRevision: pricingService.displayRevision(for: instance.id), force: force)
    }

    private var instance: ProviderInstance? {
        store.instance(for: instanceId)
    }

    var body: some View {
        Group {
            if let instance = instance {
                instanceContent(instance)
                    .modifier(FormatEvidenceLoader(instance: instance, value: $formatEvidence))
                    .onAppear {
                        // [T-multikey] Re-read the persisted ring state whenever
                        // this screen appears. The old sync lived inside a
                        // TextField and could be skipped or re-seed stale state.
                        // `isEnabled` is a UserDefaults read; the ring itself is
                        // loaded by `reloadQuotaRows` off the main thread.
                        quotaVisible = true
                        reloadQuotaRows(instance)
                        refreshSubscriptionQuota(instance)
                        projectDetailDisplay(instance)
                    }
                    .onReceive(NotificationCenter.default.publisher(for: ProviderMultiKeyManager.didChange)) { note in
                        guard quotaVisible, note.object == nil || note.object as? String == instance.id else { return }
                        reloadQuotaRows(instance)
                    }
                    .onReceive(NotificationCenter.default.publisher(for: ProviderQuotaService.displayDidChange)
                        .receive(on: DispatchQueue.main)) { note in
                        guard quotaVisible, note.object == nil || note.object as? String == instance.id else { return }
                        quotaDetail.project(for: instance)
                    }
                    .onChange(of: quotaLowThreshold) { _ in
                        if quotaVisible { quotaDetail.project(for: instance) }
                    }
                    .onChange(of: instance) { current in
                        if !ProviderChatFormatSelection.supports(current) {
                            closeChatFormatOptions(reason: "scope_changed")
                        }
                        if quotaVisible {
                            reloadQuotaRows(current)
                            refreshSubscriptionQuota(current)
                            projectDetailDisplay(current)
                        }
                    }
                    .onChange(of: store.modelSnapshotRevision) { _ in
                        projectDetailDisplay(instance)
                    }
                    .onChange(of: displayDefaultRate) { _ in
                        projectDetailDisplay(instance, force: true)
                    }
                    .onReceive(NotificationCenter.default.publisher(for: ProviderPricingService.displayDidChange)
                        .receive(on: DispatchQueue.main)) { note in
                        guard note.object == nil || note.object as? String == instance.id else { return }
                        projectDetailDisplay(instance)
                    }
                    .onChange(of: store.authRevision) { _ in
                        if quotaVisible {
                            reloadQuotaRows(instance)
                            refreshSubscriptionQuota(instance)
                        }
                    }
                    .onReceive(quotaDetail.$snapshot) { value in
                        multiKeyEnabled = value.enabled
                        multiKeyCount = value.rows.filter { !$0.isMain }.count
                    }
                    // [T-turn-cost-site-pricing] One background read per
                    // provider, only when this page is opened. It never runs
                    // in the chat path, so a slow/unreachable site cannot
                    // delay sending a message.
                    .task(id: instance.id) {
                        let cached = await ProviderDetailDisplayLoader.hasCachedPricing(for: instance.id)
                        guard !Task.isCancelled, !cached,
                              store.instance(for: instance.id) == instance else { return }
                        _ = try? await pricingService.refresh(for: instance)
                    }
            } else {
                Text("Instance not found")
                    .foregroundStyle(.secondary)
            }
        }
        .onDisappear {
            closeChatFormatOptions(reason: "disappear")
            quotaVisible = false
            quotaDetail.cancel()
            detailDisplay.cancel()
        }
        .onChange(of: instanceId) { _ in
            closeChatFormatOptions(reason: "instance_changed")
            quotaDetail.cancel()
            detailDisplay.cancel()
            if quotaVisible, let current = instance {
                reloadQuotaRows(current)
                projectDetailDisplay(current)
            }
        }
        .onChange(of: instance?.id) { id in
            if id == nil {
                closeChatFormatOptions(reason: "instance_removed")
                quotaDetail.cancel()
                detailDisplay.cancel()
            }
        }
        .navigationTitle(instance?.label ?? "Provider")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showExportShare = true
                } label: {
                    Image(systemName: "square.and.arrow.up")
                }
            }
        }
        .sheet(item: $thinkingEditorRequest) { req in
            ThinkingRuleEditorView(
                instanceId: instanceId,
                existing: req.rule,
                createsNew: req.isNew,
                onSave: { rule in
                    Task {
                        let existing = await ProviderConfigStore.shared.thinkingRules(for: instanceId)
                        let order = existing.firstIndex(where: { $0.id == rule.id }) ?? existing.count
                        await ProviderConfigStore.shared.saveThinkingRule(rule, instanceId: instanceId, sortOrder: order)
                    }
                }
            )
        }
        .sheet(isPresented: $showAddCustomModel) {
            if let instance = instance {
                AddCustomModelSheet(instanceId: instance.id)
            }
        }
        .sheet(item: $editingModelEntry) { entry in
            ModelEntryDetailSheet(entry: entry)
        }
        .sheet(isPresented: $showCopilotLogin) {
            if let instance = instance {
                // [T-copilot-provider] Device-code sheet, same post-sign-in
                // model reconcile as Kimi — the catalog is empty until the
                // server has been asked, so this refresh is what populates it.
                if #available(iOS 16.0, *) { CopilotDeviceLoginSheet(instanceId: instance.id) { success in
                    oauthRefreshTrigger.toggle()
                    if success, instance.providerType.oauthSupportsModelDiscovery {
                        Task { await store.refreshModels(for: instance) }
                    }
                } }
            }
        }
        .sheet(isPresented: $showKimiLogin) {
            if let instance = instance {
                if #available(iOS 16.0, *) { KimiDeviceLoginSheet(instanceId: instance.id) { success in
                    oauthRefreshTrigger.toggle()
                    // [T-provider-oauth-model-discovery] Kimi Code signs in
                    // through a device-code sheet rather than `oauthLogin`, so
                    // it needs the same post-sign-in reconcile — otherwise this
                    // one provider keeps the stale-catalog behaviour GH#265 is
                    // about. Gated on `success`: a cancelled or timed-out
                    // device flow leaves no usable token to fetch with.
                    if success, instance.providerType.oauthSupportsModelDiscovery {
                        Task { await store.refreshModels(for: instance) }
                    }
                } }
            }
        }
        // The subscription sheet supports iOS 15.5 and is the only login owner.
        .sheet(isPresented: $showSubscriptionLogin, onDismiss: {
            SubscriptionOAuthManager.shared.cancelLogin(instanceId: instanceId)
        }) {
            if let instance = instance, instance.providerType.isDomesticSubscription {
                SubscriptionLoginSheet(instanceId: instance.id, providerType: instance.providerType) { success in
                    guard success, store.instance(for: instance.id)?.providerType == instance.providerType,
                          SubscriptionOAuthManager.shared.isAuthenticated(instanceId: instance.id, type: instance.providerType) else { return }
                    oauthRefreshTrigger.toggle()
                    Task { await store.refreshModels(for: instance) }
                }
            }
        }
        // [T-subscription-multi-account] Slot-scoped sign-in for adding a second
        // account or repairing one expired account. The legacy sheet above stays
        // for the implicit first slot of an older instance.
        .sheet(item: $accountLoginRequest) { request in
            if let instance = instance, instance.providerType.isDomesticSubscription {
                SubscriptionLoginSheet(instanceId: request.slot, providerType: instance.providerType) { success in
                    accountLoginRequest = nil
                    guard success, let current = store.instance(for: instanceId),
                          current.providerType == instance.providerType else { return }
                    registerAccount(slot: request.slot, instance: current)
                }
            }
        }
        .alert("移除这个账号？", isPresented: Binding(
            get: { pendingAccountRemoval != nil },
            set: { if !$0 { pendingAccountRemoval = nil } }
        ), presenting: pendingAccountRemoval) { slot in
            Button("移除", role: .destructive) {
                store.removeSubscriptionAccount(instanceId: instanceId, slot: slot)
                pendingAccountRemoval = nil
                oauthRefreshTrigger.toggle()
            }
            Button("取消", role: .cancel) { pendingAccountRemoval = nil }
        } message: { _ in
            Text("会删除这个账号保存在本机的登录凭据；服务商那边的数据不受影响。")
        }
        .sheet(isPresented: $showQuotaLogin) {
            if let instance = instance {
                ProviderQuotaLoginView(instance: instance) {
                    guard quotaVisible, quotaDetail.isShowing(instance.id),
                          let current = store.instance(for: instance.id) else { return }
                    reloadQuotaRows(current)
                    quotaDetail.refresh(for: current)
                }
            }
        }
        .sheet(isPresented: $showRateOverride) {
            if let instance = instance {
                RateOverrideSheet(instanceId: instance.id,
                                  siteRate: detailDisplay.snapshot.siteRate)
            }
        }
        .sheet(item: $quotaTokenTarget) { row in
            KeyQuotaTokenSheet(instanceId: instanceId, row: row) {
                quotaTokenTarget = nil
            }
        }
        .sheet(isPresented: $showManualTokenInput) {
            NavigationStack {
                Form {
                    Section {
                        SecureField("Bearer token", text: $manualTokenInputText)
                            .font(.system(.body, design: .monospaced))
                            // [T-provider-label-keyboard issue #364] Opt this
                            // field OUT of AutoFill's password association, the
                            // same declaration AddProviderView has carried since
                            // 3825397ca. An undeclared SecureField is
                            // `secure=YES, textContentType=nil` — a password field
                            // with no marker — which leaves the strong-password /
                            // keychain heuristic free to run and to claim the
                            // nearest preceding text field as its username.
                            // `.oneTimeCode` is the reliable "credential, but not
                            // a saveable account password" marker: it suppresses
                            // the strong-password flow while SecureField keeps
                            // masking.
                            .textContentType(.oneTimeCode)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    } footer: {
                        Text("Paste the bearer token. Whitespace and newlines will be stripped automatically.")
                    }
                }
                .navigationTitle("Manual Bearer Token")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") {
                            showManualTokenInput = false
                            manualTokenInputText = ""
                        }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") {
                            let cleaned = manualTokenInputText.components(separatedBy: .whitespacesAndNewlines).joined()
                            ProviderKeychainHelper.saveOAuthString(cleaned, instanceId: instanceId, account: "manual-oauth-token")
                            manualTokenInputText = ""
                            showManualTokenInput = false
                            oauthRefreshTrigger.toggle()
                        }
                        .disabled(manualTokenInputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }
        .alert("Delete Provider", isPresented: $showDeleteConfirm) {
            Button("Delete", role: .destructive) {
                store.removeInstance(instanceId)
                dismiss()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This will remove the provider and all its model entries. API keys will be deleted from the Keychain.")
        }
        .alert(
            AppLocalized("Delete Model"),
            isPresented: Binding(
                get: { pendingDeleteModelEntry != nil },
                set: { if !$0 { pendingDeleteModelEntry = nil } }
            ),
            presenting: pendingDeleteModelEntry
        ) { entry in
            Button("Delete", role: .destructive) {
                store.removeEntry(entry.id)
                pendingDeleteModelEntry = nil
            }
            Button("Cancel", role: .cancel) {
                pendingDeleteModelEntry = nil
            }
        } message: { entry in
            Text("Are you sure you want to delete \"\(entry.model.displayName)\"? This action cannot be undone.")
        }
    }

    @ViewBuilder
    private func instanceContent(_ instance: ProviderInstance) -> some View {
        List {
            // MARK: Label
            Section("Label") {
                TextField("Label", text: $editingLabel)
                    // [T-provider-label-keyboard] Same reason as the Add flow: this
                    // screen also hosts `.numberPad` fields (Context Window, Max
                    // Output Tokens), and an undeclared keyboardType can inherit
                    // the numeric type from whichever field was focused last.
                    .keyboardType(.default)
                    // [T-provider-label-keyboard issue #364] `.nickname`, not
                    // `.none`. `.textContentType(.none)` compiles to nil — byte
                    // identical to declaring nothing — so it only withholds an
                    // explicit type and leaves the heuristic free to guess. A
                    // POSITIVE non-credential marker tells AutoFill what the field
                    // actually is. Never `.username`: that is precisely the pairing
                    // AutoFill looks for beside a password field.
                    //
                    // This is the belt to the credential field's braces, not a
                    // replacement for it — the earlier attempt proved the
                    // Label-side declaration alone does not break the pairing.
                    .textContentType(.nickname)
                    .textInputAutocapitalization(.words)
                    .onAppear { editingLabel = instance.label }
                    .onSubmit { saveLabel(instance) }
                    .onChange(of: editingLabel) { _ in saveLabel(instance) }
            }

            // MARK: Credential
            if instance.providerType.isDomesticSubscription {
                SubscriptionAccountsSection(
                    instance: instance,
                    onAdd: { beginAccountLogin(nil) },
                    onReauthenticate: { beginAccountLogin($0) },
                    onRemove: { slot in pendingAccountRemoval = slot })
            } else {
                Section {
                    credentialSection(instance)
                } header: {
                    Text("Credential")
                } footer: {
                    Text(instance.credentialType == .apiKey
                         ? "API key is stored securely in the iOS Keychain."
                         : "OAuth tokens are stored per-instance in the iOS Keychain.")
                }
            }

            // MARK: Multi-key [T-multikey]
            // Only API-key instances: an OAuth provider has one token, there
            // is nothing to rotate.
            if instance.credentialType == .apiKey {
                Section {
                    Toggle(isOn: Binding(
                        get: { multiKeyEnabled },
                        set: { on in
                            // Write through immediately. The old @State + onChange
                            // pair could be re-seeded by a neighbouring .onAppear
                            // before the write was observed, making the switch
                            // look like it reverted after leaving the page.
                            multiKeyEnabled = on
                            ProviderMultiKeyManager.shared.setEnabled(on, for: instance.id)
                            // Count comes from the snapshot; reading the ring
                            // here would put a Keychain call on the tap's main
                            // thread. `reloadQuotaRows` refreshes it on appear.
                            multiKeyCount = quotaRowsSnapshot.filter { !$0.isMain }.count
                        }
                    )) {
                        Text("多 Key 模式")
                    }
                    if multiKeyEnabled {
                        // iOS 15 没有 NavigationLink { } label: { } 这个写法（16 才有），
                        // 这里必须用 destination:label: 的旧签名。
                        NavigationLink(destination: MultiKeyManagerView(instance: instance)) {
                            HStack {
                                Text("多 Key 管理")
                                Spacer()
                                Text("\(multiKeyCount) 个")
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                } header: {
                    Text("多 Key")
                } footer: {
                    Text("开启后，请求会在这几个 Key 之间轮换。某个 Key 报错会自动跳过，不再卡住对话。")
                }
            }

            // MARK: Balance [T-quota-newapi-balance]
            // Only OpenAI-compatible / Responses instances: these are the ones
            // whose relays speak New API's management API.
            if let route = ProviderQuotaService.vendorRoute(instance), route.isEmpty {
                Section("余额") { Text("该服务商没有公开的余额查询接口，请到服务商控制台查看。") }
            } else if instance.credentialType == .apiKey, ProviderQuotaService.vendorRoute(instance) != nil {
                Section {
                    quotaSection(instance, vendor: true)
                } header: {
                    Text("原厂余额")
                } footer: {
                    Text("不同币种、账户余额和密钥预算分别显示，不相加。可用额度以服务商为准。")
                }
            } else if instance.credentialType == .apiKey
                && (instance.providerType == .openAI || instance.providerType == .openAIResponses) {
                Section {
                    quotaSection(instance)
                } header: {
                    Text("余额")
                } footer: {
                    // [T-quota-perkey-token] The wording follows the mode: with a
                    // ring the token lives on each key's row, so pointing at "填访问
                    // 令牌" here would send the user to a field that no longer exists.
                    if multiKeyEnabled {
                        Text("每把 Key 点进去单独填访问令牌和用户 ID；不同账号各填各的。")
                    } else {
                        Text("点上面的 Key 行填访问令牌和用户 ID；只有这一处。读不到真实余额时显示用量。")
                    }
                }
            }

            if let route = SubscriptionQuotaRoute(instance) {
                Section {
                    SubscriptionQuotaPanel(route: route)
                } header: {
                    Text("订阅与共享额度")
                } footer: {
                    Text("此额度按当前登录账户读取，不使用多 Key 轮换凭据；窗口重置后旧数值会过期。")
                }
            }

            // [T-subscription-multi-account] Credit and check-in moved into the
            // account list above: one card per account, not one per provider.

            // Fixed subscription hosts / UA cannot be edited or redirected.
            if instance.providerType.isDomesticSubscription {
                Section {
                    Text(instance.providerType.pickerSubtitle)
                    Text("仅支持国内账号 OAuth 与文字对话；不支持手动令牌、自定义地址、Azure、OpenCode、语音或图片生成。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } else {
                // MARK: Custom Base URL
                customBaseURLSection(instance)
            }

            // [T-mimo-shadow-voice] These LLM-config fields are gated by their own
            // providerType/capability checks (supportsCustomUserAgent, API-format
            // = OpenAI, supportsAzureMode, supportsImageEndpointSetting), so they
            // already show only where relevant. The old `!isVoiceOnlyProvider`
            // wrapper is removed: an instance is no longer classified voice-only,
            // and a mixed vendor (MiMo) is a normal OpenAI-compat provider that
            // should expose these settings.

            // MARK: Custom User-Agent (custom-base OpenAI/Anthropic-compat only)
            if instance.supportsCustomUserAgent {
                customUserAgentSection(instance)
            }

            // MARK: API Format (OpenAI only)
            if (instance.providerType == .openAI || instance.providerType == .openAIResponses)
                && instance.credentialType == .apiKey {
                chatFormatSection(instance)
            }

            // MARK: Codex Client Mask [T-codex-client-mask]
            // Only Responses-API instances can carry it: the mask exists to get
            // past relays that admit only the Codex CLI, and those speak
            // /v1/responses. Chat Completions instances have no such path.
            if instance.providerType == .openAIResponses {
                codexClientMaskSection(instance)
            }

            // MARK: Claude Code Client Mask (Anthropic API key only)
            if instance.providerType == .anthropic && instance.credentialType == .apiKey {
                claudeCodeClientMaskSection(instance)
            }

            // MARK: Azure OpenAI [T-ios-azure-openai]
            if instance.supportsAzureMode {
                azureModeSection(instance)
            }

            // MARK: Image Generation Endpoint (OpenAI-compatible providers)
            // Lets the user override the auto-probe choice between
            // /v1/images/generations and /v1/chat/completions for image output.
            if instance.supportsImageEndpointSetting {
                imageEndpointSection(instance)
            }

            // MARK: Manual OAuth Token (for OAuth instances with manual token)
            //
            // [T-copilot-oauth-only] Copilot is excluded for the same reason
            // Antigravity is: `makeCopilotProvider` wires `oauthTokenProvider`
            // to the session-token minter unconditionally and never reads the
            // `manual-oauth-token` account this section writes. A token pasted
            // here was stored, shown as "Configured", and then ignored on every
            // request. The Add Provider screen already excludes it; this is the
            // second entry point, which that fix missed.
            if instance.credentialType == .oauth
                && instance.providerType != .antigravity
                && instance.providerType != .githubCopilot
                && !instance.providerType.isDomesticSubscription {
                manualOAuthTokenSection(instance)
            }

            // MARK: Status
            Section("Status") {
                Toggle("Enabled", isOn: Binding(
                    get: { instance.isEnabled },
                    set: { newValue in
                        let hasApiKey = ProviderKeychainHelper.loadAPIKey(instanceId: instance.id) != nil
                        let hasOAuth = ProviderKeychainHelper.loadOAuthString(instanceId: instance.id, account: "manual-oauth-token") != nil
                            || (instance.providerType == .anthropic && ClaudeOAuthManager.shared.isAuthenticated(instanceId: instance.id))
                        AppLogger(category: "Provider").info("toggleEnabled instanceId=\(instance.id.prefix(8)) type=\(instance.providerType.rawValue) old=\(instance.isEnabled) new=\(newValue) hasApiKey=\(hasApiKey) hasOAuth=\(hasOAuth)")
                        var updated = instance
                        updated.isEnabled = newValue
                        store.updateInstance(updated)
                    }
                ))
            }

            // MARK: Thinking Rules (Phase 2 §3)
            // Placed directly above Models because a rule's scope is written against
            // model ids — having the model list in view while authoring a pattern is
            // what makes the pattern easy to get right.
            ThinkingRulesSection(
                instanceId: instance.id,
                sampleModelId: detailDisplay.snapshot.entries.first?.baseModel.id,
                editorRequest: $thinkingEditorRequest
            )

            // MARK: Models
            Section {
                modelListSection(instance)
            } header: {
                HStack {
                    Text("Models")
                    Spacer()
                    // [T-mimo-shadow-voice] Refresh always available now — the
                    // fetch never wipes voice seed entries (replaceEntries
                    // preserves them), so even a vendor whose /v1/models omits its
                    // voice models can safely refresh to pull its text models.
                    do {
                        Button {
                            refreshModels(instance)
                        } label: {
                            if isFetchingModels {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                HStack(spacing: 4) {
                                    Image(systemName: "arrow.clockwise")
                                    Text("Refresh")
                                }
                                .font(.caption)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.secondary.opacity(0.15), in: Capsule())
                            }
                        }
                        .disabled(isFetchingModels)
                    }
                }
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    // [T-model-refresh-summary] One line, not two: the source and
                    // the applied counts describe the same refresh, and a second
                    // grey row read as unrelated noise.
                    if let source = fetchSource {
                        let sourceText = AppLocalizedFormat("Loaded from %@", source)
                        Label(fetchSummary.map { "\(sourceText) · \($0)" } ?? sourceText,
                              systemImage: "checkmark.circle")
                            .font(.caption)
                            .foregroundStyle(.green)
                    } else if let summary = fetchSummary {
                        Label(summary, systemImage: "checkmark.circle")
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
                    // Warnings (yellow) — diagnostic tips for each fallback step
                    ForEach(fetchWarnings, id: \.self) { warning in
                        Label(warning, systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .textSelection(.enabled)
                    }
                    // Error (red)
                    if let error = fetchError {
                        let lines = error.components(separatedBy: .newlines)
                        let truncated = lines.prefix(4).joined(separator: "\n")
                            + (lines.count > 4 ? "\n…" : "")
                        Text(truncated)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                        Text(AppLocalized("You may need to add the model ID manually."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            // MARK: Custom Model
            Section {
                Button("Add Custom Model") {
                    showAddCustomModel = true
                }
            }

            // MARK: Voice Service (shadow)
            if store.hasVoiceModels(for: instance.id) {
                Section {
                    NavigationLink {
                        ShadowVoiceProviderDetailView(instanceId: instance.id)
                    } label: {
                        HStack {
                            Label("Voice Service", systemImage: "waveform")
                            Spacer()
                            if store.isVoiceShadowDisabled(instance.id) {
                                Text("Hidden", comment: "Voice shadow disabled badge")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                } footer: {
                    Text("Manage ASR/TTS models and Voice Services visibility.",
                         comment: "Voice service section footer")
                }
            }

            // MARK: Danger Zone
            Section {
                Button("Delete Provider", role: .destructive) {
                    showDeleteConfirm = true
                }
            }
        }
        .sheet(isPresented: $showExportShare) {
            if let json = store.exportInstanceJSON(instanceId) {
                let label = store.instance(for: instanceId).map(\.label) ?? "provider"
                let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(label).json")
                let _ = try? json.write(to: tempURL, atomically: true, encoding: .utf8)
                ProviderShareSheet(url: tempURL)
            } else {
                Text("Failed to export provider configuration.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - [T-quota-multikey-perkey] One balance line per key

    /// Approved style B: leading glyph, name + masked key, right-aligned
    /// tabular amount with a caption underneath.
    ///
    /// Right-aligned because several keys sit in one card: with `.monospacedDigit`
    /// and a fixed trailing edge, `$12.34` / `$0.86` / `$310.00` line up and can
    /// be compared by eye — the reason this layout was chosen over the pill
    /// variant, where every amount has a different width.
    @ViewBuilder
    private func quotaKeyRow(_ row: ProviderQuotaService.KeyQuota) -> some View {
        let low = row.info?.highlighted == true
        let tint: Color = row.isMain ? .accentColor : (low ? .orange : .green)

        VStack(alignment: .leading, spacing: 3) {
        // [T-quota-row-single-line] 原来是两行：左边「主 Key / sk-…」，
        // 金额被 Spacer 顶到最右，中间空出一大条。改成单行：
        // 徽标 · 名字 · 密钥连着排，金额和说明右对齐。
        // 名字+密钥把行填满，中间不再有空白列；金额仍右对齐（等宽数字），
        // 多把 Key 的余额時仍然能一眼对比。
        HStack(spacing: 9) {
            Text(row.badge)
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(tint)
                .frame(width: 30, height: 30)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(tint.opacity(0.16))
                )

            Text(row.title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)

            Text(row.masked)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)

            // [T-quota-row-usage] 用真实数据占掉名字与金额之间的空列。
            if let usage = keyUsageById[row.id], !usage.isEmpty {
                Text(usage)
                    .font(.system(size: 10))
                    .foregroundStyle(Color(UIColor.tertiaryLabel))
                    .lineLimit(1)
            }

            // 站点只给了用量/查询失败时，把原因直接写在这一行里，
            // 不要只留一个「—」。
            if row.info?.kind != .balance, let note = row.failureNote, !note.isEmpty {
                Text(note)
                    .font(.system(size: 10))
                    .foregroundStyle(.orange)
                    .lineLimit(1)
            }

            if low {
                Circle()
                    .fill(Color.orange)
                    .frame(width: 6, height: 6)
            }

            Spacer(minLength: 10)

            VStack(alignment: .trailing, spacing: 2) {
                Text(quotaRowAmount(row))
                    .font(.system(size: 15, weight: .semibold).monospacedDigit())
                    .foregroundStyle(quotaRowAmountColor(row))
                Text(quotaRowCaption(row))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        // [T-quota-combined] Pools that are NOT the primary number are listed
        // separately: a wallet balance, a Key limit and a plan remainder must
        // never be added into one figure.
        if let info = row.info, let extra = info.secondaryText, !extra.isEmpty {
            Text(extra)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .padding(.leading, 39)
        }
        if let info = row.info, let failure = info.failureText, !failure.isEmpty {
            Text(failure)
                .font(.system(size: 10))
                .foregroundStyle(.orange)
                .lineLimit(2)
                .padding(.leading, 39)
        }
        }
        .padding(.vertical, 2)
    }

    /// [T-quota-row-usage] 与多 Key 管理页一致的相对时间措辞。
    private static func relativeUsage(_ date: Date) -> String {
        let s = Date().timeIntervalSince(date)
        if s < 60 { return "刚刚用过" }
        if s < 3600 { return "\(Int(s / 60)) 分钟前" }
        if s < 86400 { return "\(Int(s / 3600)) 小时前" }
        return "\(Int(s / 86400)) 天前"
    }

    private func quotaRowAmount(_ row: ProviderQuotaService.KeyQuota) -> String {
        guard let info = row.info else {
            // A dash, not "$0.00": unknown must never read as "empty".
            return quotaRefreshing ? "…" : "—"
        }
        if let amount = info.amountUSD {
            return String(format: "$%.2f", amount)
        }
        // Anthropic and a few relays report a figure without a numeric field;
        // fall back to their own wording minus the label.
        return info.displayText
    }

    private func quotaRowAmountColor(_ row: ProviderQuotaService.KeyQuota) -> Color {
        guard let info = row.info else { return .secondary }
        if info.highlighted { return .orange }
        return info.kind == .balance ? .green : .secondary
    }

    private func quotaRowCaption(_ row: ProviderQuotaService.KeyQuota) -> String {
        guard let info = row.info else {
            if row.queriedAt != nil { return AppLocalized("查询失败") }
            return quotaRefreshing ? AppLocalized("查询中…") : AppLocalized("未查询")
        }
        if info.kind == .balance {
            return info.highlighted
                ? String(format: AppLocalized("低于 %@"), String(format: "$%.2f", ProviderQuotaService.lowThresholdUSD))
                : AppLocalized("余额")
        }
        return AppLocalized("已用")
    }

    // MARK: - Credential Section
    // MARK: - [T-quota-newapi-balance] Balance section

    private func refreshSubscriptionQuota(_ instance: ProviderInstance) {
        guard quotaVisible, let route = SubscriptionQuotaRoute(instance) else { return }
        Task { await SubscriptionQuotaStore.shared.refresh(route) }
    }

    /// [T-multikey-lock-io] Build the per-key rows away from the main thread.
    /// `quotaRows` touches the Keychain and `ProviderMultiKeyManager.lock`, so
    /// it must never run while SwiftUI is evaluating `body`.
    private func reloadQuotaRows(_ instance: ProviderInstance) {
        quotaDetail.reload(for: instance)
    }

    /// Real-balance credentials for New API / One API relays.
    ///
    /// Two ways, either sufficient:
    ///   1. Access token — `POST`-free, never expires, most reliable.
    ///   2. In-app site login — WKWebView cookies from the app's own store.
    /// The token wins when both exist (see `fetchNewAPIBalance`).
    @ViewBuilder
    private func quotaSection(_ instance: ProviderInstance, vendor: Bool = false) -> some View {
        // [T-quota-multikey-perkey] One row per key when the rotation ring is
        // on. The app holds two key stores — the 凭证 Keychain key (the "主
        // Key", also the fallback when every ring key is parked) and the ring —
        // and a single "当前" line could only ever describe one of them, which
        // is exactly the confusion this replaces: with 多 Key 模式 on, the
        // number on screen belonged to a key that was not serving requests.
        // [T-multikey-lock-io] Draw the snapshot loaded in `reloadQuotaRows`; never
        // call `quotaRows(for:)` from the body.
        let rows = quotaRowsSnapshot
        let multiKeyOn = multiKeyEnabled && rows.contains { !$0.isMain }

        // [T-quota-one-entry] One credential entry per key, in every mode.
        // The old single-key shape had an instance-wide token field AND a
        // per-key sheet, which is exactly the duplicate the user rejected.
        // The main key is just another tappable row now, so a one-key provider
        // has one place to fill and a multi-key provider has one per key.
        if rows.isEmpty {
            HStack {
                Text("当前")
                    .foregroundStyle(.secondary)
                Spacer()
                Text(quotaRefreshing ? "查询中…" : "未获取")
                    .foregroundStyle(.secondary)
            }
        } else {
            ForEach(rows) { row in
                if vendor {
                    quotaKeyRow(row)
                } else {
                Button {
                    quotaTokenTarget = quotaDetail.row(for: row.id)
                } label: {
                    HStack(spacing: 6) {
                        quotaKeyRow(row)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Color(UIColor.tertiaryLabel))
                        Spacer(minLength: 0)
                    }
                }
                .buttonStyle(.plain)
                }
            }
        }

        if quotaRefreshing {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在刷新余额…")
                    .foregroundStyle(.secondary)
            }
        }

        // [T-quota-one-entry] There is deliberately no instance-wide token or
        // user-id field here. The only entry is the key row above: one row for
        // a one-key provider, one row per key for a multi-key provider. This
        // removes the duplicate "outside / inside" question entirely.
        if !vendor {
            Text("点上面的 Key 填访问令牌和用户 ID；每把 Key 独立保存，只有这一处。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }

        // Wording states the cost up front: this is the ONLY place that spends
        // one request per key, and it is manual — nothing else in the app fires
        // these queries behind the user's back.
        Button(quotaRefreshing
               ? "刷新中…"
               : (multiKeyOn ? String(format: AppLocalized("测试并刷新余额（查全部 %lld 把）"), Int64(rows.count))
                             : AppLocalized("测试并刷新余额"))) {
            quotaDetail.refresh(for: instance, multi: multiKeyOn)
        }
        .disabled(quotaRefreshing)

        if let quotaMessage {
            Text(quotaMessage)
                .font(.caption)
                .foregroundStyle(.secondary)
        }

        Button {
            showRateOverride = true
        } label: {
            HStack {
                Text("汇率")
                Spacer()
                Text(pricingRateText(instance))
                    .foregroundStyle(.secondary)
            }
        }

        // [T-quota-threshold] User-adjustable low-balance cut-off. Applies to
        // every provider at once (it is a display rule, not a per-site fact).
        Stepper(value: $quotaLowThreshold, in: 0...1000, step: 1) {
            HStack {
                Text("低于此金额提醒")
                Spacer()
                Text(String(format: "$%.2f", quotaLowThreshold))
                    .foregroundStyle(.secondary)
            }
        }
        Text("余额低于这个金额时，供应商标题旁的余额标变黄。只对能读到真实余额的站点生效。")
            .font(.caption2)
            .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private func credentialSection(_ instance: ProviderInstance) -> some View {
        switch instance.credentialType {
        case .apiKey:
            apiKeyCredentialView(instance)
        case .oauth:
            oauthCredentialView(instance)
        }
    }

    @ViewBuilder
    private func apiKeyCredentialView(_ instance: ProviderInstance) -> some View {
        let rawKey = ProviderKeychainHelper.loadAPIKey(instanceId: instance.id)

        HStack {
            // Always use TextField to keep the normal keyboard (SecureField
            // switches to a password keyboard that blocks some characters).
            // When hidden, overlay bullet characters to mask the value.
            //
            // [T-provider-key-field-masked-untappable] Masking via
            // `.opacity(0)` made the field UNEDITABLE while hidden: UIKit's
            // hit-testing ignores views with alpha < 0.01, so taps never
            // reached the text field and the user had to press the eye first
            // to get a cursor. Mask by making the GLYPHS clear instead — the
            // field stays fully tappable/focusable (and the caret stays
            // visible as feedback), while the bullet overlay keeps the value
            // unreadable.
            ZStack(alignment: .leading) {
                TextField(keyPlaceholder(instance.providerType), text: $keyInputText)
                    // [T-provider-label-keyboard issue #364] The credential half of
                    // the AutoFill opt-out. This field and the Label field live in
                    // the SAME List (Section "Label", then Section "Credential"),
                    // which is the shape that makes iOS offer the password bar on
                    // the Label. AddProviderView declared this on all three of its
                    // credential fields; this screen was left with only the Label
                    // half, so the pairing was never actually broken here.
                    //
                    // Declared even though this is a plain TextField rather than a
                    // SecureField (masking is done by clearing the glyph colour —
                    // see [T-provider-key-field-masked-untappable]): the field still
                    // holds a credential, and saying so costs nothing.
                    .textContentType(.oneTimeCode)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .foregroundStyle(showKeyRevealed ? Color.primary : Color.clear)

                if !showKeyRevealed {
                    // Show bullet mask over the clear-glyph text field
                    Text(keyInputText.isEmpty ? "" : String(repeating: "•", count: keyInputText.count))
                        .foregroundStyle(.primary)
                        .allowsHitTesting(false)
                }
            }
            .font(.system(.body, design: .monospaced))
            .onAppear {
                AppLogger(category: "Provider").info("apiKeyTextField onAppear instanceId=\(instance.id.prefix(8)) rawKeyHit=\(rawKey != nil) rawKeyLen=\(rawKey?.count ?? 0) prevTextLen=\(keyInputText.count)")
                keyInputText = rawKey ?? ""
            }
            .onChange(of: keyInputText) { newValue in
                let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    AppLogger(category: "Provider").warning("apiKeyTextField onChange→DELETE instanceId=\(instance.id.prefix(8)) prevRawKeyHit=\(rawKey != nil) prevRawKeyLen=\(rawKey?.count ?? 0) newLen=\(newValue.count)")
                    ProviderKeychainHelper.deleteAPIKey(instanceId: instance.id)
                } else {
                    AppLogger(category: "Provider").info("apiKeyTextField onChange→SAVE instanceId=\(instance.id.prefix(8)) newLen=\(trimmed.count)")
                    ProviderKeychainHelper.saveAPIKey(trimmed, instanceId: instance.id)
                }
            }

            Button {
                showKeyRevealed.toggle()
            } label: {
                Image(systemName: showKeyRevealed ? "eye.slash" : "eye")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .contextMenu (menuItems: {
            if let key = rawKey {
                Button {
                    UIPasteboard.general.string = key
                } label: {
                    Label("Copy API Key", systemImage: "doc.on.doc")
                }
            }
        })
    }

    @ViewBuilder
    private func oauthCredentialView(_ instance: ProviderInstance) -> some View {
        let isAuth = oauthIsAuthenticated(instance)
        // [T-oauth-keep-credentials] Refresh was rejected: the credential is kept
        // (never auto-deleted) but unusable until the user signs in again.
        let needsReauth = (isAuth || instance.providerType.isDomesticSubscription)
            && ProviderKeychainHelper.oauthNeedsReauth(instanceId: instance.id)
        let detail = oauthDetail(instance)
        // Subscribe to auth state changes (Keychain token save/delete)
        let _ = oauthRefreshTrigger
        let _ = store.authRevision

        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("OAuth")
                        .font(.body)
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if needsReauth {
                        Text(AppLocalized("Sign-in expired. Sign in again to keep using this provider."))
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
                Spacer()
                if isAuth {
                    Circle()
                        .fill(needsReauth ? Color.red : Color.green)
                        .frame(width: 8, height: 8)
                }
            }

            HStack(spacing: 12) {
                if needsReauth {
                    Button(AppLocalized("Sign In Again")) {
                        oauthStartSignIn(instance)
                    }
                    .font(.caption.weight(.medium))
                }
                if isAuth || needsReauth {
                    if !needsReauth && !instance.providerType.isDomesticSubscription {
                        Button(AppLocalized("Copy Token")) {
                            Task { await oauthCopyToken(instance) }
                        }
                        .font(.caption.weight(.medium))
                    }
                    Button(AppLocalized("Sign Out"), role: .destructive) {
                        oauthLogout(instance)
                        oauthRefreshTrigger.toggle()
                    }
                    .font(.caption.weight(.medium))
                } else {
                    Button(oauthSignInLabel(instance)) {
                        oauthStartSignIn(instance)
                    }
                    .font(.caption.weight(.medium))
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .id(oauthRefreshTrigger)
    }

    private func oauthStartSignIn(_ instance: ProviderInstance) {
        // Kimi uses the RFC 8628 device-code sheet; others run inline.
        if instance.providerType == .kimiCode {
            showKimiLogin = true
        } else if instance.providerType == .githubCopilot {
            showCopilotLogin = true
        } else if instance.providerType.isDomesticSubscription {
            beginAccountLogin(instance.subscriptionActiveSlot ?? instance.id)
        } else {
            Task {
                await oauthLogin(instance)
                await MainActor.run {
                    oauthRefreshTrigger.toggle()
                }
            }
        }
    }

    // MARK: - Subscription accounts [T-subscription-multi-account]

    /// nil slot = add a new account; an existing slot = sign that account in
    /// again. A new slot id is namespaced under the parent instance so it can
    /// never collide with another provider's credential.
    private func beginAccountLogin(_ slot: String?) {
        guard let instance, instance.providerType.isDomesticSubscription else { return }
        accountLoginRequest = SubscriptionAccountLoginRequest(
            slot: slot ?? "\(instance.id).subscription.\(UUID().uuidString)")
    }

    /// Runs after a successful browser login. The credential is already in the
    /// Keychain under `slot`; this only decides whether the account list has to
    /// learn about it. A failed registration signs the orphaned slot out so an
    /// unlisted credential cannot keep being used.
    private func registerAccount(slot: String, instance: ProviderInstance) {
        if instance.subscriptionAccountSlots.contains(slot) {
            oauthRefreshTrigger.toggle()
            Task { await store.refreshModels(for: instance) }
            return
        }
        guard store.addSubscriptionAccount(instanceId: instance.id, slot: slot, makeActive: true) else {
            SubscriptionOAuthManager.shared.logout(instanceId: slot)
            fetchError = "账号没有登记成功，请重新登录"
            return
        }
        oauthRefreshTrigger.toggle()
        Task { await store.refreshModels(for: instance) }
    }

    // BEGIN INLINE_CHAT_FORMAT_UI
    // Keep this chooser inside the existing List. No Picker, NavigationLink,
    // menu, sheet, pop/push bridge or delayed configuration write is involved.
    @ViewBuilder
    private func chatFormatSection(_ instance: ProviderInstance) -> some View {
        Section {
            Button {
                toggleChatFormatOptions(instanceID: instance.id)
            } label: {
                HStack(spacing: 12) {
                    Text("API 格式")
                    Spacer(minLength: 8)
                    Text(chatFormatTitle(ProviderChatFormatSelection.mode(for: instance), instance: instance))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                    Image(systemName: chatFormatSelection.expandedInstanceID == instance.id
                          ? "chevron.up" : "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("provider.api-format.toggle")
            .accessibilityLabel(Text("API 格式"))
            .accessibilityValue(Text(chatFormatTitle(ProviderChatFormatSelection.mode(for: instance), instance: instance)))
            .accessibilityHint(Text("在当前页面展开或收起选项，不会更改设置"))

            if chatFormatSelection.expandedInstanceID == instance.id {
                ForEach(ProviderChatAPIMode.allCases, id: \.self) { mode in
                    Button {
                        selectChatFormat(mode, instanceID: instance.id)
                    } label: {
                        HStack(spacing: 12) {
                            Text(chatFormatTitle(mode, instance: instance))
                            Spacer(minLength: 8)
                            if ProviderChatFormatSelection.mode(for: instance) == mode {
                                Image(systemName: "checkmark")
                                    .foregroundColor(.accentColor)
                                    .accessibilityHidden(true)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("provider.api-format.option.\(mode.rawValue)")
                    .accessibilityAddTraits(ProviderChatFormatSelection.mode(for: instance) == mode ? .isSelected : [])
                    .onAppear {
                        if mode == .automatic {
                            AppLogger(category: "ProviderFormatUI").info("options_visible id=\(instance.id.prefix(8))")
                        }
                    }
                }
                Button("取消") { closeChatFormatOptions(reason: "cancel") }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("provider.api-format.cancel")
            }
        }
        .task(id: instance) {
            for await _ in chatFormatUpdates() {
                let status = await ProviderChatAPI.status(for: instance)
                guard !Task.isCancelled,
                      store.instance(for: instance.id) == instance else { return }
                detectedChatFormat = status
            }
        }
    }

    private func chatFormatTitle(_ mode: ProviderChatAPIMode, instance: ProviderInstance) -> String {
        switch mode {
        case .automatic: return instance.chatAPIFormatMode == .automatic ? detectedChatFormat : "自动"
        case .chatCompletions: return "Chat Completions"
        case .responses: return "Responses API"
        }
    }

    private func toggleChatFormatOptions(instanceID: String) {
        guard self.instanceId == instanceID,
              let current = store.instance(for: instanceID),
              ProviderChatFormatSelection.supports(current) else {
            closeChatFormatOptions(reason: "unavailable")
            return
        }
        chatFormatSelection.toggle(for: current)
        let expanded = chatFormatSelection.expandedInstanceID == instanceID
        AppLogger(category: "ProviderFormatUI").info("toggle id=\(instanceID.prefix(8)) expanded=\(expanded)")
    }

    private func closeChatFormatOptions(reason: String) {
        guard let id = chatFormatSelection.expandedInstanceID else { return }
        chatFormatSelection.cancel()
        AppLogger(category: "ProviderFormatUI").info("close id=\(id.prefix(8)) reason=\(reason)")
    }

    private func selectChatFormat(_ mode: ProviderChatAPIMode, instanceID: String) {
        guard self.instanceId == instanceID else {
            closeChatFormatOptions(reason: "stale_tap")
            return
        }
        // Read and merge on this action's main actor, with no await/dispatch gap.
        // Never overwrite a newer URL/label/mask/key setting using the row snapshot.
        let current = store.instance(for: instanceID)
        guard let updated = chatFormatSelection.takeSelection(mode, instanceID: instanceID,
                                                              current: current) else {
            AppLogger(category: "ProviderFormatUI").info("selection_no_write id=\(instanceID.prefix(8)) mode=\(mode.rawValue)")
            return
        }
        AppLogger(category: "ProviderFormatUI").info("update_begin id=\(instanceID.prefix(8)) mode=\(mode.rawValue)")
        store.updateInstance(updated)
        // This is an in-memory readback, NOT a durable-write success receipt.
        let readback = store.instance(for: instanceID)
        let matched = readback?.chatAPIFormatMode == mode && readback?.providerType == updated.providerType
        AppLogger(category: "ProviderFormatUI").info("update_end id=\(instanceID.prefix(8)) mode=\(mode.rawValue) memory_match=\(matched)")
    }
    // END INLINE_CHAT_FORMAT_UI

    // MARK: - Custom Base URL

    private func customBaseURLPlaceholder(_ instance: ProviderInstance) -> String {
        switch instance.providerType {
        case .anthropic: return "https://api.anthropic.com/v1"
        case .openAI:    return "https://api.openai.com/v1"
        case .gemini:    return "https://generativelanguage.googleapis.com/v1beta"
        case .antigravity: return AppLocalized("Default")
        case .openRouter: return "https://openrouter.ai/api/v1"
        case .openAIResponses: return "https://api.openai.com/v1"
        case .xAI: return "https://api.x.ai/v1"
        case .kimiCode: return "https://api.kimi.com/coding"
        case .githubCopilot: return CopilotConstants.apiBaseURL
        case .workBuddy, .traeCN: return "—" // fixed subscription host
        case .unsupported: return "—"
        }
    }

    @ViewBuilder
    private func customBaseURLSection(_ instance: ProviderInstance) -> some View {
        Section {
            TextField(customBaseURLPlaceholder(instance), text: $editingCustomBaseURL)
                .font(.system(.body, design: .monospaced))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .onAppear { editingCustomBaseURL = instance.customBaseURL ?? "" }
                .onSubmit { saveCustomBaseURL(instance) }
                .onDisappear { saveCustomBaseURL(instance) }

            // [T-mimo-shadow-voice] /v1 toggle always shown — instances are no
            // longer classified voice-only; this is a normal endpoint setting.
            Toggle("Auto Append \"/v1\"", isOn: Binding(
                get: { instance.appendV1Suffix },
                set: { newValue in
                    var updated = instance
                    updated.appendV1Suffix = newValue
                    store.updateInstance(updated)
                }
            ))
        } header: {
            Text("Custom API Base")
        } footer: {
            Text(instance.appendV1Suffix
                 ? "Leave empty to use the default endpoint. \"/v1\" is appended automatically — enter the base host only."
                 : "The URL is used verbatim. Include the full path up to (but not including) the endpoint, e.g. \"/chat/completions\".")
        }
    }

    // MARK: - Custom User-Agent

    @ViewBuilder
    // [T-ios-azure-openai] Azure OpenAI toggle. Orthogonal to the API Format
    // (Chat / Responses) picker above — Azure changes only the auth header
    // (api-key:) and URL style (the user pastes the full Azure endpoint, incl.
    // ?api-version, into Custom API Base). Off by default.
    private func azureModeSection(_ instance: ProviderInstance) -> some View {
        Section {
            Toggle(AppLocalized("Azure OpenAI"), isOn: Binding(
                get: { instance.azureMode },
                set: { on in
                    var updated = instance
                    updated.azureMode = on
                    store.updateInstance(updated)
                }
            ))
        } footer: {
            Text(AppLocalized("Use Azure OpenAI authentication (api-key header). Paste your full Azure endpoint into Custom API Base above, including the ?api-version=… query. Works with both API formats."))
        }
    }

    private func codexClientMaskSection(_ instance: ProviderInstance) -> some View {
        Section {
            Toggle(AppLocalized("伪装 Codex 端"), isOn: Binding(
                get: { instance.codexClientMask },
                set: { on in
                    guard var updated = store.instance(for: instance.id),
                          updated.providerType == .openAIResponses else { return }
                    let wasEnabled = updated.codexClientMask
                    updated.codexClientMask = on
                    if updated.credentialType == .apiKey {
                        updated.responsesCompatibilityMode = CodexClientCompatibility.modeAfterToggle(
                            wasEnabled: wasEnabled, mode: updated.responsesCompatibilityMode, enabled: on)
                    }
                    store.updateInstance(updated)
                    // Read back what the runtime will consume; do not log secrets.
                    let current = store.instance(for: instance.id)
                    let matched = current?.codexClientMask == on
                        && current?.responsesCompatibilityMode == updated.responsesCompatibilityMode
                    AppLogger(category: "Provider").info("codexClientMask enabled=\(on) readback=\(matched)")
                }
            ))
        } footer: {
            Text("打开后自动匹配 Codex 客户端请求；不需要填写新版 User-Agent。旧站已验证的方式保留，明确准入拒绝时最多纠正一次，不更换 Key。关闭后恢复原来的自定义标识；官方登录不受影响。")
        }
    }

    // BEGIN CLAUDE_CODE_CLIENT_MASK_UI
    private func claudeCodeClientMaskSection(_ instance: ProviderInstance) -> some View {
        Section {
            Toggle(AppLocalized("伪装 Claude Code 端"), isOn: Binding(
                get: { instance.claudeCodeClientMask },
                set: { on in
                    setClaudeCodeClientMask(on, instanceID: instance.id)
                }
            ))
            .accessibilityIdentifier("provider.claude-code-mask")
        } footer: {
            Text(AppLocalized("仅为此供应商的 Anthropic API Key 请求添加 Claude Code 系统首块，保留原系统指令和工具。默认关闭，不添加 beta 请求头，不更改自定义 User-Agent；Claude OAuth 登录和 Codex 伪装不受影响。"))
        }
    }

    private func setClaudeCodeClientMask(_ enabled: Bool, instanceID: String) {
        // Merge only this setting into the current instance. A stale row must
        // not overwrite keys, URL, format, or another account's settings.
        guard self.instanceId == instanceID,
              var updated = store.instance(for: instanceID),
              updated.providerType == .anthropic,
              updated.credentialType == .apiKey,
              updated.claudeCodeClientMask != enabled else { return }
        updated.claudeCodeClientMask = enabled
        store.updateInstance(updated)
        let matched = store.instance(for: instanceID)?.claudeCodeClientMask == enabled
        // In-memory readback only; persistence/restart has separate tests.
        AppLogger(category: "Provider").info("claudeCodeClientMask id=\(instanceID.prefix(8)) enabled=\(enabled) memory_match=\(matched)")
    }
    // END CLAUDE_CODE_CLIENT_MASK_UI

    private func customUserAgentSection(_ instance: ProviderInstance) -> some View {
        Section {
            TextField(AppLocalized("Default"), text: $editingCustomUserAgent)
                .font(.system(.body, design: .monospaced))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .onAppear { editingCustomUserAgent = instance.customUserAgent ?? "" }
                .onSubmit { saveCustomUserAgent(instance) }
                .onDisappear { saveCustomUserAgent(instance) }
        } header: {
            Text(AppLocalized("Custom User-Agent"))
        } footer: {
            Text(AppLocalized("Override the User-Agent header sent to this endpoint. Leave empty to use the Minis default. Useful for relays that only accept specific clients (e.g. \"claude-cli/1.0\")."))
        }
    }

    private func saveCustomUserAgent(_ instance: ProviderInstance) {
        let current = instance.customUserAgent ?? ""
        let trimmed = editingCustomUserAgent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != current else { return }
        var updated = instance
        updated.customUserAgent = trimmed.isEmpty ? nil : trimmed
        store.updateInstance(updated)
    }

    // MARK: - Image Generation Endpoint

    @ViewBuilder
    private func imageEndpointSection(_ instance: ProviderInstance) -> some View {
        Section {
            Picker(selection: Binding(
                get: { instance.imageEndpointMode },
                set: { newMode in
                    var updated = instance
                    updated.imageEndpointMode = newMode
                    // User-forced mode supersedes any cached probe result.
                    if newMode != .auto {
                        updated.imageEndpointResolved = nil
                    }
                    store.updateInstance(updated)
                }
            )) {
                Text("Auto").tag(ImageEndpointMode.auto)
                Text("Images Generations").tag(ImageEndpointMode.imagesGenerations)
                Text("Chat Completions").tag(ImageEndpointMode.chatCompletions)
            } label: {
                Text(AppLocalized("Image Endpoint"))
            }
        } header: {
            Text(AppLocalized("Image Generation"))
        } footer: {
            imageEndpointFooter(instance)
        }
    }

    @ViewBuilder
    private func imageEndpointFooter(_ instance: ProviderInstance) -> some View {
        switch instance.imageEndpointMode {
        case .auto:
            if let resolved = instance.imageEndpointResolved {
                let resolvedLabel = resolved == .imagesGenerations
                    ? "/v1/images/generations"
                    : "/v1/chat/completions"
                Text(AppLocalized("Auto: tries /v1/images/generations first, falls back to /v1/chat/completions. Last successful endpoint: \(resolvedLabel)."))
            } else {
                Text(AppLocalized("Auto: tries /v1/images/generations first, falls back to /v1/chat/completions. Caches the working endpoint after the first call."))
            }
        case .imagesGenerations:
            Text(AppLocalized("Always use /v1/images/generations."))
        case .chatCompletions:
            Text(AppLocalized("Always use /v1/chat/completions (multimodal output)."))
        }
    }

    // MARK: - Manual OAuth Token

    @ViewBuilder
    private func manualOAuthTokenSection(_ instance: ProviderInstance) -> some View {
        let hasManualToken = ProviderKeychainHelper.loadOAuthString(instanceId: instance.id, account: "manual-oauth-token") != nil

        Section {
            if hasManualToken {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Manual Bearer Token")
                            .font(.body)
                        Text("Configured")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Circle()
                        .fill(Color.green)
                        .frame(width: 8, height: 8)
                }

                HStack(spacing: 12) {
                    Button("Change Token") {
                        manualTokenInputText = ""
                        showManualTokenInput = true
                    }
                    .font(.caption.weight(.medium))

                    Button("Remove", role: .destructive) {
                        ProviderKeychainHelper.deleteOAuthString(instanceId: instance.id, account: "manual-oauth-token")
                        oauthRefreshTrigger.toggle()
                    }
                    .font(.caption.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            } else {
                Button("Set Manual Bearer Token") {
                    manualTokenInputText = ""
                    showManualTokenInput = true
                }
                .font(.caption.weight(.medium))
            }
        } header: {
            Text("Manual Token")
        } footer: {
            Text("Use a static bearer token instead of the OAuth sign-in flow. Useful with custom proxy endpoints.")
        }
    }

    // MARK: - Model List

    @ViewBuilder
    private func modelListSection(_ instance: ProviderInstance) -> some View {
        let entries = detailDisplay.snapshot.entries

        if !detailDisplay.snapshot.ready {
            HStack(spacing: 8) {
                ProgressView()
                Text("正在整理模型…").font(.caption).foregroundStyle(.secondary)
            }
        } else if entries.isEmpty {
            VStack(spacing: 8) {
                Text("No models")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button {
                    showAddCustomModel = true
                } label: {
                    Label("Add Custom Model", systemImage: "plus.circle")
                        .font(.subheadline)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
        }

        ForEach(entries) { entry in
            modelEntryRow(entry, isHidden: entry.isHidden)
        }
    }

    private func modelEntryRow(_ entry: ModelEntry, isHidden: Bool) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(entry.model.displayName)
                        .font(.subheadline)
                        .foregroundStyle(isHidden || entry.isUnavailableFromProvider ? .secondary : .primary)
                    modalityIcons(for: entry.model)
                }
                if let instance, ProviderFormatEvidence.supports(instance),
                   (entry.model.modalityOverride ?? .textOnly).contains(.textOutput) {
                    Text(verbatim: formatEvidence.label(entry.model.id, instance: instance, revision: store.authRevision))
                        .font(.caption2).foregroundStyle(.secondary)
                }
                HStack(spacing: 4) {
                    Text(entry.model.id)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    if entry.isCustom {
                        Text("Custom")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.orange)
                    }
                    // [T-model-absence-grace] The provider stopped listing this
                    // model. The entry (and its overrides) is kept for the grace
                    // window, so say why it is greyed out instead of letting it
                    // look normal — or, as before, letting it silently vanish.
                    if entry.isUnavailableFromProvider {
                        Text("Not listed by provider")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.orange)
                    }
                }
            }
            Spacer()
            Button {
                var updated = entry
                updated.isHidden = !entry.isHidden
                store.updateEntry(updated)
            } label: {
                Image(systemName: entry.isHidden ? "eye.slash" : "eye")
                    .font(.caption)
                    .foregroundStyle(entry.isHidden ? .tertiary : .secondary)
            }
            .buttonStyle(.plain)
            .frame(minWidth: 22, minHeight: 22)

            Button {
                pendingDeleteModelEntry = entry
            } label: {
                Image(systemName: "trash")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            .buttonStyle(.plain)
            .frame(minWidth: 22, minHeight: 22)

            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            editingModelEntry = entry
        }
        .contextMenu (menuItems: {
            Button {
                UIPasteboard.general.string = "entry:\(entry.compositeKey)"
                MinisToast.show(AppLocalized("Copied: \(entry.model.displayName)"))
            } label: {
                Label(AppLocalized("Copy Shortcut Model ID"), systemImage: "link")
            }
        })
    }

    private func modalityIcons(for model: LLMModel) -> some View {
        let modality = model.modalityOverride ?? model.capabilities.supportedModalities
        // [T-ios-model-capability-output-tags] The list only
        // rendered INPUT modalities (image/pdf/audio/video _input) — output
        // modalities were never iterated, so a generator like gpt-image-2
        // (image_output) or an audio_output model showed no capability badge.
        // Render both directions. Output badges use a "generate"-style glyph
        // (arrow.up.* / *.badge.plus) + tint so they read distinctly from the
        // muted input badges. Accessibility labels are localized.
        return HStack(spacing: 3) {
            // Input modalities (muted/secondary).
            if modality.contains(.imageInput) {
                Image(systemName: "photo")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(AppLocalized("Image input"))
            }
            if modality.contains(.pdfInput) {
                Image(systemName: "doc")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(AppLocalized("PDF input"))
            }
            if modality.contains(.audioInput) {
                Image(systemName: "waveform")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(AppLocalized("Audio input"))
            }
            if modality.contains(.videoInput) {
                Image(systemName: "video")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(AppLocalized("Video input"))
            }
            // Output modalities (tinted, generate-style glyphs).
            if modality.contains(.imageOutput) {
                Image(systemName: "photo.badge.plus")
                    .font(.caption2)
                    .foregroundStyle(.tint)
                    .accessibilityLabel(AppLocalized("Image output"))
            }
            if modality.contains(.audioOutput) {
                Image(systemName: "speaker.wave.2")
                    .font(.caption2)
                    .foregroundStyle(.tint)
                    .accessibilityLabel(AppLocalized("Audio output"))
            }
            if modality.contains(.videoOutput) {
                Image(systemName: "video.badge.plus")
                    .font(.caption2)
                    .foregroundStyle(.tint)
                    .accessibilityLabel(AppLocalized("Video output"))
            }
        }
    }

    // MARK: - Actions

    private func refreshModels(_ instance: ProviderInstance) {
        // Save any pending edits (e.g. custom base URL) before refreshing
        saveCustomBaseURL(instance)
        // Re-read from store so we use the just-saved values
        guard let freshInstance = store.instance(for: instance.id) else { return }
        isFetchingModels = true
        fetchError = nil
        fetchWarnings = []
        fetchSource = nil
        fetchSummary = nil
        Task {
            defer { isFetchingModels = false }
            do {
                let result = try await ProviderConfigStore.fetchModelsWithFallback(freshInstance, forceRefresh: true)
                try Task.checkCancellation()
                guard let diff = store.replaceEntries(for: freshInstance.id, models: result.models) else { return }
                fetchWarnings = result.warnings
                fetchSource = result.source
                // [T-model-refresh-summary] Counts reflect the applied list,
                // including preserved custom models and voice templates.
                fetchSummary = "找到 \(diff.found) 个模型（新增 \(diff.added)，移除 \(diff.removed)）"
            } catch {
                fetchError = FriendlyErrorText.sanitize(error) ?? AppLocalized("供应商返回了无法识别的错误")
            }
        }
    }


    // MARK: - OAuth Helpers

    private func oauthIsAuthenticated(_ instance: ProviderInstance) -> Bool {
        if instance.providerType.isDomesticSubscription {
            return SubscriptionOAuthManager.shared.isAuthenticated(instanceId: instance.id, type: instance.providerType)
        }
        if ProviderKeychainHelper.loadOAuthString(instanceId: instance.id, account: "manual-oauth-token") != nil {
            return true
        }
        switch instance.providerType {
        case .anthropic: return ClaudeOAuthManager.shared.isAuthenticated(instanceId: instance.id)
        case .gemini: return GeminiOAuthManager.shared.isAuthenticated(instanceId: instance.id)
        case .openAI: return CodexOAuthManager.shared.isAuthenticated(instanceId: instance.id)
        case .antigravity: return AntigravityOAuthManager.shared.isAuthenticated(instanceId: instance.id)
        case .openRouter: return OpenRouterOAuthManager.shared.isAuthenticated(instanceId: instance.id)
        case .openAIResponses: return false // API key only
        case .xAI: return XAIOAuthManager.shared.isAuthenticated(instanceId: instance.id)
        case .kimiCode: return KimiOAuthManager.shared.isAuthenticated(instanceId: instance.id)
        case .githubCopilot: return CopilotOAuthManager.shared.isAuthenticated(instanceId: instance.id)
        case .workBuddy, .traeCN:
            return SubscriptionOAuthManager.shared.isAuthenticated(instanceId: instance.id, type: instance.providerType)
        case .unsupported: return false // synced from newer build
        }
    }

    private func oauthDetail(_ instance: ProviderInstance) -> String {
        if instance.providerType.isDomesticSubscription {
            guard SubscriptionOAuthManager.shared.isAuthenticated(instanceId: instance.id, type: instance.providerType) else {
                return ProviderKeychainHelper.oauthNeedsReauth(instanceId: instance.id)
                    ? AppLocalized("Sign-in expired") : AppLocalized("Not authenticated")
            }
            return SubscriptionOAuthManager.shared.accountLabel(instanceId: instance.id, type: instance.providerType)
                ?? AppLocalized("Authenticated")
        }
        // Manual OAuth token — show masked token
        if ProviderKeychainHelper.loadOAuthString(instanceId: instance.id, account: "manual-oauth-token") != nil {
            return AppLocalized("Authenticated (manual token)")
        }
        switch instance.providerType {
        case .anthropic:
            if ClaudeOAuthManager.shared.isAuthenticated(instanceId: instance.id) {
                return ClaudeOAuthManager.shared.maskedToken(instanceId: instance.id) ?? AppLocalized("Authenticated")
            }
            return AppLocalized("Not authenticated")
        case .gemini:
            if GeminiOAuthManager.shared.isAuthenticated(instanceId: instance.id) {
                let parts = [
                    GeminiOAuthManager.shared.userEmail(instanceId: instance.id),
                    GeminiOAuthManager.shared.gcpProjectID(instanceId: instance.id)
                ].compactMap { $0 }
                return parts.isEmpty ? AppLocalized("Authenticated") : parts.joined(separator: " · ")
            }
            return AppLocalized("Not authenticated")
        case .openAI:
            if CodexOAuthManager.shared.isAuthenticated(instanceId: instance.id) {
                let parts = [
                    CodexOAuthManager.shared.planType(instanceId: instance.id),
                    CodexOAuthManager.shared.accountId(instanceId: instance.id).map { "ID: \(String($0.prefix(8)))..." }
                ].compactMap { $0 }
                return parts.isEmpty ? AppLocalized("Authenticated") : parts.joined(separator: " · ")
            }
            return AppLocalized("Not authenticated")
        case .antigravity:
            if AntigravityOAuthManager.shared.isAuthenticated(instanceId: instance.id) {
                let parts = [
                    AntigravityOAuthManager.shared.userEmail(instanceId: instance.id),
                    AntigravityOAuthManager.shared.projectID(instanceId: instance.id)
                ].compactMap { $0 }
                return parts.isEmpty ? AppLocalized("Authenticated") : parts.joined(separator: " · ")
            }
            return AppLocalized("Not authenticated")
        case .openRouter:
            if OpenRouterOAuthManager.shared.isAuthenticated(instanceId: instance.id) {
                return OpenRouterOAuthManager.shared.maskedToken(instanceId: instance.id) ?? AppLocalized("Authenticated")
            }
            return AppLocalized("Not authenticated")
        case .openAIResponses:
            return AppLocalized("Not applicable") // API key only
        case .xAI:
            if XAIOAuthManager.shared.isAuthenticated(instanceId: instance.id) {
                let parts = [
                    XAIOAuthManager.shared.email(instanceId: instance.id),
                    XAIOAuthManager.shared.accountId(instanceId: instance.id).map { "ID: \(String($0.prefix(8)))..." }
                ].compactMap { $0 }
                return parts.isEmpty ? AppLocalized("Authenticated") : parts.joined(separator: " · ")
            }
            return AppLocalized("Not authenticated")
        case .kimiCode:
            return KimiOAuthManager.shared.isAuthenticated(instanceId: instance.id)
                ? AppLocalized("Authenticated") : AppLocalized("Not authenticated")
        case .githubCopilot:
            return CopilotOAuthManager.shared.isAuthenticated(instanceId: instance.id)
                ? AppLocalized("Authenticated") : AppLocalized("Not authenticated")
        case .workBuddy, .traeCN:
            return SubscriptionOAuthManager.shared.accountLabel(instanceId: instance.id, type: instance.providerType)
                ?? AppLocalized("Authenticated")
        case .unsupported:
            return AppLocalized("Unsupported in this app version")
        }
    }

    private func oauthSignInLabel(_ instance: ProviderInstance) -> String {
        switch instance.providerType {
        case .anthropic: return AppLocalized("Sign in with Claude")
        case .gemini: return AppLocalized("Sign in with Google")
        case .openAI: return AppLocalized("Sign in with OpenAI")
        case .antigravity: return AppLocalized("Sign in with Google")
        case .openRouter: return AppLocalized("Sign in with OpenRouter")
        case .openAIResponses: return AppLocalized("Sign In")
        case .xAI: return AppLocalized("Sign in with xAI")
        case .kimiCode: return AppLocalized("Sign in with Kimi Code")
        case .githubCopilot: return AppLocalized("Sign in with GitHub")
        case .workBuddy: return AppLocalized("使用 WorkBuddy 国内账号登录")
        case .traeCN: return AppLocalized("使用 Trae 国内版账号登录")
        case .unsupported: return AppLocalized("Sign In")
        }
    }

    private func oauthLogin(_ instance: ProviderInstance) async {
        do {
            switch instance.providerType {
            case .anthropic: try await ClaudeOAuthManager.shared.login(instanceId: instance.id)
            case .gemini: try await GeminiOAuthManager.shared.login(instanceId: instance.id)
            case .openAI: try await CodexOAuthManager.shared.login(instanceId: instance.id)
            case .antigravity: try await AntigravityOAuthManager.shared.login(instanceId: instance.id)
            case .openRouter: try await OpenRouterOAuthManager.shared.login(instanceId: instance.id)
            case .openAIResponses: break
            case .xAI: try await XAIOAuthManager.shared.login(instanceId: instance.id)
            case .kimiCode: break // device-code flow runs in KimiDeviceLoginSheet
            case .githubCopilot: break // device-code flow runs in CopilotDeviceLoginSheet
            case .workBuddy, .traeCN: return // SubscriptionLoginSheet owns login and successful refresh
            case .unsupported: break
            }
            // [T-provider-oauth-model-discovery] Reconcile models on a
            // SUCCESSFUL sign-in here too, not only when the instance is first
            // added (GH#265).
            //
            // This is the same moment for an existing instance that
            // `addInstance` is for a new one: credentials just became valid, so
            // the model list can be checked against the vendor for the first
            // time — or for the first time since it expired. Re-authenticating
            // is also exactly what a user does when a provider has been sitting
            // unused for a while, which is when its catalog is most likely to
            // have moved on.
            //
            // Only reached when `login` did not throw, so a cancelled or failed
            // sign-in changes nothing. Failure inside the refresh is contained:
            // `refreshModels` logs and returns, leaving the existing entries.
            if instance.providerType.oauthSupportsModelDiscovery {
                await store.refreshModels(for: instance)
            }
        } catch {
            await MainActor.run {
                fetchError = FriendlyErrorText.sanitize(error) ?? AppLocalized("供应商返回了无法识别的错误")
            }
        }
    }

    private func oauthLogout(_ instance: ProviderInstance) {
        switch instance.providerType {
        case .anthropic: ClaudeOAuthManager.shared.logout(instanceId: instance.id)
        case .gemini: GeminiOAuthManager.shared.logout(instanceId: instance.id)
        case .openAI: CodexOAuthManager.shared.logout(instanceId: instance.id)
        case .antigravity: AntigravityOAuthManager.shared.logout(instanceId: instance.id)
        case .openRouter: OpenRouterOAuthManager.shared.logout(instanceId: instance.id)
        case .openAIResponses: break // API key only
        case .xAI: XAIOAuthManager.shared.logout(instanceId: instance.id)
        case .kimiCode: KimiOAuthManager.shared.logout(instanceId: instance.id)
        case .githubCopilot: CopilotOAuthManager.shared.logout(instanceId: instance.id)
        case .workBuddy, .traeCN:
            SubscriptionOAuthManager.shared.cancelLogin(instanceId: instance.id)
            SubscriptionOAuthManager.shared.logout(instanceId: instance.id)
        case .unsupported: break
        }
    }

    private func oauthCopyToken(_ instance: ProviderInstance) async {
        let token: String?
        switch instance.providerType {
        case .anthropic:
            token = try? await ClaudeOAuthManager.shared.validAccessToken(instanceId: instance.id)
        case .gemini:
            token = try? await GeminiOAuthManager.shared.validAccessToken(instanceId: instance.id)
        case .openAI:
            token = try? await CodexOAuthManager.shared.validAccessToken(instanceId: instance.id)
        case .antigravity:
            token = try? await AntigravityOAuthManager.shared.validAccessToken(instanceId: instance.id)
        case .openRouter:
            token = ProviderKeychainHelper.loadAPIKey(instanceId: instance.id)
        case .openAIResponses:
            token = nil
        case .xAI:
            token = try? await XAIOAuthManager.shared.validAccessToken(instanceId: instance.id)
        case .kimiCode:
            token = try? await KimiOAuthManager.shared.validAccessToken(instanceId: instance.id)
        case .githubCopilot:
            token = try? await CopilotOAuthManager.shared.validSessionToken(instanceId: instance.id)
        case .workBuddy, .traeCN:
            token = nil // never refresh/read/copy a subscription bearer into the pasteboard
        case .unsupported:
            token = nil
        }
        guard let token, !token.isEmpty else { return }
        await MainActor.run { UIPasteboard.general.string = token }
    }

    // MARK: - Helpers

    private func keyPlaceholder(_ type: ProviderType) -> String {
        switch type {
        case .anthropic: return "sk-ant-..."
        case .gemini: return "Gemini API Key..."
        case .openAI: return "sk-..."
        case .xAI: return "xai-..."
        case .kimiCode: return "" // OAuth only
        case .githubCopilot: return "" // OAuth only
        case .workBuddy, .traeCN: return "" // browser OAuth only
        case .antigravity: return "API Key..."
        case .openRouter: return "sk-or-..."
        case .openAIResponses: return "sk-..."
        case .unsupported: return ""
        }
    }

    private func saveLabel(_ instance: ProviderInstance) {
        let trimmed = editingLabel.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed != instance.label else { return }
        var updated = instance
        updated.label = trimmed
        store.updateInstance(updated)
    }

    private func saveCustomBaseURL(_ instance: ProviderInstance) {
        guard !instance.providerType.isDomesticSubscription else { return }
        let current = instance.customBaseURL ?? ""
        let trimmed = editingCustomBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != current else { return }
        var updated = instance
        updated.customBaseURL = trimmed.isEmpty ? nil : trimmed
        store.updateInstance(updated)
    }

    private func maskKey(_ key: String) -> String {
        guard key.count > 8 else { return "••••" }
        let prefixLen = min(key.count / 4, 10)
        let suffixLen = min(key.count / 4, 6)
        return String(key.prefix(prefixLen)) + "..." + String(key.suffix(suffixLen))
    }
}

// MARK: - Add Custom Model Sheet

struct AddCustomModelSheet: View {
    @State private var formatEvidence = ProviderFormatEvidence()
    let instanceId: String
    @ObservedObject private var store = ProviderConfigStore.shared
    @Environment(\.dismiss) private var dismiss

    @State private var modelId = ""
    @State private var displayName = ""
    @State private var imageInput = false
    @State private var audioInput = false
    @State private var videoInput = false
    @State private var pdfInput = false
    @State private var imageOutput = false
    @State private var audioOutput = false
    @State private var contextWindowText = ""
    @State private var supportsThinking = false
    @State private var duplicateError: String?

    private var instance: ProviderInstance? { store.instance(for: instanceId) }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    TextField("Model ID (e.g. claude-3-opus-latest)", text: $modelId)
                        .font(.system(.subheadline, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onChange(of: modelId) { _ in duplicateError = nil }
                    if let instance, ProviderFormatEvidence.supports(instance) {
                        Text(verbatim: formatEvidence.label(modelId, instance: instance, revision: store.authRevision))
                            .font(.caption).foregroundStyle(.secondary)
                            .modifier(FormatEvidenceLoader(instance: instance, value: $formatEvidence))
                    }

                    TextField("Display name (optional)", text: $displayName)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("Model")
                } footer: {
                    if let duplicateError {
                        Text(duplicateError)
                            .foregroundColor(.red)
                    } else {
                        Text("Leave display name empty to use the model ID.")
                    }
                }

                Section {
                    HStack {
                        Text(AppLocalized("Context Window"))
                        Spacer()
                        TextField("128000", text: $contextWindowText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .frame(maxWidth: 120)
                    }
                    Toggle(AppLocalized("Thinking"), isOn: $supportsThinking)
                } header: {
                    Text(AppLocalized("Capabilities"))
                } footer: {
                    Text(AppLocalized("Context window size in tokens. Leave empty for default."))
                }

                Section {
                    Toggle("Image input", isOn: $imageInput)
                    Toggle("PDF input", isOn: $pdfInput)
                    Toggle("Audio input", isOn: $audioInput)
                    Toggle("Video input", isOn: $videoInput)
                } header: {
                    Text("Input Modality")
                } footer: {
                    Text("Text input is always supported. Disable modalities the model doesn't actually support to prevent sending unsupported attachments.")
                }

                Section {
                    Toggle("Image output", isOn: $imageOutput)
                    Toggle("Audio output", isOn: $audioOutput)
                } header: {
                    Text("Output Modality")
                } footer: {
                    Text("Enable for models that generate images (e.g. gpt-image-1, dall-e-3, flux) or audio (e.g. TTS models). Text output is always enabled.")
                }
            }
            .navigationTitle("Add Custom Model")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Add") { addModel() }
                        .font(.body.weight(.semibold))
                        .disabled(modelId.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .onAppear { initializeModalityFromProvider() }
        }
    }

    private func initializeModalityFromProvider() {
        guard let instance else { return }
        let defaultModality = instance.providerType.defaultModality
        imageInput = defaultModality.contains(.imageInput)
        pdfInput = false  // Default off for custom models — most don't support PDF
        audioInput = defaultModality.contains(.audioInput)
        videoInput = defaultModality.contains(.videoInput)
        imageOutput = defaultModality.contains(.imageOutput)
        audioOutput = defaultModality.contains(.audioOutput)
    }

    private func addModel() {
        guard let instance else { return }
        let trimmedId = modelId.trimmingCharacters(in: .whitespaces)
        guard !trimmedId.isEmpty else { return }
        // [T-custom-model-name-trailing-space] The DISPLAY NAME keeps the user's
        // spacing verbatim; only a whitespace-ONLY entry collapses to empty (which
        // then falls back to the id downstream, as before).
        //
        // The model ID above is still trimmed, deliberately: it goes on the wire as
        // the `model` field, where a stray space is a request failure rather than a
        // styling choice. The display name is pure presentation, so trimming it was
        // overreach — a user naming a model "GPT-5 " (padding it to align with a
        // neighbour, or to mark a variant) had the space silently eaten on save and
        // could never reproduce what they typed.
        let rawName = displayName
        let name = rawName.trimmingCharacters(in: .whitespaces).isEmpty ? "" : rawName

        var modality: ModelModality = [.textInput, .textOutput]
        if imageInput { modality.insert(.imageInput) }
        if pdfInput { modality.insert(.pdfInput) }
        if audioInput { modality.insert(.audioInput) }
        if videoInput { modality.insert(.videoInput) }
        if imageOutput { modality.insert(.imageOutput) }
        if audioOutput { modality.insert(.audioOutput) }

        let parsedContextWindow = Int(contextWindowText.trimmingCharacters(in: .whitespaces))

        // Store the INSTANCE's label, not the protocol type's name: a provider
        // the user labelled "Zhipu AI" but configured over the OpenAI-compatible
        // protocol would otherwise record (and, before the detail row started
        // resolving this live, display) "OpenAI".
        let instanceLabel = instance.label.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = LLMModel(
            id: trimmedId,
            displayName: name.isEmpty ? trimmedId : name,
            provider: instanceLabel.isEmpty ? instance.providerType.displayName : instanceLabel,
            modalityOverride: modality,
            contextWindow: parsedContextWindow,
            supportsReasoning: supportsThinking
        )
        let entry = ModelEntry(providerInstanceId: instance.id, model: model, isCustom: true)
        if store.addEntry(entry) {
            dismiss()
        } else {
            duplicateError = AppLocalized("Model ID \"\(trimmedId)\" already exists.")
        }
    }
}

// MARK: - Model Entry Detail Sheet

struct ModelEntryDetailSheet: View {
    @State private var formatEvidence = ProviderFormatEvidence()
    let entry: ModelEntry
    @ObservedObject private var store = ProviderConfigStore.shared
    @Environment(\.dismiss) private var dismiss

    /// Human-readable owner of this model, resolved from the entry's OWNING
    /// INSTANCE rather than from `entry.model.provider`.
    ///
    /// `LLMModel.provider` is a free-form denormalized string with no single
    /// writer, so what it holds depends on which code path created the model:
    ///   - built-in catalogues write a vendor name ("OpenAI", "Anthropic");
    ///   - the in-app "Add Custom Model" form writes the PROTOCOL type's
    ///     display name, so a provider the user labelled "Zhipu AI" showed
    ///     "OpenAI" — right shape, wrong provider;
    ///   - `models.add` (config / RPC surface) writes the instance UUID, which
    ///     is what surfaced as the reported "A6FC13AE-…" in this row.
    /// Reading it back for display therefore renders whatever that writer
    /// happened to store.
    ///
    /// `entry.providerInstanceId` is the authoritative link (it is half of
    /// `compositeKey`, the cross-device identity), so resolve the live
    /// instance and use its user-facing label. Falls back to the stored
    /// string only when the instance is genuinely gone — better a stale
    /// vendor name than a blank row.
    private var providerDisplayName: String {
        if let instance = store.config.instances.first(where: { $0.id == entry.providerInstanceId }) {
            let label = instance.label.trimmingCharacters(in: .whitespacesAndNewlines)
            return label.isEmpty ? instance.providerType.displayName : label
        }
        return entry.model.provider
    }

    @State private var displayName: String = ""
    @State private var modelId: String = ""
    @State private var isHidden: Bool = false
    @State private var imageInput: Bool = false
    @State private var pdfInput: Bool = false
    @State private var audioInput: Bool = false
    @State private var videoInput: Bool = false
    @State private var imageOutput: Bool = false
    @State private var audioOutput: Bool = false
    @State private var contextWindowText: String = ""
    @State private var supportsThinking: Bool = false
    @State private var maxTokensText: String = ""
    /// [T-ios-model-quick-test] Presents the modality-matched Quick Test sheet.
    @State private var showQuickTest: Bool = false
    @State private var showForceThinkingAlert: Bool = false
    @State private var showResetAlert: Bool = false

    var body: some View {
        NavigationStack {
            List {
                Section("Identity") {
                    HStack {
                        Text("Model ID")
                            .foregroundStyle(.secondary)
                        Spacer()
                        if entry.isCustom {
                            // axis: .vertical lets long IDs wrap so the cursor
                            // stays visible while editing. Single-line +
                            // trailing alignment lost the cursor past the row
                            // edge with no horizontal autoscroll.
                            TextField("model-id", text: $modelId)
                                .font(.system(.body, design: .monospaced))
                                .multilineTextAlignment(.trailing)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        } else {
                            Text(entry.model.id)
                                .font(.system(.body, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }

                    if let owner = store.instance(for: entry.providerInstanceId), ProviderFormatEvidence.supports(owner) {
                        Text(verbatim: formatEvidence.label(entry.isCustom ? modelId : entry.model.id, instance: owner, revision: store.authRevision))
                            .font(.caption).foregroundStyle(.secondary)
                            .modifier(FormatEvidenceLoader(instance: owner, value: $formatEvidence))
                    }

                    HStack {
                        Text("Display Name")
                            .foregroundStyle(.secondary)
                        Spacer()
                        TextField("Display name", text: $displayName)
                            .multilineTextAlignment(.trailing)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }

                    HStack {
                        Text("Provider")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(providerDisplayName)
                            .foregroundStyle(.secondary)
                    }

                    if entry.isCustom {
                        HStack {
                            Text("Type")
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("Custom")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.orange)
                        }
                    }
                }

                if entry.isCustom {
                    Section {
                        HStack {
                            Text(AppLocalized("Context Window"))
                            Spacer()
                            TextField("128000", text: $contextWindowText)
                                .keyboardType(.numberPad)
                                .multilineTextAlignment(.trailing)
                                .frame(maxWidth: 120)
                        }
                        maxTokensField()
                        Toggle(AppLocalized("Thinking"), isOn: $supportsThinking)
                    } header: {
                        Text(AppLocalized("Capabilities"))
                    } footer: {
                        Text(AppLocalized("Context window and max output tokens in tokens. Leave empty for default."))
                    }
                } else {
                    Section {
                        HStack {
                            Text(AppLocalized("Context Window"))
                            Spacer()
                            TextField(
                                "\(entry.baseModel.contextWindowTokens)",
                                text: $contextWindowText
                            )
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .frame(maxWidth: 120)
                        }

                        maxTokensField()

                        HStack {
                            Text(AppLocalized("Thinking"))
                                .foregroundStyle(.secondary)
                            Spacer()
                            if supportsThinking {
                                Label(AppLocalized("Supported"), systemImage: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                                    .labelStyle(.titleAndIcon)
                            } else if entry.baseModel.supportsReasoning == false {
                                Text(AppLocalized("Not Supported"))
                                    .foregroundStyle(.secondary)
                            } else {
                                Text(AppLocalized("Unknown"))
                                    .foregroundStyle(.tertiary)
                                Button(AppLocalized("Force Enable")) {
                                    showForceThinkingAlert = true
                                }
                                .font(.caption)
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }
                        }
                    } header: {
                        Text(AppLocalized("Capabilities"))
                    } footer: {
                        Text(AppLocalized("Leave Context Window empty to use auto-detected value. Leave Max Output Tokens empty to follow the provider default."))
                    }
                }

                Section {
                    Toggle("Hidden", isOn: $isHidden)
                } footer: {
                    Text("Hidden models won't appear in the model picker.")
                }

                Section {
                    Toggle("Image input", isOn: $imageInput)
                    Toggle("PDF input", isOn: $pdfInput)
                    Toggle("Audio input", isOn: $audioInput)
                    Toggle("Video input", isOn: $videoInput)
                } header: {
                    Text("Input Modality")
                } footer: {
                    Text("Text input is always enabled. Configure which additional input modalities this model supports.")
                }

                Section {
                    Toggle("Image output", isOn: $imageOutput)
                    Toggle("Audio output", isOn: $audioOutput)
                } header: {
                    Text("Output Modality")
                } footer: {
                    Text("Enable for models that generate images (e.g. gpt-image-1, dall-e-3, flux) or audio (e.g. TTS models). Text output is always enabled.")
                }

                if !entry.isCustom && !entry.overrides.isEmpty {
                    Section {
                        Button(role: .destructive) {
                            showResetAlert = true
                        } label: {
                            HStack {
                                Image(systemName: "arrow.counterclockwise")
                                Text(AppLocalized("Reset to Default"))
                            }
                        }
                    } footer: {
                        Text(AppLocalized("Clear your customizations and restore the values reported by the provider."))
                    }
                }

                // [T-ios-model-quick-test] Quick Test button at the bottom —
                // standard tinted Section-row style (matches Add Custom Model /
                // Delete Provider), fires a modality-matched smoke test.
                Section {
                    Button {
                        AppLogger(category: "QuickTest").info("[QuickTest] button tapped model=\(entry.model.id)")
                        showQuickTest = true
                    } label: {
                        Label(AppLocalized("Quick Test"), systemImage: "bolt.badge.checkmark")
                    }
                    .buttonStyle(.borderless)
                } footer: {
                    Text(AppLocalized("Run a quick test matching this model's main capability."))
                }
            }
            .navigationTitle("Model Details")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Save") { save() }
                        .font(.body.weight(.semibold))
                }
            }
            .onAppear { loadFromEntry() }
            .sheet(isPresented: $showQuickTest) {
                // [T-quicktest-stale-session] Fresh identity per model — this
                // detail view's entry is fixed, but keep the same pattern as
                // the list-driven sites so a reused sheet identity can never
                // pin a stale TestSession.
                ModelQuickTestSheet(entry: entry)
                    .id(entry.id)
            }
            .alert(
                AppLocalized("Force Enable Thinking"),
                isPresented: $showForceThinkingAlert
            ) {
                Button(AppLocalized("Enable"), role: .destructive) {
                    supportsThinking = true
                }
                Button(AppLocalized("Cancel"), role: .cancel) {}
            } message: {
                Text(AppLocalized("The provider has not declared whether this model supports thinking. Force-enabling may cause errors — you can disable it or retry if needed."))
            }
            .alert(
                AppLocalized("Reset Model Settings"),
                isPresented: $showResetAlert
            ) {
                Button(AppLocalized("Reset"), role: .destructive) {
                    resetToDefault()
                }
                Button(AppLocalized("Cancel"), role: .cancel) {}
            } message: {
                Text(AppLocalized("This will clear all customizations (including force-enabled thinking) and restore the provider's default values."))
            }
        }
    }

    /// Format token count into a human-readable string (e.g. "200K tokens", "1M tokens").
    private static func formatContextWindow(_ tokens: Int) -> String {
        if tokens >= 1_000_000 && tokens % 1_000_000 == 0 {
            return "\(tokens / 1_000_000)M tokens"
        } else if tokens >= 1_000_000 {
            let value = Double(tokens) / 1_000_000.0
            return String(format: "%.1fM tokens", value)
        } else if tokens >= 1_000 {
            return "\(tokens / 1_000)K tokens"
        }
        return "\(tokens) tokens"
    }

    /// Placeholder text for the Max Output Tokens field — shows the API-reported value
    /// if one exists so users know what they'd get by leaving the field empty.
    private var maxTokensPlaceholder: String {
        if let apiMax = entry.baseModel.maxOutputTokens {
            return "\(apiMax)"
        }
        return AppLocalized("Default")
    }

    /// True when the user has typed a value that exceeds the API-reported maximum.
    /// UI-only check: the data layer accepts any value. Only meaningful for non-custom
    /// entries where `baseModel.maxOutputTokens` reflects real API truth.
    private var maxTokensExceedsApiLimit: Bool {
        guard !entry.isCustom,
              let apiMax = entry.baseModel.maxOutputTokens,
              let typed = Int(maxTokensText.trimmingCharacters(in: .whitespaces)) else {
            return false
        }
        return typed > apiMax
    }

    @ViewBuilder
    private func maxTokensField() -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(AppLocalized("Max Output Tokens"))
                Spacer()
                TextField(maxTokensPlaceholder, text: $maxTokensText)
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: 120)
            }
            if maxTokensExceedsApiLimit, let apiMax = entry.baseModel.maxOutputTokens {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                    Text(String(
                        localized: "Above the provider's reported limit of \(apiMax) — the API may reject requests."
                    ))
                }
                .font(.caption)
                .foregroundStyle(.orange)
            }
        }
    }

    private func loadFromEntry() {
        // Show the effective (user-visible) name — this is `baseModel.displayName` overlaid
        // with any existing displayName override.
        displayName = entry.model.displayName
        modelId = entry.baseModel.id
        isHidden = entry.isHidden
        // Use `entry.model` (overrides overlaid on baseModel) so the sheet shows the user's
        // last-saved values for every editable field — modality, contextWindow, supportsReasoning.
        // Reading straight from baseModel hid prior overrides and made the sheet appear to
        // "revert" right after save.
        let effective = entry.model
        let base = entry.baseModel
        let modality = effective.modalityOverride
            ?? base.capabilities.supportedModalities
        imageInput = modality.contains(.imageInput)
        pdfInput = modality.contains(.pdfInput)
        audioInput = modality.contains(.audioInput)
        videoInput = modality.contains(.videoInput)
        imageOutput = modality.contains(.imageOutput)
        audioOutput = modality.contains(.audioOutput)
        if let ctx = effective.contextWindow {
            contextWindowText = "\(ctx)"
        }
        supportsThinking = effective.supportsReasoning ?? false
        // Max tokens text is populated only from the user override — leaving empty
        // means "follow the API/provider default" (shown as placeholder).
        if let mt = entry.overrides.maxOutputTokens {
            maxTokensText = "\(mt)"
        } else {
            maxTokensText = ""
        }
    }

    private func resetToDefault() {
        var cleared = entry
        cleared.overrides = ModelOverrides()
        store.updateEntry(cleared)

        let base = entry.baseModel
        displayName = base.displayName
        supportsThinking = base.supportsReasoning ?? false
        maxTokensText = ""
        if let ctx = base.contextWindow {
            contextWindowText = "\(ctx)"
        } else {
            contextWindowText = ""
        }
        let modality = base.modalityOverride
            ?? base.capabilities.supportedModalities
        imageInput = modality.contains(.imageInput)
        pdfInput = modality.contains(.pdfInput)
        audioInput = modality.contains(.audioInput)
        videoInput = modality.contains(.videoInput)
        imageOutput = modality.contains(.imageOutput)
        audioOutput = modality.contains(.audioOutput)
    }

    private func save() {
        // [T-custom-model-name-trailing-space] Keep the user's spacing verbatim in
        // the display NAME (see addModel for the full reasoning). Only a
        // whitespace-only entry counts as empty, which still falls back to the base
        // model's name at `effectiveTypedName` below. The model ID stays trimmed —
        // it is wire data, not presentation.
        let trimmedName = displayName.trimmingCharacters(in: .whitespaces).isEmpty
            ? "" : displayName
        let trimmedId = modelId.trimmingCharacters(in: .whitespaces)
        let trimmedMaxTokens = maxTokensText.trimmingCharacters(in: .whitespaces)
        let parsedMaxTokens: Int? = trimmedMaxTokens.isEmpty ? nil : Int(trimmedMaxTokens)

        var modality: ModelModality = [.textInput, .textOutput]
        if imageInput { modality.insert(.imageInput) }
        if pdfInput { modality.insert(.pdfInput) }
        if audioInput { modality.insert(.audioInput) }
        if videoInput { modality.insert(.videoInput) }
        if imageOutput { modality.insert(.imageOutput) }
        if audioOutput { modality.insert(.audioOutput) }

        // Every user-edited field flows through `overrides`. baseModel is left as API truth
        // (or, for custom entries, as the user-authored skeleton) and is never updated here.
        // Reason: replaceEntries() runs `withInferredModality()` → models.dev `applyDevData`
        // on EVERY refresh, including the custom-entry path, and that pass overwrites
        // baseModel's contextWindow / maxOutputTokens / supportsReasoning / modality from
        // models.dev whenever the model ID is recognized. Anything written into baseModel
        // by save() therefore survived only until the next refresh hit a known ID. Routing
        // through `overrides` (which replaceEntries preserves verbatim) is the only durable
        // place to put user intent.
        let finalId = entry.isCustom && !trimmedId.isEmpty ? trimmedId : entry.baseModel.id
        let trimmedContextWindow = contextWindowText.trimmingCharacters(in: .whitespaces)
        let typedContextWindow: Int? = trimmedContextWindow.isEmpty ? nil : Int(trimmedContextWindow)

        let updatedBaseModel = LLMModel(
            id: finalId,
            displayName: entry.baseModel.displayName,
            provider: entry.baseModel.provider,
            modalityOverride: entry.baseModel.modalityOverride,
            contextWindow: entry.baseModel.contextWindow,
            maxOutputTokens: entry.baseModel.maxOutputTokens,
            supportsReasoning: entry.baseModel.supportsReasoning,
            interleavedReasoningField: entry.baseModel.interleavedReasoningField
        )

        // Build overrides.
        //
        // [T-model-override-silent-drop] Record a field when the USER FILLED IT IN,
        // not when it happens to differ from today's API value.
        //
        // The old rule compared the typed value against `entry.baseModel`, while the
        // sheet LOADS from `entry.model` (= overrides overlaid on baseModel). That
        // asymmetry silently discards intent: a user who types a number equal to the
        // current auto-detected value writes no override at all, so the next refresh
        // that moves the vendor value simply shows the new one through. Reproduced on
        // device: typing 1000000 into a field whose auto value was already 1000000 and
        // pressing Save left `overrides.contextWindow` null.
        //
        // "Equal to the current auto value" and "has no opinion" are not the same
        // thing. The UI already states the real rule — "leave empty to use the
        // auto-detected value" — so EMPTY is the way back to auto, and a filled field
        // is a choice that must persist. baseModel stays API truth either way (see the
        // comment above): overrides is the only place a refresh preserves verbatim.
        var newOverrides = ModelOverrides()

        let effectiveTypedName = trimmedName.isEmpty ? updatedBaseModel.displayName : trimmedName
        if effectiveTypedName != updatedBaseModel.displayName {
            newOverrides.displayName = effectiveTypedName
        }

        newOverrides.maxOutputTokens = parsedMaxTokens

        // All three fields below are loaded from `effective` (see loadFromEntry) and so
        // must be recorded against what the sheet SHOWED, never against baseModel.
        //
        // Toggles have no empty state, so "the user filled it in" is not expressible for
        // them; what IS expressible is "this still differs from the API's own value".
        // Compare against the value the sheet displayed — i.e. keep an existing override
        // alive when the vendor later catches up to it, instead of silently dropping it.
        // Worked example of the old behaviour: base=false + override=true, a refresh sets
        // base=true, the user re-saves unchanged, `true == true` clears the override, and
        // a later vendor flip back to false loses the user's choice entirely.
        let baselineModality = entry.model.modalityOverride
            ?? entry.baseModel.capabilities.supportedModalities
        if modality != baselineModality || entry.overrides.modalityOverride != nil {
            newOverrides.modalityOverride = modality
        }

        // Filled → record it, even when equal to the current auto value. Empty → nil,
        // which is the documented way back to auto-detection.
        newOverrides.contextWindow = typedContextWindow

        let baselineThinking = entry.model.supportsReasoning ?? false
        if supportsThinking != baselineThinking || entry.overrides.supportsReasoning != nil {
            newOverrides.supportsReasoning = supportsThinking
        }

        let updatedEntry = ModelEntry(
            uuid: entry.uuid,
            providerInstanceId: entry.providerInstanceId,
            model: updatedBaseModel,
            overrides: newOverrides,
            isCustom: entry.isCustom,
            isHidden: isHidden,
            userModifiedAt: newOverrides.isEmpty && !isHidden ? nil : Date()
        )
        store.updateEntry(updatedEntry)
        dismiss()
    }
}

// MARK: - Share Sheet

private struct ProviderShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}


// MARK: - [T-turn-cost-site-pricing] Per-provider rate

/// Exchange rate lives with the provider that bills in USD, not in the global
/// Appearance page. Most sites publish their own rate; this is only an override
/// for the ones that do not, or whose published rate is stale.
private struct RateOverrideSheet: View {
    let instanceId: String
    let siteRate: Double?
    @ObservedObject private var pricing = ProviderPricingService.shared
    @ObservedObject private var store = ProviderConfigStore.shared
    @Environment(\.dismiss) private var dismiss
    @AppStorage(TurnCost.rateKey) private var globalRate: Double = 7.3
    @State private var text = ""
    @State private var selectedModelId = ""
    @State private var inputPrice = ""
    @State private var outputPrice = ""
    @State private var manualEdited = false
    @State private var manualError: String?
    @State private var pricingRefreshing = false
    @State private var pricingMessage: String?
    @State private var currencyChoice = "CNY"
    @State private var customCode = ""
    @State private var customRateText = ""
    @State private var customError: String?
    @State private var rateSource = "auto"
    @State private var rateError: String?

    private var entries: [ModelEntry] {
        store.entries(for: instanceId).filter { !$0.isHidden }
    }

    private var instance: ProviderInstance? {
        store.instance(for: instanceId)
    }

    private var currencyBinding: Binding<String> {
        Binding(
            get: { currencyChoice },
            set: { newValue in
                currencyChoice = newValue
                customError = nil
                if newValue == "CUSTOM" {
                    if customCode.isEmpty { customCode = "EUR" }
                    if customRateText.isEmpty { customRateText = "1.0" }
                } else {
                    pricing.setDisplayCurrency(instanceId: instanceId, currency: newValue)
                    customCode = ""
                    customRateText = ""
                }
            })
    }

    var body: some View {
        NavigationView {
            Form {
                Section {
                    HStack {
                        Text("站点汇率")
                        Spacer()
                        Text(siteRate.map { String(format: "%.2f", $0) } ?? "未提供")
                            .foregroundStyle(.secondary)
                    }
                    HStack(spacing: 8) {
                        Text("汇率来源")
                        Spacer()
                        Picker("汇率来源", selection: $rateSource) {
                            Text("站点/默认").tag("auto")
                            Text("手动").tag("manual")
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 190)
                    }
                    if rateSource == "manual" {
                        HStack(spacing: 6) {
                            Text("自定义汇率")
                            Spacer()
                            Text("1 美元 =")
                                .foregroundStyle(.secondary)
                            TextField("7.30", text: $text)
                                .keyboardType(.decimalPad)
                                .multilineTextAlignment(.trailing)
                                .frame(maxWidth: 92)
                            Text("人民币")
                                .foregroundStyle(.secondary)
                        }
                        if let rateError {
                            Text(rateError).font(.caption).foregroundStyle(.red)
                        }
                    }
                    // Three inline choices; no second page. CUSTOM exposes a
                    // code + units-per-USD field so EUR/JPY/... work without
                    // a built-in symbol table.
                    Picker("显示币种", selection: currencyBinding) {
                        Text("人民币（¥）").tag("CNY")
                        Text("美元（$）").tag("USD")
                        Text("自定义").tag("CUSTOM")
                    }
                    .pickerStyle(.segmented)

                    if currencyChoice == "CUSTOM" {
                        HStack(spacing: 6) {
                            Text("币种代码")
                            Spacer()
                            TextField("例如 EUR", text: $customCode)
                                .textInputAutocapitalization(.characters)
                                .autocorrectionDisabled()
                                .multilineTextAlignment(.trailing)
                                .frame(maxWidth: 110)
                        }
                        HStack(spacing: 6) {
                            Text("1 美元 =")
                                .foregroundStyle(.secondary)
                            TextField("例如 0.92", text: $customRateText)
                                .keyboardType(.decimalPad)
                                .multilineTextAlignment(.trailing)
                            Text(customCode.isEmpty ? "自定义单位" : customCode.uppercased())
                                .foregroundStyle(.secondary)
                        }
                        if let customError {
                            Text(customError).font(.caption).foregroundStyle(.red)
                        }
                    }

                    HStack(spacing: 8) {
                        Text("默认汇率")
                        Text("全局")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        TextField("6.67", value: $globalRate, format: .number)
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.decimalPad)
                    }
                } header: {
                    Text("汇率")
                } footer: {
                    Text("只影响这个供应商的显示；汇率来源选「站点/默认」时，优先站点汇率，再退回上面的全局默认。")
                }

                Section {
                    Picker("模型", selection: $selectedModelId) {
                        ForEach(entries, id: \.baseModel.id) { entry in
                            Text(entry.model.displayName).tag(entry.baseModel.id)
                        }
                    }
                    TextField("输入价，例如 3.00", text: Binding(
                        get: { inputPrice },
                        set: { inputPrice = $0; manualEdited = true }
                    ))
                    .keyboardType(.decimalPad)
                    .multilineTextAlignment(.trailing)
                    TextField("输出价，例如 15.00", text: Binding(
                        get: { outputPrice },
                        set: { outputPrice = $0; manualEdited = true }
                    ))
                    .keyboardType(.decimalPad)
                    .multilineTextAlignment(.trailing)
                    Button(role: .destructive) {
                        pricing.setManualPrice(instanceId: instanceId, modelId: selectedModelId,
                                               input: nil, output: nil)
                        inputPrice = ""
                        outputPrice = ""
                        manualEdited = false
                        manualError = nil
                    } label: {
                        Text("清除这个模型的手动价")
                    }
                    .disabled(selectedModelId.isEmpty)
                    if let manualError {
                        Text(manualError).font(.caption).foregroundStyle(.red)
                    }
                } header: {
                    Text("手动补价（可选，每百万 token 美元价）")
                } footer: {
                    Text("只给实际使用的模型填；填了会优先于站点定价。不填就跟随站点价或官方目录价。")
                }

                Section {
                    if pricing.summary(for: instanceId) == nil {
                        Text("未读取站点定价")
                            .foregroundStyle(.secondary)
                    }
                    Button {
                        guard let instance = instance else { return }
                        pricingRefreshing = true
                        pricingMessage = nil
                        Task {
                            do {
                                _ = try await pricing.refresh(for: instance)
                                await MainActor.run {
                                    pricingRefreshing = false
                                    pricingMessage = AppLocalized("已读取")
                                }
                            } catch {
                                await MainActor.run {
                                    pricingRefreshing = false
                                    pricingMessage = error.localizedDescription
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 8) {
                            if pricingRefreshing { ProgressView().controlSize(.small) }
                            Text(pricingRefreshing ? AppLocalized("读取中…") : AppLocalized("从站点读取定价"))
                        }
                    }
                    .disabled(pricingRefreshing || instance == nil)
                    if let pricingMessage {
                        Text(pricingMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("费用")
                } footer: {
                    Text("自动读取站点的 /api/pricing；读不到时使用官方目录价估算。")
                }

            }
            .navigationTitle(Text("供应商汇率"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        if manualEdited {
                            let i = Double(inputPrice.trimmingCharacters(in: .whitespacesAndNewlines))
                            let o = Double(outputPrice.trimmingCharacters(in: .whitespacesAndNewlines))
                            guard let i, let o, i > 0, o > 0 else {
                                manualError = "手动补价需要同时填写有效的输入价和输出价。"
                                return
                            }
                            pricing.setManualPrice(instanceId: instanceId, modelId: selectedModelId,
                                                   input: i, output: o)
                        }
                        if currencyChoice == "CUSTOM" {
                            let code = customCode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                            let rate = Double(customRateText.trimmingCharacters(in: .whitespacesAndNewlines))
                            guard code.count >= 2, code.count <= 8,
                                  code.unicodeScalars.allSatisfy({ CharacterSet.uppercaseLetters.contains($0) }) else {
                                customError = "币种代码用 2–8 个英文字母，例如 EUR。"
                                return
                            }
                            guard let rate, rate > 0 else {
                                customError = "请填写大于 0 的汇率，例如 0.92。"
                                return
                            }
                            pricing.setCustomCurrency(instanceId: instanceId, code: code, rate: rate)
                        } else {
                            pricing.setCustomCurrency(instanceId: instanceId, code: nil, rate: nil)
                        }
                        if rateSource == "manual" {
                            let rate = Double(text.trimmingCharacters(in: .whitespacesAndNewlines))
                            guard let rate, rate > 0 else {
                                rateError = "请填写大于 0 的汇率，例如 7.30。"
                                return
                            }
                            pricing.setRateOverride(instanceId: instanceId, rate: rate)
                        } else {
                            pricing.setRateOverride(instanceId: instanceId, rate: nil)
                        }
                        dismiss()
                    }
                }
            }
            .onAppear {
                if let override = pricing.rateOverride(instanceId: instanceId) {
                    text = String(format: "%.2f", override)
                    rateSource = "manual"
                } else if let siteRate {
                    text = String(format: "%.2f", siteRate)
                } else {
                    text = String(format: "%.2f", TurnCost.usdToCny)
                    rateSource = "auto"
                }
                if let custom = pricing.customCurrency(instanceId: instanceId) {
                    currencyChoice = "CUSTOM"
                    customCode = custom
                    customRateText = pricing.customRate(instanceId: instanceId).map {
                        String(format: "%.4f", $0)
                    } ?? ""
                } else {
                    currencyChoice = pricing.displayCurrency(instanceId: instanceId)
                }
                selectedModelId = entries.first?.baseModel.id ?? ""
                loadManualFields()
            }
            .onChange(of: selectedModelId) { _ in
                manualEdited = false
                manualError = nil
                loadManualFields()
            }
        }
    }

    private func loadManualFields() {
        guard !selectedModelId.isEmpty else { return }
        if let manual = pricing.manualPrice(instanceId: instanceId, modelId: selectedModelId) {
            inputPrice = manual.input.map { String(format: "%.2f", $0) } ?? ""
            outputPrice = manual.output.map { String(format: "%.2f", $0) } ?? ""
        } else if let site = pricing.price(instanceId: instanceId, modelId: selectedModelId) {
            inputPrice = site.input.map { String(format: "%.2f", $0) } ?? ""
            outputPrice = site.output.map { String(format: "%.2f", $0) } ?? ""
        } else {
            inputPrice = ""
            outputPrice = ""
        }
        manualEdited = false
    }
}

// MARK: - [T-quota-perkey-token] Per-key access token

/// Access-token editor for ONE key of a provider.
///
/// The instance-wide 访问令牌 row already exists and stays as the shared
/// default. This sheet is for the case that made it insufficient: two keys from
/// two different site accounts under one provider. `/api/user/self` returns the
/// ACCOUNT's balance, so each account needs its own token — with a shared one
/// the second key's row showed the first account's number.
///
/// Tokens are Keychain-only, local, and never synced: they are full read access
/// to the billing side of that account.
private struct KeyQuotaTokenSheet: View {
    let instanceId: String
    let row: ProviderQuotaService.KeyQuota
    var onDismiss: () -> Void

    @State private var token: String = ""
    @State private var userID: String = ""
    @State private var loaded = false

    private var trimmed: String {
        token.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 10) {
                        Text(row.title)
                            .font(.system(size: 15, weight: .semibold))
                        Spacer()
                        Text(row.masked)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text(AppLocalized("Key"))
                } footer: {
                    Text(AppLocalized("这个令牌只用来查这一把 Key 的余额。"))
                }

                Section {
                    TextField(AppLocalized("可选"), text: $token)
                        // Not a password: it is a long-lived read credential,
                        // and AutoFill offering to store it as an account
                        // password is the behaviour issue #364 fixed elsewhere.
                        .textContentType(.oneTimeCode)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.system(.body, design: .monospaced))
                } header: {
                    Text(AppLocalized("访问令牌"))
                } footer: {
                    Text(AppLocalized("同一个账号下的多把 Key 共用一个令牌；不同账号各填各的。不填则回退到以前保存的通用令牌（如果有）。"))
                }

                Section {
                    TextField(AppLocalized("可选"), text: $userID)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.system(.body, design: .monospaced))
                } header: {
                    Text(AppLocalized("用户 ID"))
                } footer: {
                    Text(AppLocalized("按站点后台显示填，数字、字母或中文都可以；不同账号各填各的。不填则用以前保存的通用用户 ID（如果有）。"))
                }

                if !trimmed.isEmpty {
                    Section {
                        Button(role: .destructive) {
                            ProviderKeychainHelper.saveQuotaAccessToken("", instanceId: instanceId, keyId: row.id)
                            if row.isMain {
                                ProviderKeychainHelper.deleteQuotaAccessToken(instanceId: instanceId)
                            }
                            token = ""
                            onDismiss()
                        } label: {
                            Text(AppLocalized("清除这把 Key 的令牌"))
                        }
                    }
                }
            }
            .navigationTitle(AppLocalized("Key 凭据"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLocalized("Cancel")) { onDismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(AppLocalized("Save")) {
                        ProviderKeychainHelper.saveQuotaAccessToken(trimmed, instanceId: instanceId, keyId: row.id)
                        ProviderQuotaService.setUserID(userID, instanceId: instanceId, keyId: row.id)
                        if trimmed.isEmpty, row.isMain {
                            ProviderKeychainHelper.deleteQuotaAccessToken(instanceId: instanceId)
                        }
                        if userID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, row.isMain {
                            ProviderQuotaService.setUserID("", instanceId: instanceId)
                        }
                        onDismiss()
                    }
                }
            }
            .onAppear {
                guard !loaded else { return }
                loaded = true
                token = ProviderKeychainHelper.loadQuotaAccessToken(instanceId: instanceId, keyId: row.id)
                    ?? ProviderKeychainHelper.loadQuotaAccessToken(instanceId: instanceId)
                    ?? ""
                userID = ProviderQuotaService.userID(instanceId: instanceId, keyId: row.id) ?? ""
            }
        }
    }
}


private struct ProviderFormatEvidence: Equatable {
    var owner = ""
    var revision: UInt = 0
    var verified = [String:String]()
    var declared = [String:String]()
    @MainActor func label(_ model: String, instance: ProviderInstance, revision: UInt) -> String {
        let id = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if owner == ProviderChatAPI.instanceConfiguration(instance), revision == self.revision, !id.isEmpty {
            if let value = verified[id] { return value }
            switch declared[id] {
            case "both": return "供应商声明：Chat 和 Responses"
            case "responses": return "供应商声明：Responses API"
            case "chatCompletions": return "供应商声明：Chat Completions"
            default: break
            }
        }
        if let endpoint = ChatEndpointCatalog.endpoint(instance.effectiveCustomBaseURL ?? "") {
            return endpoint == .responses ? "地址指向 Responses API" : "地址指向 Chat Completions"
        }
        return "待验证：未读取到接口声明"
    }
    static func supports(_ instance: ProviderInstance) -> Bool {
        ProviderChatFormatSelection.supports(instance) && instance.effectiveCustomBaseURL != nil
            && !instance.azureMode && !instance.codexClientMask && !instance.isOpenCodeChannel
    }
}

@MainActor private struct FormatEvidenceLoader: ViewModifier {
    let instance: ProviderInstance
    @ObservedObject private var store = ProviderConfigStore.shared
    @Binding var value: ProviderFormatEvidence
    @State private var change = 0
    init(instance: ProviderInstance, value: Binding<ProviderFormatEvidence>) {
        self.instance = instance; self._value = value
    }
    func body(content: Content) -> some View {
        let revision = store.authRevision
        let identity = ProviderChatAPI.instanceConfiguration(instance)
        return content
            .onReceive(NotificationCenter.default.publisher(for: ChatEndpointCatalog.didChange)) { _ in change &+= 1 }
            .onReceive(NotificationCenter.default.publisher(for: ProviderChatAPIHistory.didChange)) { _ in change &+= 1 }
            .task(id: "\(identity).\(revision).\(change)") {
                guard ProviderFormatEvidence.supports(instance), let base = instance.effectiveCustomBaseURL else { return }
                let manager = ProviderMultiKeyManager.shared
                guard let snapshot = await manager.currentCredentialSnapshotAsync(for: instance.id) else { return }
                let key = await manager.primaryKeyAsync(for: instance.id) ?? ""
                let id = ChatEndpointCatalog.catalogID(base: base, appendV1: instance.appendV1Suffix, key: key,
                    userAgent: instance.supportsCustomUserAgent ? instance.effectiveCustomUserAgent : nil)
                let hints = await Task.detached(priority: .utility) { ChatEndpointCatalog.hints(id: id) }.value
                guard !Task.isCancelled, revision == store.authRevision,
                      store.instance(for: instance.id) == instance,
                      manager.isCurrentCredentialSnapshot(snapshot, for: instance.id) else { return }
                let credentials = Set(snapshot.keys.map { ProviderChatAPI.fingerprint($0) })
                let labels = ProviderChatAPIHistory.shared.verifiedLabels(instanceID: instance.id,
                    configuration: identity, credentials: credentials)
                value = ProviderFormatEvidence(owner: identity, revision: revision, verified: labels, declared: hints)
            }
    }
}
