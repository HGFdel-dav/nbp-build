import SwiftUI
import AVFoundation
import Combine

private let pickerLog = AppLogger(category: "UnifiedPicker")

// MARK: - Virtual System Voice Entries

extension ModelEntry {
    /// System ASR — Online (server-based / cloud). Higher accuracy + more languages,
    /// but needs network, caps at 1 min / request and 1000 requests/hour per device,
    /// and uploads audio to Apple. `system-asr` (no suffix) kept as the legacy /
    /// default id so old selections still resolve.
    static let systemASROnline = ModelEntry(
        uuid: "system-asr-online",
        providerInstanceId: SystemVoiceProvider.builtinProviderId,
        model: LLMModel(
            id: "system-asr-online",
            displayName: AppLocalized("System Recognition (Online)", comment: "Built-in cloud ASR option"),
            provider: "system",
            modalityOverride: [.audioInput]
        ),
        isHidden: true
    )
    /// System ASR — Offline (on-device). Fully offline, no time/rate limits, audio
    /// stays on device, and the recognition-language switch actually matters
    /// (on-device is monolingual per locale). Falls back to Online when the chosen
    /// language has no on-device model.
    static let systemASROffline = ModelEntry(
        uuid: "system-asr-offline",
        providerInstanceId: SystemVoiceProvider.builtinProviderId,
        model: LLMModel(
            id: "system-asr-offline",
            displayName: AppLocalized("System Recognition (Offline)", comment: "Built-in on-device ASR option"),
            provider: "system",
            modalityOverride: [.audioInput]
        ),
        isHidden: true
    )
    /// Legacy/default ASR entry (maps to Offline-preferred behavior). Retained so
    /// existing "…/system-asr" references and the bare sentinel keep resolving.
    static let systemASR = ModelEntry(
        uuid: "system-asr",
        providerInstanceId: SystemVoiceProvider.builtinProviderId,
        model: LLMModel(
            id: "system-asr",
            displayName: AppLocalized("System Speech Recognition", comment: "Built-in ASR option"),
            provider: "system",
            modalityOverride: [.audioInput]
        ),
        isHidden: true
    )
    static let systemTTS = ModelEntry(
        uuid: "system-tts",
        providerInstanceId: SystemVoiceProvider.builtinProviderId,
        model: LLMModel(
            id: "system-tts",
            displayName: AppLocalized("System Voice (Auto)", comment: "Built-in TTS auto-by-language option"),
            provider: "system",
            modalityOverride: [.audioOutput]
        ),
        isHidden: true
    )

    /// One selectable ModelEntry per filtered Apple TTS voice (Stage 1). The
    /// entry id is the composite "<sentinel>/<voice.identifier>" so selection is
    /// preserved through VoiceSelectionStore and resolved back to a concrete
    /// AVSpeechSynthesisVoice at synthesis time. The always-present "System Voice
    /// (Auto)" default (`.systemTTS`) leads the list for by-language auto-select.
    @MainActor
    static func systemTTSVoiceEntries() -> [ModelEntry] {
        // providerInstanceId = the bare sentinel keeps isSystemEntry(...) true;
        // model.id = the voice identifier makes ModelEntry.id (= "{provider}/{model.id}")
        // the composite "<sentinel>/<voice.identifier>" the resolver reads back.
        SystemVoiceCatalog.ttsModels().map { model in
            ModelEntry(
                providerInstanceId: SystemVoiceProvider.builtinProviderId,
                model: model,
                isHidden: true
            )
        }
    }
}

// MARK: - ModelPickerConfig

struct ModelPickerConfig {
    var title: LocalizedStringKey = "Select Model"
    var mode: Mode = .single

    var explicitPreferModality: [ModelModality]?

    var groupScope: GroupScope = .all

    var candidateFilter: ((ModelEntry) -> Bool)?
    var isDisabled: ((ModelEntry) -> Bool)?
    var existingIds: (@MainActor () -> Set<String>)?
    var headerNote: String?
    var showGroups: Bool = true
    var showCreateGroup: Bool = false
    var createGroupDirection: VoiceDirection?
    var dismissOnSelect: Bool = true
    var useSessionDisplaySnapshots = false

    /// [T-picker-provider-recency] 这个选择器属于哪个会话。用来按会话记住
    /// "上次用的是哪个供应商"，把那一整段排到最前；不同会话互不影响。
    var sessionId: String?
    var currentEntryId: (@MainActor () -> String?)?
    var currentGroupId: (@MainActor () -> String?)?

    var onSelect: (@MainActor (ModelEntry) -> Void)?
    var onSelectGroup: (@MainActor (ModelGroup) -> Void)?
    /// Tap on a member row inside an expanded group. Receives the parent group so
    /// the caller can keep the group binding (pin the entry within the group's
    /// strategy) instead of downgrading to a direct-entry binding. Falls back to
    /// `onSelect` when nil.
    var onSelectInGroup: (@MainActor (ModelEntry, ModelGroup) -> Void)?
    var onAddMulti: (@MainActor (Set<String>) -> Void)?

    enum Mode { case single, multi }
    enum GroupScope {
        case all
        case single(String?)
        case none
    }

    @MainActor
    var effectivePreferModality: [ModelModality]? {
        if let explicit = explicitPreferModality { return explicit }
        guard case .single(let groupId) = groupScope, let gid = groupId else { return nil }
        let store = ProviderConfigStore.shared
        if gid == store.voiceInputGroupId  { return [.audioInput] }
        if gid == store.voiceOutputGroupId { return [.audioOutput] }
        // [T-ios-vision-group #182] Adding models to the Vision Group surfaces
        // image-capable models first — a text-only member there would be dead
        // weight the resolver silently filters out.
        if gid == store.visionGroupId      { return [.imageInput] }
        return nil
    }

    // MARK: - Factory Methods

    /// Whether `model` can serve the voice direction: dedicated voice model OR
    /// multimodal with the required audio modality (chat-based transcription).
    /// A catalog-tagged OpenRouter model is judged by its voice role
    /// ([T-openrouter-voice-catalog]); everything else keeps the audio-bit rule.
    private static func canServe(_ model: LLMModel, direction: VoiceDirection) -> Bool {
        direction == .input ? model.isVoiceInputCandidate : model.isVoiceOutputCandidate
    }

    @MainActor
    static func voiceInput() -> ModelPickerConfig {
        let store = ProviderConfigStore.shared
        let selection = VoiceSelectionStore.shared
        return ModelPickerConfig(
            title: "Voice Input",
            mode: .single,
            explicitPreferModality: [.audioInput],
            groupScope: .single(store.voiceInputGroupId),
            isDisabled: { !canServe($0.model, direction: .input) },
            showCreateGroup: true,
            createGroupDirection: .input,
            // Effective selection mirrors VoiceProviderResolver: explicit override
            // first; with no override the configured group is the selection; with
            // neither, the offline System engine is the effective default.
            currentEntryId: {
                if let sel = selection.inputEntryId { return sel }
                return store.voiceInputGroupId == nil ? VoiceProviderResolver.systemEntryId : nil
            },
            currentGroupId: {
                selection.inputEntryId == nil ? store.voiceInputGroupId : nil
            },
            onSelect: { entry in
                if VoiceProviderResolver.isSystemEntry(entry.providerInstanceId) {
                    // Preserve the Online/Offline composite id (entry.id =
                    // "<sentinel>/system-asr-online|offline") so the choice survives;
                    // the bare/legacy System entry collapses to the sentinel.
                    let eid = entry.id
                    selection.inputEntryId = (eid.hasSuffix("/system-asr-online")
                        || eid.hasSuffix("/system-asr-offline")) ? eid : VoiceProviderResolver.systemEntryId
                } else {
                    selection.inputEntryId = entry.id
                }
            },
            onSelectGroup: { group in
                let entries = group.memberEntryIds.compactMap { store.entry(for: $0) }
                if let e = entries.first(where: { canServe($0.model, direction: .input) }) ?? entries.first {
                    selection.inputEntryId = e.id
                }
            }
        )
    }

    @MainActor
    static func voiceOutput() -> ModelPickerConfig {
        let store = ProviderConfigStore.shared
        let selection = VoiceSelectionStore.shared
        return ModelPickerConfig(
            title: "Voice Output",
            mode: .single,
            explicitPreferModality: [.audioOutput],
            groupScope: .single(store.voiceOutputGroupId),
            isDisabled: { !canServe($0.model, direction: .output) },
            showCreateGroup: true,
            createGroupDirection: .output,
            currentEntryId: {
                if let sel = selection.outputEntryId { return sel }
                return store.voiceOutputGroupId == nil ? VoiceProviderResolver.systemEntryId : nil
            },
            currentGroupId: {
                selection.outputEntryId == nil ? store.voiceOutputGroupId : nil
            },
            onSelect: { entry in
                if VoiceProviderResolver.isSystemEntry(entry.providerInstanceId) {
                    // A specific System voice (composite id "<sentinel>/<voiceId>")
                    // is preserved so synthesis uses that exact AVSpeechSynthesisVoice;
                    // the bare "System Voice (auto)" default collapses to the sentinel.
                    selection.outputEntryId = VoiceProviderResolver.selectedSystemVoiceId(entry.id) != nil
                        ? entry.id
                        : VoiceProviderResolver.systemEntryId
                } else {
                    selection.outputEntryId = entry.id
                }
                VoiceOutputPlayer.shared.resetActiveModel()
            },
            onSelectGroup: { group in
                let entries = group.memberEntryIds.compactMap { store.entry(for: $0) }
                if let e = entries.first(where: { canServe($0.model, direction: .output) }) ?? entries.first {
                    selection.outputEntryId = e.id
                }
                VoiceOutputPlayer.shared.resetActiveModel()
            }
        )
    }

    @MainActor
    static func agentLoopAddModels() -> ModelPickerConfig {
        let store = ProviderConfigStore.shared
        return ModelPickerConfig(
            mode: .multi,
            groupScope: .none,
            existingIds: {
                let entries = Set(store.agentLoopModelEntryIds)
                let groupEntryIds = Set(store.agentLoopGroupIds.compactMap { store.group(for: $0) }.flatMap(\.memberEntryIds))
                return entries.union(groupEntryIds)
            },
            onAddMulti: { ids in for id in ids.sorted() { store.addAgentLoopEntry(id) } }
        )
    }
}

// MARK: - Pure bounded picker sorting [T-picker-cold-sort]

/// Only immutable scalar keys / Rank values cross the worker boundary. Models,
/// instances, UI closures and the catalog stay on MainActor.
private enum PickerSortInput: Sendable {
    struct InstanceKey: Sendable {
        let id: String
        let createdAt: Double
        let offset: Int
    }
    struct EntryKey: Sendable {
        let instanceID: String
        let modelID: String
        let offset: Int
    }
    struct ReleaseKey: Sendable {
        let modelID: String
        let rank: ModelReleaseIndex.Rank?
        let offset: Int
    }
    case alphabetical(instances: [InstanceKey], entries: [EntryKey])
    case release(sections: [[ReleaseKey]])
}

private struct PickerBuildTicket: Equatable, Sendable {
    let generation: UInt
    let revision: UInt
    let snapshotRevision: UInt
    let key: String

    func accepts(current: Self, cancelled: Bool) -> Bool {
        !cancelled && self == current
    }
}

/// The only mutable field is protected by a short lock; never held during sort.
private final class PickerSortCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.lock(); cancelled = true; lock.unlock()
    }

    func check() throws {
        lock.lock(); let value = cancelled; lock.unlock()
        if value { throw CancellationError() }
    }
}

/// One executing request plus ONE replaceable pending request per picker.
/// All instances use one serial non-main queue. Superseded pending requests are
/// resumed exactly once with cancellation, never left awaiting a continuation.
/// @unchecked is confined to the lock-protected scheduling/cancellation boxes;
/// no ModelEntry, ProviderInstance, store or UI reference enters a request.
private final class PickerSortWorker: @unchecked Sendable {
    private struct Request: Sendable {
        let input: PickerSortInput
        let cancellation: PickerSortCancellation
        let continuation: CheckedContinuation<[[Int]], Error>
    }
    private static let queue = DispatchQueue(label: "minis.provider.picker-sort", qos: .userInitiated)
    private let lock = NSLock()
    private var running = false
    private var pending: Request?

    func sort(_ input: PickerSortInput) async throws -> [[Int]] {
        let cancellation = PickerSortCancellation()
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                enqueue(Request(input: input, cancellation: cancellation, continuation: continuation))
            }
        }, onCancel: { cancellation.cancel() })
    }

    private func enqueue(_ request: Request) {
        lock.lock()
        // A cancelled old task may reach this nonisolated async method late.
        // Check under the scheduling lock BEFORE it can replace a newer job.
        do { try request.cancellation.check() } catch {
            lock.unlock()
            request.continuation.resume(throwing: error)
            return
        }
        if running {
            let replaced = pending
            pending = request
            lock.unlock()
            replaced?.continuation.resume(throwing: CancellationError())
        } else {
            running = true
            lock.unlock()
            Self.queue.async { self.drain(request) }
        }
    }

    private func drain(_ first: Request) {
        var next: Request? = first
        while let request = next {
            do {
                let offsets = try Self.orderedOffsets(request.input, cancellation: request.cancellation)
                try request.cancellation.check()
                request.continuation.resume(returning: offsets)
            } catch {
                request.continuation.resume(throwing: error)
            }
            lock.lock()
            next = pending
            pending = nil
            if next == nil { running = false }
            lock.unlock()
        }
    }

    /// Same keys and stable ties as sortedEntries / sortedByReleaseRank. Checks
    /// cancellation at comparisons as well as section/instance boundaries.
    static func orderedOffsets(_ input: PickerSortInput,
                               cancellation: PickerSortCancellation) throws -> [[Int]] {
        try cancellation.check()
        switch input {
        case let .alphabetical(instances, entries):
            let orderedInstances = try instances.sorted { a, b in
                try cancellation.check()
                if a.createdAt != b.createdAt { return a.createdAt < b.createdAt }
                return a.offset < b.offset
            }
            var instanceOrder: [String: Int] = [:]
            for (index, instance) in orderedInstances.enumerated() {
                try cancellation.check()
                instanceOrder[instance.id] = index
            }
            let ordered = try entries.sorted { a, b in
                try cancellation.check()
                let ai = instanceOrder[a.instanceID] ?? Int.max
                let bi = instanceOrder[b.instanceID] ?? Int.max
                if ai != bi { return ai < bi }
                if a.modelID != b.modelID { return a.modelID < b.modelID }
                return a.offset < b.offset
            }
            return [ordered.map(\.offset)]
        case let .release(sections):
            return try sections.map { entries in
                try cancellation.check()
                // System rows and singleton sections retain their original order.
                guard entries.count > 1, entries.first?.rank != nil else {
                    return entries.map(\.offset)
                }
                return try entries.sorted { a, b in
                    try cancellation.check()
                    if let ar = a.rank, let br = b.rank {
                        if ar < br { return true }
                        if br < ar { return false }
                    }
                    if a.modelID != b.modelID { return a.modelID < b.modelID }
                    return a.offset < b.offset
                }.map(\.offset)
            }
        }
    }
}

// MARK: - Session-only display data

// BEGIN SESSION_PICKER_CREDENTIAL_WORKER
private struct SessionPickerCredentialScope: Equatable, Sendable {
    let sessionId: String?
    let authRevision: UInt
    let configRevision: UInt
    let snapshotRevision: UInt
    let generation: UInt

    func accepts(current: Self, cancelled: Bool) -> Bool {
        !cancelled && self == current
    }
}

private struct SessionPickerCredentialSnapshot: Equatable, Sendable {
    let scope: SessionPickerCredentialScope
    let available: [String: Bool]
}

// One serial worker for all picker presentations. The old routing predicate
// supplies a Bool only. A stale result must not refill the shared router cache.
private actor SessionPickerCredentialWorker {
    static let shared = SessionPickerCredentialWorker()

    func read(_ instances: [ProviderInstance],
              probe: @Sendable (ProviderInstance) -> Bool = { $0.computeHasAnyCredential() }) throws -> [String: Bool] {
        try Task.checkCancellation()
        var result: [String: Bool] = [:]
        for instance in instances where result[instance.id] == nil {
            try Task.checkCancellation()
            result[instance.id] = probe(instance)
        }
        try Task.checkCancellation()
        return result
    }
}
// END SESSION_PICKER_CREDENTIAL_WORKER

@MainActor private struct SessionPickerQuotaBadge: View {
    let scope: ProviderQuotaRowProjectionLoader.Scope
    let inHeader: Bool
    @StateObject private var loader = ProviderQuotaRowProjectionLoader()
    @State private var visible = false
    @State private var lastThreshold = ProviderQuotaService.lowThresholdUSD
    private let quotaService = ProviderQuotaService.shared

    init(scope: ProviderQuotaRowProjectionLoader.Scope, inHeader: Bool) {
        self.scope = scope
        self.inHeader = inHeader
    }

    private func project() {
        guard visible else { return }
        loader.project(scope: scope, quotaRevision: quotaService.displayRevision(for: scope.instanceId))
    }

    var body: some View {
        ZStack {
            if let q = loader.value(for: scope) {
                let tint: Color = q.kind == .balance ? (q.highlighted ? .yellow : .green) : .secondary
                Text(q.displayText)
                    .font(inHeader ? .system(size: 10.5, weight: .medium) : .caption2.weight(.medium))
                    .foregroundStyle(tint)
                    .padding(.horizontal, inHeader ? 6 : 5)
                    .padding(.vertical, inHeader ? 2 : 1)
                    .background(q.kind == .balance ? tint.opacity(0.16) : Color(UIColor.tertiarySystemFill))
                    .clipShape(Capsule())
                    .textCase(nil)
            }
        }
        .onAppear { visible = true; project() }
        .onDisappear { visible = false; loader.cancel() }
        .onChange(of: scope) { _ in project() }
        .onReceive(NotificationCenter.default.publisher(for: ProviderQuotaService.displayDidChange)
            .receive(on: DispatchQueue.main)) { note in
            guard note.object == nil || note.object as? String == scope.instanceId else { return }
            project()
        }
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: DispatchQueue.main)) { _ in
            let current = ProviderQuotaService.lowThresholdUSD
            guard current != lastThreshold else { return }
            lastThreshold = current
            project()
        }
    }
}

// MARK: - UnifiedModelPicker

struct UnifiedModelPicker: View {
    let config: ModelPickerConfig
    @ObservedObject private var store = ProviderConfigStore.shared
    /// Observed so the System voice rows rebuild when the available-voices roster
    /// changes (Enhanced/Premium pack download, Personal Voice creation).
    @ObservedObject private var systemVoiceRoster = SystemVoiceRoster.shared
    /// [T-115-quota] Provider quota pills (yellow when low).
    private let quotaService = ProviderQuotaService.shared
    @State private var legacyQuotaRevision = 0
    /// Keep the legacy picker refresh path without subscribing session pickers
    /// to the global stream. Session badges consume scoped post-commit notices.
    private var legacyQuotaChanges: AnyPublisher<Int, Never> {
        if config.useSessionDisplaySnapshots {
            return Empty<Int, Never>().eraseToAnyPublisher()
        }
        return quotaService.$revision.receive(on: DispatchQueue.main).eraseToAnyPublisher()
    }
    @State private var sessionCredentialGeneration: UInt = 0
    @State private var sessionCredentials: SessionPickerCredentialSnapshot?
    @Environment(\.dismiss) private var dismiss

    @State private var searchText = ""
    /// [T-picker-search-debounce] The query the LIST actually filters on (GH#271).
    ///
    /// `searchText` follows the keyboard; this trails it by `searchDebounce`.
    /// Binding the filter straight to `searchText` meant every keystroke ran the
    /// whole filter+sort pass synchronously during view evaluation — at 7,000+
    /// models that is a visible freeze per character. Debouncing collapses a
    /// burst of typing into ONE pass.
    @State private var debouncedSearch = ""
    @State private var searchDebounceTask: Task<Void, Never>?
    @State private var selectedEntryIds: Set<String> = []
    @State private var expandedGroupIds: Set<String> = []
    @State private var collapsedInstanceIds: Set<String> = []
    @State private var collapseSeeded = false
    @State private var showCreateGroupSheet = false
    /// Presents the full Model Groups management page (Settings → Model Groups)
    /// on top of the picker via the "Edit" affordance in the group section header,
    /// so users can reconfigure groups without dismissing the picker and digging
    /// through Settings.
    @State private var showGroupsManager = false
    /// [T-picker-pin-scroll] Group id the user just tapped. Cleared once the
    /// reordered `visibleGroups` actually lands with that group first — the
    /// binding write is async (`Task`), so scrolling on the tap would race it.
    @State private var pendingPinGroupId: String?
    /// The model row whose Quick Test sheet is open (nil = none). Set by the
    /// per-row bolt button so any model — cloud, group member, or System voice —
    /// can be smoke-tested (speak / text output) without leaving the picker.
    @State private var quickTestEntry: ModelEntry?

    // [T-picker-cache-first] The rows this render draws, and where they came
    // from. `nil` means "nothing computed yet" — only then does the list show a
    // spinner. A warm cache renders on the FIRST frame, so the sheet is never
    // waiting on the model list.
    @State private var sections: [InstanceSection]?
    /// [T-picker-refresh-all] Refresh every enabled provider's model list from
    /// inside the session picker, so "供应商未列出" updates without a trip to
    /// Settings → AI 服务商.
    @State private var isRefreshingAll = false
    @State private var refreshNote: String?
    /// The `configRevision` the current `sections` were built from, so a refresh
    /// that produces identical input can skip re-publishing (and re-rendering).
    @State private var sectionsRevision: UInt?
    @State private var refreshTask: Task<Void, Never>?
    @State private var sectionsSnapshotRevision: UInt?
    @State private var sectionsKey: String?
    @State private var refreshGeneration: UInt = 0
    @State private var sortWorker = PickerSortWorker()

    typealias InstanceSection = (instance: ProviderInstance, entries: [ModelEntry])

    /// Process-wide, keyed by the picker's identity (its config) + the store
    /// revision. Reopening the same picker while nothing changed is a cache hit,
    /// which is the common case: the user taps the model button repeatedly.
    @MainActor
    private enum SectionCache {
        static var revision: UInt?
        static var snapshotRevision: UInt?
        static var byKey: [String: [InstanceSection]] = [:]

        static func read(key: String, revision current: UInt, snapshotRevision snapshot: UInt) -> [InstanceSection]? {
            guard revision == current, snapshotRevision == snapshot else { return nil }
            return byKey[key]
        }

        static func write(key: String, revision current: UInt, snapshotRevision snapshot: UInt, value: [InstanceSection]) {
            // A revision bump invalidates every key at once — entries computed
            // from older config must never be served.
            if revision != current || snapshotRevision != snapshot {
                byKey.removeAll(); revision = current; snapshotRevision = snapshot
            }
            byKey[key] = value
        }
    }

    /// Distinguishes the pickers that share this view (session picker, group
    /// builder, agent-loop add, voice pickers): each filters the pool
    /// differently, so they cannot share a cache slot.
    @MainActor
    private var cacheKey: String { makeCacheKey(existingIds: config.existingIds?()) }

    /// Body observation must not enumerate/sort the existing-entry set. Store
    /// snapshot changes cover membership; full keys are checked at publication.
    @MainActor
    private var configurationKey: String { makeCacheKey(existingIds: nil) }

    @MainActor
    private func makeCacheKey(existingIds: Set<String>?) -> String {
        let prefs = (config.effectivePreferModality ?? []).map { String(describing: $0) }.sorted().joined(separator: ",")
        let existing = existingIds?.sorted().joined(separator: ",") ?? ""
        let hasFilter = config.candidateFilter != nil ? "f" : "-"
        return "\(config.title)|\(config.mode)|\(prefs)|\(hasFilter)|\(existing.hashValue)|\(systemVoiceRoster.revision)"
    }

    private var isMulti: Bool { config.mode == .multi }

    // MARK: - Candidate Filtering

    private func matchesPreference(_ modality: ModelModality, prefs: [ModelModality]) -> Bool {
        prefs.contains { modality.isSuperset(of: $0) }
    }

    @MainActor
    private func candidateEntries(from sortedEntries: [ModelEntry], existingIds: Set<String>?) -> [ModelEntry] {
        let prefs = config.effectivePreferModality
        var pool = sortedEntries.filter { entry in
            guard !entry.isHidden else { return false }
            guard store.instance(for: entry.providerInstanceId)?.isEnabled == true else { return false }
            guard let prefs, !prefs.isEmpty else { return true }
            return matchesPreference(entry.model.capabilities.supportedModalities, prefs: prefs)
        }
        if let prefs, !prefs.isEmpty {
            if prefs.contains(where: { $0 == .audioInput }) {
                // Two selectable System ASR models: Online (cloud) leads — higher
                // accuracy + more languages — then Offline (on-device) for
                // privacy/offline. The user picks the trade-off explicitly.
                pool.append(.systemASROnline)
                pool.append(.systemASROffline)
            }
            if prefs.contains(where: { $0 == .audioOutput }) {
                // "System Voice (Auto)" default first, then one row per installed
                // Apple voice (Stage 1). `systemVoiceRoster` is observed so the
                // list rebuilds when the user downloads/removes voice packs.
                pool.append(.systemTTS)
                pool.append(contentsOf: ModelEntry.systemTTSVoiceEntries())
            }
        }
        if let f = config.candidateFilter { pool = pool.filter(f) }
        if let existing = existingIds { pool = pool.filter { !existing.contains($0.id) } }
        return pool
    }

    /// MainActor-only grouping of the once-filtered pool. Provider and System
    /// section order is unchanged; pure per-section ranking happens on worker.
    @MainActor
    private func buildSections(from candidates: [ModelEntry]) -> [InstanceSection] {
        var result: [(ProviderInstance, [ModelEntry])] = []
        let systemEntries = candidates.filter {
            VoiceProviderResolver.isSystemEntry($0.providerInstanceId)
        }
        let regularEntries = candidates.filter {
            !VoiceProviderResolver.isSystemEntry($0.providerInstanceId)
        }
        // Built-in System engine FIRST — as its own provider section (Phase C), the
        // same collapsible header treatment as any cloud provider, driven by the
        // synthetic local-only instance rather than a parallel systemSection.
        if !systemEntries.isEmpty {
            result.append((SystemVoiceProvider.providerInstance, systemEntries))
        }
        let grouped = Dictionary(grouping: regularEntries, by: { $0.providerInstanceId })
        var seen = Set<String>()
        // [T-ios-model-picker-provider-order] Same section order as the
        // management page: first occurrence of each provider type in the
        // persisted instance array, then instance order within that type.
        // Both screens read one array, so they cannot drift apart.
        for type in ProviderGroupOrder.types(in: store.instances) {
            for instance in store.instances
            where instance.isEnabled && instance.providerType == type {
                guard !seen.contains(instance.id) else { continue }
                seen.insert(instance.id)
                if let entries = grouped[instance.id], !entries.isEmpty {
                    // Keep the same pre-ranking order. loadSections captures
                    // rank keys once and applies the worker's stable offsets.
                    result.append((instance, entries))
                }
            }
        }
        return result
    }

    // MARK: - Search

    /// [T-picker-search-debounce] How long typing must settle before the list
    /// re-filters. 120ms sits inside the 100-150ms the issue suggests: long
    /// enough that a burst of typing is one pass, short enough to feel
    /// immediate.
    private static let searchDebounce: UInt64 = 120_000_000

    /// [T-picker-search-cap] Rows rendered for one search.
    ///
    /// A two-letter query against an aggregator can match thousands of models,
    /// and mounting that many rows at once stalls the main thread no matter how
    /// fast the filter is. The cap bounds the WORK, and the footer says the
    /// result was truncated so it never silently looks like "that's all".
    private static let maxSearchResults = 150

    /// Match + rank in one pass. 0 = no match.
    ///
    /// [T-picker-search-relevance] Replaces the old Bool `fuzzyMatch` (GH#272):
    /// filtering alone left results in the provider's default order, so a loose
    /// subsequence hit could outrank an exact one.
    private func matchScore(_ text: String, query: String) -> Int {
        ModelSearchScorer.score(text, query: query)
    }

    /// [T-picker-cache-first] Search filtering runs over the CACHED sections, not
    /// over the raw store: it is a cheap substring pass on an already-built list,
    /// and keeping it out of the cache means typing never rebuilds the pool.
    private var filteredEntriesByInstance: [InstanceSection] {
        let base = sections ?? []
        // [T-picker-search-debounce] Filter on the DEBOUNCED query, not on
        // `searchText` — that is what keeps a keystroke from triggering this
        // whole pass during view evaluation.
        let query = debouncedSearch.lowercased()
        guard !query.isEmpty else { return base }
        return base.compactMap { item in
            // [T-picker-search-provider-name] A provider-name hit shows the
            // instance's WHOLE model list, mirroring visibleGroups where a
            // group-name hit shows the whole group. Self-hosted instances are
            // the case that made this gap visible: their label is the only
            // memorable name ("host.example.com"), while the model ids underneath
            // are opaque gguf paths that share no substring with it — so
            // searching the provider name found nothing at all.
            if matchScore(item.instance.label, query: query) > 0 { return item }
            // [T-picker-search-relevance] Score once per entry, then sort by it
            // (GH#272). Ties fall back to `releaseRankOrder`, which is the order
            // the list already uses when nothing is being searched — so equal
            // relevance keeps the familiar newest/most-capable-first ordering.
            let scored: [(entry: ModelEntry, score: Int)] = item.entries.compactMap { entry in
                let s = ModelSearchScorer.bestScore(
                    of: [entry.model.displayName, entry.model.id], query: query)
                return s > 0 ? (entry, s) : nil
            }
            guard !scored.isEmpty else { return nil }
            let ranked = scored.sorted { a, b in
                if a.score != b.score { return a.score > b.score }
                return ProviderConfigStore.releaseRankOrder(a.entry, b.entry)
            }.map(\.entry)
            return (item.instance, ranked)
        }
    }

    /// [T-picker-search-cap] `filteredEntriesByInstance`, truncated to
    /// `maxSearchResults` rows in total (GH#271).
    ///
    /// Applied ACROSS sections rather than per section: a single aggregator
    /// instance holding 7,000 models is the reported case, and a per-section cap
    /// would not bound it at all. Sections are consumed in their existing order,
    /// and because entries inside each one are already relevance-sorted, what
    /// survives truncation is the most relevant part rather than an arbitrary
    /// slice.
    // MARK: - Provider recency (per session)

    /// [T-picker-provider-recency] 每个会话各记一条"上次用的供应商"。
    /// 点过某个供应商下的模型后，这个会话里它的整段排到最前；换别的会话
    /// 打开仍是它自己的顺序，互不影响。搜索时不重排（结果按相关度排）。
    private static let lastProviderKey = "picker.lastProviderBySession"

    private var rememberedProviderId: String? {
        guard let sid = config.sessionId, !sid.isEmpty,
              let map = UserDefaults.standard.dictionary(forKey: Self.lastProviderKey) as? [String: String]
        else { return nil }
        return map[sid]
    }

    /// [T-picker-provider-recency] 本次打开时锁定的顺序。选中当下不重排：
    /// 同一批更新里既改勾选又挪整段，SwiftUI 的 List 会抛
    /// NSInternalInconsistencyException（"invalid number of rows"）直接闪退。
    /// 记住的值照常写盘，下次打开才生效。
    @State private var pinnedProviderForPresentation: String?

    private func rememberProvider(_ instanceId: String) {
        guard let sid = config.sessionId, !sid.isEmpty, !instanceId.isEmpty else { return }
        var map = (UserDefaults.standard.dictionary(forKey: Self.lastProviderKey) as? [String: String]) ?? [:]
        guard map[sid] != instanceId else { return }
        map[sid] = instanceId
        UserDefaults.standard.set(map, forKey: Self.lastProviderKey)
    }

    /// 非搜索状态下，把本会话上次用的供应商整段提到最前。
    private func orderedByLastUsedProvider(_ sections: [InstanceSection]) -> [InstanceSection] {
        guard debouncedSearch.isEmpty, let wanted = pinnedProviderForPresentation,
              let idx = sections.firstIndex(where: { $0.instance.id == wanted }), idx > 0
        else { return sections }
        var out = sections
        let picked = out.remove(at: idx)
        out.insert(picked, at: 0)
        return out
    }

    private var cappedEntriesByInstance: [InstanceSection] {
        let all = orderedByLastUsedProvider(filteredEntriesByInstance)
        guard !debouncedSearch.isEmpty else { return all }
        var remaining = Self.maxSearchResults
        var out: [InstanceSection] = []
        for section in all {
            if remaining <= 0 { break }
            if section.entries.count <= remaining {
                out.append(section)
                remaining -= section.entries.count
            } else {
                out.append((section.instance, Array(section.entries.prefix(remaining))))
                remaining = 0
            }
        }
        return out
    }

    /// Total matches before the cap — drives the "showing N of M" footer.
    private var totalSearchMatches: Int {
        filteredEntriesByInstance.reduce(0) { $0 + $1.entries.count }
    }

    // MARK: - Groups

    private var visibleGroups: [ModelGroup] {
        switch config.groupScope {
        case .all:
            let groups = store.modelGroups
            let query = debouncedSearch.lowercased()
            let matching = query.isEmpty
                ? groups
                : groups.filter { matchScore($0.name, query: query) > 0 }
            // [T-picker-pin-selected] Keep the group holding the current
            // selection at the top. Derived from the live binding, never
            // persisted as a user-defined order.
            //
            // [T-picker-pin-entry-fallback] `currentGroupId` is nil whenever the
            // session is bound to a DIRECT entry — the common case after picking
            // a model, and the exact state in which the user reported "I picked
            // the third group and it never moved up". Resolve through the entry
            // as well: whichever group lists that entry is the group to pin.
            let pinnedGroupId: String? = {
                if let gid = config.currentGroupId?(),
                   matching.contains(where: { $0.id == gid }) {
                    return gid
                }
                if let eid = config.currentEntryId?(),
                   let host = matching.first(where: { $0.memberEntryIds.contains(eid) }) {
                    return host.id
                }
                return nil
            }()
            guard let selectedGroupId = pinnedGroupId,
                  let selectedIndex = matching.firstIndex(where: { $0.id == selectedGroupId })
            else { return matching }
            var ordered = matching
            let selected = ordered.remove(at: selectedIndex)
            ordered.insert(selected, at: 0)
            return ordered
        case .single(let groupId):
            guard let gid = groupId, let g = store.group(for: gid) else { return [] }
            let query = debouncedSearch.lowercased()
            guard !query.isEmpty else { return [g] }
            if matchScore(g.name, query: query) > 0 { return [g] }
            let memberMatch = g.memberEntryIds.contains { id in
                store.entry(for: id).map { matchScore($0.model.displayName, query: query) > 0 } ?? false
            }
            return memberMatch ? [g] : []
        case .none:
            return []
        }
    }

    // MARK: - Body

    private var sessionCredentialScope: SessionPickerCredentialScope? {
        guard config.useSessionDisplaySnapshots else { return nil }
        return SessionPickerCredentialScope(sessionId: config.sessionId,
            authRevision: store.authRevision, configRevision: store.configRevision,
            snapshotRevision: store.modelSnapshotRevision, generation: sessionCredentialGeneration)
    }

    @MainActor
    private func refreshSessionCredentials(_ scope: SessionPickerCredentialScope) async {
        // Probe only cloud providers referenced by a model group, once per provider.
        let memberIds = Set(store.modelGroups.flatMap(\.memberEntryIds))
        let providerIds = Set(memberIds.compactMap { id -> String? in
            guard let entry = store.entry(for: id), entry.displayTraits.requiresCredential,
                  !entry.isHidden, !entry.isUnavailableFromProvider else { return nil }
            return entry.providerInstanceId
        })
        let instances = store.instances.filter { $0.isEnabled && providerIds.contains($0.id) }
        guard let available = try? await SessionPickerCredentialWorker.shared.read(instances),
              let current = sessionCredentialScope,
              scope.accepts(current: current, cancelled: Task.isCancelled),
              scope.generation == ProviderRowCredentialCache.shared.generation else { return }
        let snapshot = SessionPickerCredentialSnapshot(scope: scope, available: available)
        if snapshot != sessionCredentials { sessionCredentials = snapshot }
    }

    @MainActor private func sessionQuotaScope(_ instance: ProviderInstance) -> ProviderQuotaRowProjectionLoader.Scope {
        ProviderQuotaRowProjectionLoader.makeScope(instance: instance,
            authRevision: store.authRevision, configRevision: store.configRevision,
            snapshotRevision: store.modelSnapshotRevision, credentialGeneration: sessionCredentialGeneration)
    }

    var body: some View {
        // Other picker entry points still redraw on quota revision as before.
        let _ = config.useSessionDisplaySnapshots ? 0 : legacyQuotaRevision
        ScrollViewReader { proxy in
        List {
            if let note = config.headerNote {
                Section {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "info.circle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(note)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            // System now renders through the generic instanceSection loop below
            // (its synthetic instance leads entriesByInstance) — no parallel section.

            if config.showGroups && !visibleGroups.isEmpty {
                Section {
                    ForEach(visibleGroups) { group in
                        // [T-picker-pin-scroll] `.id` gives ScrollViewReader a
                        // stable target to scroll to after the tap reorders this
                        // section (`visibleGroups` pins the bound group first).
                        groupRow(group).id(group.id)
                        if expandedGroupIds.contains(group.id) {
                            groupMemberRows(group)
                        }
                    }
                } header: {
                    HStack {
                        Text("Model Groups")
                        Spacer()
                        Button {
                            showGroupsManager = true
                        } label: {
                            Text("Edit")
                                .font(.caption)
                                .textCase(nil)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.tint)
                    }
                } footer: {
                    if searchText.isEmpty {
                        switch config.groupScope {
                        case .all:
                            Text("Bind this session to a group for automatic fallback or load balancing.")
                        case .single:
                            Text("Pick a group whose audio-capable models drive this direction.")
                        case .none:
                            EmptyView()
                        }
                    }
                }
            }

            // [T-picker-search-cap] Render the capped list; the footer below
            // says so when matches were truncated.
            ForEach(cappedEntriesByInstance, id: \.instance.id) { item in
                instanceSection(item)
            }
            if !debouncedSearch.isEmpty, totalSearchMatches > Self.maxSearchResults {
                Section {
                    // Format string, not interpolation into the key: an
                    // interpolated key would bake runtime numbers into the
                    // catalog lookup and never resolve.
                    Text(String(format: AppLocalized("Showing the %d best matches of %d. Type more to narrow the search."),
                                Self.maxSearchResults, totalSearchMatches))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                }
            }

            // [T-picker-cache-first] Cold path only: no cache yet, first build
            // still running. A warm open never shows this.
            if sections == nil {
                Section {
                    HStack {
                        Spacer()
                        VStack(spacing: 8) {
                            ProgressView()
                            Text("Loading models...")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .padding(.vertical, 8)
                }
            } else if visibleGroups.isEmpty && cappedEntriesByInstance.isEmpty {
                emptySection
            }

            if config.showCreateGroup {
                Section {
                    Button {
                        showCreateGroupSheet = true
                    } label: {
                        Label("Create group from models…", systemImage: "plus.rectangle.on.folder")
                            .font(.subheadline)
                    }
                }
            }
        }
        .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search models")
        // [T-picker-search-debounce] Drive the debounced query (GH#271).
        //
        // Each keystroke cancels the pending task, so a burst of typing runs the
        // filter+sort ONCE instead of once per character. Clearing is applied
        // immediately — waiting 120ms to restore the full list after the user
        // empties the field reads as lag, and restoring it costs nothing since
        // the unsearched path just returns the cached sections.
        .onChange(of: searchText) { newValue in
            searchDebounceTask?.cancel()
            let trimmed = newValue.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                debouncedSearch = ""
                return
            }
            searchDebounceTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: Self.searchDebounce)
                guard !Task.isCancelled else { return }
                debouncedSearch = trimmed
            }
        }
        .onDisappear { searchDebounceTask?.cancel() }
        .navigationTitle(config.title)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            // [T-picker-cache-first] Cache read is synchronous, so a warm open
            // already has its rows on this first frame; the rebuild is deferred.
            loadSections()
            seedCollapse()
            SystemVoiceCatalog.startObservingVoiceChanges()
            if config.useSessionDisplaySnapshots {
                sessionCredentialGeneration = ProviderRowCredentialCache.shared.generation
            }
        }
        .task {
            // [T-115-quota] Defer quota warm until after the initial presentation.
            // The service retains its existing TTL and request scheduling.
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled else { return }
            quotaService.refreshAllIfNeeded(instances: store.instances)
        }
        .onDisappear {
            refreshGeneration &+= 1; refreshTask?.cancel()
            sessionCredentials = nil
        }
        .onReceive(legacyQuotaChanges) { revision in
            if !config.useSessionDisplaySnapshots { legacyQuotaRevision = revision }
        }
        .onReceive(NotificationCenter.default.publisher(for: ProviderRowCredentialCache.didInvalidate)
            .receive(on: DispatchQueue.main)) { _ in
            if config.useSessionDisplaySnapshots {
                sessionCredentialGeneration = ProviderRowCredentialCache.shared.generation
            }
        }
        .task(id: sessionCredentialScope) { [scope = sessionCredentialScope] in
            guard let scope else { return }
            // Preserve the original 15 s freshness backstop while presented.
            while !Task.isCancelled {
                await refreshSessionCredentials(scope)
                do { try await Task.sleep(nanoseconds: 15_000_000_000) }
                catch { return }
            }
        }
        .onChange(of: sections == nil) { _ in seedCollapse() }
        .onChange(of: store.configRevision) { _ in loadSections() }
        .onChange(of: store.modelSnapshotRevision) { _ in loadSections() }
        .onChange(of: configurationKey) { _ in loadSections() }
        .onChange(of: systemVoiceRoster.revision) { _ in
            sectionsRevision = nil
            loadSections()
        }
        .toolbar { toolbarContent }
        // [T-picker-refresh-all] Transient result banner (2.5s).
        .overlay(alignment: .top) {
            if let note = refreshNote {
                Text(note)
                    .font(.caption)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.top, 6)
                    .transition(.opacity)
            }
        }
        .onAppear {
            // [T-picker-provider-recency] 打开时把"上次用的供应商"锁定成本次
            // 呈现的顺序；选中过程中不再重排，避免 List 批量更新闪退。
            //
            // [T-picker-provider-fallback] 没有记录时（老会话、或绑定不是从
            // 这个选择器点的），退一步按"当前绑定的模型属于哪个供应商"来排，
            // 否则那些会话永远排在默认位置。
            if let remembered = rememberedProviderId {
                pinnedProviderForPresentation = remembered
            } else if let eid = config.currentEntryId?(),
                      let inst = store.entry(for: eid)?.providerInstanceId {
                pinnedProviderForPresentation = inst
            } else {
                pinnedProviderForPresentation = nil
            }
        }
        .onChange(of: visibleGroups.first?.id) { firstId in
            // The order actually changed; only now is scrolling meaningful.
            guard let pending = pendingPinGroupId, pending == firstId else { return }
            pendingPinGroupId = nil
            withAnimation(.easeInOut(duration: 0.25)) {
                proxy.scrollTo(pending, anchor: .top)
            }
        }
        }   // [T-picker-pin-scroll] ScrollViewReader (List ends on the line above)
        .sheet(isPresented: $showCreateGroupSheet) {
            NavigationView {
                UnifiedModelPicker(config: createGroupConfig())
            }
        }
        .sheet(isPresented: $showGroupsManager) {
            NavigationView {
                ModelGroupsView()
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { showGroupsManager = false }
                        }
                    }
            }
        }
        .sheet(item: $quickTestEntry) { entry in
            // [T-quicktest-stale-session] .id(entry.id) forces a FRESH view
            // identity per model: @StateObject's initial-value closure only
            // evaluates when the identity is first established, and an
            // interactive swipe-dismiss followed by opening another model's
            // test could reuse the previous identity — header showed the new
            // model while TestSession still ran the OLD one.
            ModelQuickTestSheet(entry: entry)
                .id(entry.id)
        }
    }

    /// Compact per-row Quick Test button — opens the SAME ModelQuickTestSheet used
    /// by the provider model list, for a consistent experience everywhere (the
    /// sheet auto-plays audio results, so a voice test speaks on its own). Reused
    /// across cloud rows, group members, and System voices.
    private func quickTestButton(_ entry: ModelEntry) -> some View {
        Button {
            quickTestEntry = entry
        } label: {
            Image(systemName: "bolt.badge.checkmark")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.tint)
                .frame(width: 32, height: 32)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(Text("Quick Test \(entry.model.displayName)"))
    }

    /// Nested multi-select picker for "Create group from models…". The voice
    /// direction is carried via `explicitPreferModality` (no group exists yet,
    /// so scope inference can't apply) — the System virtual entry unlocks
    /// automatically for the matching direction.
    @MainActor
    private func createGroupConfig() -> ModelPickerConfig {
        let dir = config.createGroupDirection
        let parentConfig = config
        let dismissPicker = dismiss
        return ModelPickerConfig(
            title: "Create Group",
            mode: .multi,
            explicitPreferModality: dir.map { $0 == .input ? [.audioInput] : [.audioOutput] },
            groupScope: .none,
            headerNote: dir?.filterNote,
            onAddMulti: { ids in
                guard !ids.isEmpty else { return }
                let store = ProviderConfigStore.shared
                let name = Self.uniqueGroupName(for: dir, store: store)
                let group = ModelGroup(name: name, memberEntryIds: ids.sorted())
                store.addGroup(group)
                if let dir {
                    if dir == .input { store.voiceInputGroupId = group.id }
                    else { store.voiceOutputGroupId = group.id }
                }
                if let firstId = ids.sorted().first {
                    if let entry = store.entry(for: firstId) {
                        parentConfig.onSelect?(entry)
                    } else if VoiceProviderResolver.isSystemEntry(firstId) {
                        parentConfig.onSelect?(dir == .output ? .systemTTS : .systemASR)
                    }
                }
                dismissPicker()
            }
        )
    }

    private static func uniqueGroupName(for dir: VoiceDirection?, store: ProviderConfigStore) -> String {
        let base: String
        switch dir {
        case .input:  base = AppLocalized("Voice Input", comment: "Default voice input group name")
        case .output: base = AppLocalized("Voice Output", comment: "Default voice output group name")
        case nil:     base = AppLocalized("New Group", comment: "Default group name")
        }
        let existing = Set(store.modelGroups.map(\.name))
        if !existing.contains(base) { return base }
        var n = 2
        while existing.contains("\(base) \(n)") { n += 1 }
        return "\(base) \(n)"
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Group {
                if isMulti {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            Group {
                // [T-picker-refresh-all] Refresh every enabled provider's model
                // list in place. Mirrors Settings → AI 服务商 → 刷新, but stays
                // in the conversation: one tap updates which models the sites
                // still list, and the rows that vanished become
                // "供应商未列出" (greyed + unselectable) instead of staying
                // apparently usable.
                if !isMulti {
                    Button {
                        refreshAllModels()
                    } label: {
                        if isRefreshingAll {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .disabled(isRefreshingAll)
                    .accessibilityLabel(Text("刷新模型列表"))
                }
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            Group {
                if isMulti {
                    Button("Add (\(selectedEntryIds.count))") {
                        config.onAddMulti?(selectedEntryIds)
                        dismiss()
                    }
                    .font(.body.weight(.semibold))
                    .disabled(selectedEntryIds.isEmpty)
                } else {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    /// [T-picker-refresh-all] Ask every ENABLED provider for its current model
    /// list. Each site is queried with its own base URL and its own key — the
    /// results are independent, so a slow or broken relay cannot affect the
    /// others, and nothing is merged across sites. A site's successful answer
    /// replaces that site's rows exactly — dropped models disappear, returned
    /// ones appear. Only a failed site keeps its previous rows, and the note
    /// says so.
    private func refreshAllModels() {
        guard !isRefreshingAll else { return }
        isRefreshingAll = true
        refreshNote = nil
        Task { @MainActor in
            let targets = store.instances.filter { $0.isEnabled }
            var failed: [String] = []
            for target in targets {
                let outcome = await store.refreshModels(for: target)
                if !outcome.succeeded { failed.append(outcome.label) }
            }
            loadSections()
            isRefreshingAll = false
            if failed.isEmpty {
                refreshNote = "已刷新 \(targets.count) 个供应商"
            } else if failed.count == targets.count {
                refreshNote = "刷新失败，已保留原列表（\(failed.joined(separator: "、"))）"
            } else {
                refreshNote = "已刷新 \(targets.count - failed.count) 个 · \(failed.count) 个失败，已保留原列表"
            }
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if !isRefreshingAll { refreshNote = nil }
        }
    }

    /// A stable "which System row" key from an entry/selection id: the specific
    /// voice id, the ASR online/offline variant, or "" for the bare sentinel / auto
    /// default. Lets exactly ONE System row show selected in the generic entryRow.
    private static func systemRowKey(_ id: String?) -> String {
        guard let id else { return "" }
        if let v = VoiceProviderResolver.selectedSystemVoiceId(id) { return v }
        if id.hasSuffix("/system-asr-online")  { return "asr-online" }
        if id.hasSuffix("/system-asr-offline") { return "asr-offline" }
        return ""   // bare sentinel / auto default
    }

    // MARK: - Group Row

    @ViewBuilder
    private func groupRow(_ group: ModelGroup) -> some View {
        let isSelected = isGroupSelected(group)

        HStack(spacing: 10) {
            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 20))
                .foregroundStyle(isSelected ? Color.accentColor : Color(UIColor.tertiaryLabel))
            Image(systemName: "square.stack.3d.up.fill")
                .font(.caption).foregroundStyle(.blue)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(group.name)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Color(UIColor.label))
                    strategyBadge(group.strategy)
                }
                groupSubtitle(group)
            }

            Spacer()

            if case .all = config.groupScope,
               store.defaultPrimaryGroupId == group.id {
                Text("Default")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.blue)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color.blue.opacity(0.1))
                    .clipShape(Capsule())
            }

            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    if expandedGroupIds.contains(group.id) {
                        _ = expandedGroupIds.remove(group.id)
                    } else {
                        expandedGroupIds.insert(group.id)
                    }
                }
            } label: {
                Image(systemName: expandedGroupIds.contains(group.id) ? "chevron.up" : "chevron.down")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .background(Color(UIColor.tertiarySystemFill))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            config.onSelectGroup?(group)
            // [T-picker-pin-scroll] `visibleGroups` pins whichever group holds the
            // current binding, but `onSelectGroup` writes it inside a Task, so the
            // reorder lands a runloop later. Remember the tap and let the
            // `.onChange(of: visibleGroups.first?.id)` above scroll once the new
            // order is actually on screen — no fixed delay, no stale read.
            pendingPinGroupId = group.id
            dismissIfNeeded()
        }
        .contextMenu (menuItems: {
            Button {
                UIPasteboard.general.string = "group:\(group.id)"
                MinisToast.show(AppLocalizedFormat("Copied: %@", group.name))
            } label: {
                Label(AppLocalized("Copy Shortcut Model ID"), systemImage: "link")
            }
        })
    }

    private func isGroupSelected(_ group: ModelGroup) -> Bool {
        config.currentGroupId?() == group.id
    }

    @ViewBuilder
    private func groupSubtitle(_ group: ModelGroup) -> some View {
        if group.memberEntryIds.isEmpty {
            Text(AppLocalized("No models"))
                .font(.caption)
                .foregroundStyle(.tertiary)
        } else if isGroupSelected(group),
                  let eid = config.currentEntryId?(),
                  let entry = store.entry(for: eid) {
            Text("→ \(entry.model.displayName)")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else if let scope = sessionCredentialScope, sessionCredentials?.scope != scope {
            let total = group.memberEntryIds.count
            Text(AppLocalizedFormat("%lld models", Int64(total)))
                .font(.caption)
                .foregroundStyle(.tertiary)
        } else {
            let available = availableMemberEntryIds(group).count
            let total = group.memberEntryIds.count
            if available == total {
                Text(AppLocalizedFormat("%lld models", Int64(total)))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            } else if available == 0 {
                Text(AppLocalizedFormat("%lld models · all unavailable", Int64(total)))
                    .font(.caption)
                    .foregroundStyle(.red.opacity(0.7))
            } else {
                Text(AppLocalizedFormat("%lld/%lld available", Int64(available), Int64(total)))
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }

    private func strategyBadge(_ strategy: RoutingStrategy) -> some View {
        HStack(spacing: 2) {
            Image(systemName: strategy == .fallback ? "arrow.down.circle" : "arrow.triangle.branch")
                .font(.system(size: 8))
            Text(strategy == .fallback ? AppLocalized("FB") : AppLocalized("LB"))
                .font(.system(size: 9, weight: .medium, design: .rounded))
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 4)
        .padding(.vertical, 1)
        .background(Color(UIColor.quaternarySystemFill))
        .clipShape(Capsule())
    }

    private func availableMemberEntryIds(_ group: ModelGroup) -> [String] {
        group.memberEntryIds.filter { memberUnavailableReason($0) == nil }
    }

    private func memberUnavailableReason(_ entryId: String) -> String? {
        // Resolve the entry — real store entry, or a virtual built-in (System)
        // entry. A model that needs no credential (offline built-in) is always
        // available, so it short-circuits BEFORE the instance/credential checks.
        // This is property-driven: no "is this System?" branch here.
        guard let entry = store.entry(for: entryId) ?? Self.systemEntry(for: entryId) else {
            return AppLocalized("Model not found")
        }
        if !entry.displayTraits.requiresCredential { return nil }
        if entry.isHidden { return AppLocalized("Hidden") }
        // [T-model-absence-grace] The provider has stopped listing this model.
        // The entry is retained (with its overrides) through the grace window,
        // but routing must not pick it in the meantime — a request would go to a
        // model the endpoint no longer serves. Reported like "Hidden" so group
        // fallback skips it and the row explains itself, rather than the entry
        // disappearing and taking the user's settings with it.
        if entry.isUnavailableFromProvider { return AppLocalized("Not listed by provider") }
        guard let instance = store.instance(for: entry.providerInstanceId) else {
            return AppLocalized("Provider not found")
        }
        if !instance.isEnabled { return AppLocalized("Provider disabled") }
        if let scope = sessionCredentialScope {
            guard sessionCredentials?.scope == scope,
                  let available = sessionCredentials?.available[instance.id] else { return "…" }
            return available ? nil : AppLocalized("Not signed in")
        }
        if !instance.hasAnyCredential { return AppLocalized("Not signed in") }
        return nil
    }

    /// Maps an entry id that refers to the built-in System engine to the matching
    /// virtual entry, nil for regular ids. Order matters:
    ///   1. A SPECIFIC voice id ("…/com.apple.voice.…") → a real per-voice entry
    ///      carrying that voice's localized display name (so a group lists e.g.
    ///      "Samantha (English, Female voice)", NOT the generic "System Voice").
    ///   2. The TTS auto default ("…/output" / "…/system-tts") → .systemTTS.
    ///   3. The ASR Online/Offline variants ("…/system-asr-online|offline").
    ///   4. Everything else (bare sentinel, "…/system-asr", "…/input") → .systemASR.
    @MainActor
    static func systemEntry(for id: String) -> ModelEntry? {
        guard VoiceProviderResolver.isSystemEntry(id) else { return nil }
        if let voiceId = VoiceProviderResolver.selectedSystemVoiceId(id) {
            // The voice IS a TTS voice member. If it's currently installed, use its
            // rich localized name; if NOT installed on this device (e.g. a synced
            // group picked a voice this device doesn't have), still render it as a
            // TTS entry with a name derived from the identifier — never fall through
            // to the generic ASR row (which showed the wrong "System Speech
            // Recognition" + mic icon for uninstalled voices).
            let name: String
            if let voice = AVSpeechSynthesisVoice(identifier: voiceId) {
                name = SystemVoiceCatalog.displayName(for: voice)
            } else {
                // Not installed on this device (e.g. a synced group named a voice
                // this device lacks). Derive "Tingting (zh-CN) · not installed" from
                // the identifier "com.apple.voice.super-compact.zh-CN.Tingting".
                let parts = voiceId.split(separator: ".").map(String.init)
                let leaf = parts.last ?? voiceId
                let lang = parts.count >= 2 ? parts[parts.count - 2] : ""
                let notInstalled = AppLocalized("not installed", comment: "voice pack not downloaded")
                name = lang.isEmpty ? "\(leaf) · \(notInstalled)" : "\(leaf) (\(lang)) · \(notInstalled)"
            }
            return ModelEntry(
                providerInstanceId: SystemVoiceProvider.builtinProviderId,
                model: LLMModel(
                    id: voiceId,
                    displayName: name,
                    provider: SystemVoiceProvider.builtinProviderId,
                    modalityOverride: [.audioOutput]),
                isHidden: true)
        }
        if id.hasSuffix("/output") || id.hasSuffix("/system-tts") { return .systemTTS }
        if id.hasSuffix("/system-asr-online") { return .systemASROnline }
        if id.hasSuffix("/system-asr-offline") { return .systemASROffline }
        return .systemASR
    }

    /// Instance variant that resolves a bare sentinel by the picker's own
    /// modality preference (TTS context → System Voice).
    private func systemVirtualEntry(forMemberId id: String) -> ModelEntry {
        // A specific voice id → its real per-voice entry (localized voice name).
        if VoiceProviderResolver.selectedSystemVoiceId(id) != nil,
           let e = Self.systemEntry(for: id) { return e }
        if id.hasSuffix("/output") || id.hasSuffix("/system-tts") { return .systemTTS }
        if id.hasSuffix("/input") || id.hasSuffix("/system-asr") { return .systemASR }
        // Bare sentinel — pick by the picker's modality preference.
        if config.effectivePreferModality?.contains(where: { $0 == .audioOutput }) == true {
            return .systemTTS
        }
        return .systemASR
    }

    @ViewBuilder
    private func groupMemberRows(_ group: ModelGroup) -> some View {
        if group.memberEntryIds.isEmpty {
            Text("No models in this group")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.leading, 30)
                .padding(.vertical, 4)
        } else {
            ForEach(group.memberEntryIds, id: \.self) { entryId in
                // System member ids never resolve via store.entry — in a voice
                // context (audio preference active) render the virtual System
                // entry (selectable) instead of "Model not found". In non-voice
                // contexts (e.g. the session picker listing a voice group) fall
                // through to the unavailable row so System can't be bound as a
                // chat model.
                if VoiceProviderResolver.isSystemEntry(entryId), config.effectivePreferModality != nil {
                    expandedEntryRow(systemVirtualEntry(forMemberId: entryId), parentGroup: group)
                        .padding(.leading, 30)
                } else if let reason = memberUnavailableReason(entryId) {
                    unavailableMemberRow(entryId: entryId, reason: reason, group: group)
                        .padding(.leading, 30)
                } else if let entry = store.entry(for: entryId) {
                    expandedEntryRow(entry, parentGroup: group)
                        .padding(.leading, 30)
                }
            }
        }
    }

    @ViewBuilder
    private func expandedEntryRow(_ entry: ModelEntry, parentGroup: ModelGroup) -> some View {
        let isSystem = VoiceProviderResolver.isSystemEntry(entry.providerInstanceId)
        let isActive = (config.currentGroupId?() == parentGroup.id && config.currentEntryId?() == entry.id)
            || (isSystem && VoiceProviderResolver.isSystemEntry(config.currentEntryId?()))
        let disabled = config.isDisabled?(entry) ?? false

        HStack(spacing: 10) {
            Image(systemName: isActive ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 17))
                .foregroundStyle(isActive ? Color.accentColor : Color(UIColor.quaternaryLabel))

            providerDot(entry.model.provider)
                .opacity(disabled ? 0.4 : 1)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(entry.model.displayName)
                        .font(.subheadline)
                        .foregroundStyle(disabled ? Color(UIColor.tertiaryLabel) : Color(UIColor.label))
                    if disabled {
                        Text("unavailable", comment: "Modality-incompatible model tag")
                            .font(.system(size: 9, weight: .medium))
                            .foregroundStyle(.orange)
                    }
                }
                HStack(spacing: 4) {
                    if let instanceLabel = store.instance(for: entry.providerInstanceId)?.label {
                        Text(instanceLabel)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                        Text("·")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    Text(entry.model.id)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                if let instance = store.instance(for: entry.providerInstanceId),
                   let route = SubscriptionQuotaRoute(instance) {
                    SubscriptionQuotaHint(route: route, model: entry.model.id)
                }
            }

            Spacer()

            // [T-115-quota] 行尾额度（仅支持余额查询的 API-key 实例显示）。
            if config.useSessionDisplaySnapshots {
                if let inst = store.instance(for: entry.providerInstanceId) {
                    SessionPickerQuotaBadge(scope: sessionQuotaScope(inst), inHeader: false)
                }
            } else if let inst = store.instance(for: entry.providerInstanceId),
                      let q = quotaService.cachedQuota(instanceId: inst.id) {
                Text(q.displayText)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(quotaTint(q))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(quotaBackground(q))
                    .clipShape(Capsule())
            }

            if isActive {
                Text("Active")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.green)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color.green.opacity(0.1))
                    .clipShape(Capsule())
            }

            quickTestButton(entry)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            guard !disabled else { return }
            // [T-picker-provider-recency] 记住"这个会话上次用的供应商"。
            rememberProvider(entry.providerInstanceId)
            if let inGroup = config.onSelectInGroup {
                inGroup(entry, parentGroup)
            } else {
                config.onSelect?(entry)
            }
            dismissIfNeeded()
        }
        .contextMenu (menuItems: {
            Button {
                UIPasteboard.general.string = "entry:\(entry.compositeKey)"
                MinisToast.show(AppLocalizedFormat("Copied: %@", entry.model.displayName))
            } label: {
                Label(AppLocalized("Copy Shortcut Model ID"), systemImage: "link")
            }
        })
    }

    /// [T-ios-picker-prune-dangling-member] True when this member refers to an
    /// entry that no longer exists at all — the "Model not found" case, where
    /// the row can only render the bare id because there is nothing to resolve.
    ///
    /// Deliberately narrower than "unavailable". The other reasons
    /// (Hidden / Provider disabled / Not signed in / Provider not found) all
    /// describe a member whose entry is still present and whose row will come
    /// back the moment the user signs in or re-enables the provider; offering
    /// to delete those would turn a transient state into permanent config loss.
    /// Only a member with no entry behind it is safe to offer for removal.
    private func isDanglingMember(_ entryId: String) -> Bool {
        store.entry(for: entryId) == nil && Self.systemEntry(for: entryId) == nil
    }

    /// Drop one dangling member from a group.
    ///
    /// Routed through `store.updateGroup`, which diffs the prior member list
    /// against the new one and stamps `removedMembers[id] = now`. That
    /// tombstone is what makes the removal survive the inbound union-merge on
    /// other devices — mutating `memberEntryIds` in place without it would let
    /// the next sync from a peer resurrect the row.
    private func removeDanglingMember(_ entryId: String, from group: ModelGroup) {
        guard var fresh = store.group(for: group.id) else { return }
        guard fresh.memberEntryIds.contains(entryId) else { return }
        fresh.memberEntryIds.removeAll { $0 == entryId }
        store.updateGroup(fresh)
        MinisToast.show(AppLocalized("Removed from group"))
    }

    @ViewBuilder
    private func unavailableMemberRow(entryId: String, reason: String, group: ModelGroup) -> some View {
        let entry = store.entry(for: entryId)
        HStack(spacing: 10) {
            Image(systemName: "circle")
                .font(.system(size: 17))
                .foregroundStyle(Color(UIColor.quaternaryLabel))

            if let entry {
                providerDot(entry.model.provider)
                    .opacity(0.4)

                VStack(alignment: .leading, spacing: 1) {
                    Text(entry.model.displayName)
                        .font(.subheadline)
                        .foregroundStyle(Color(UIColor.tertiaryLabel))
                    HStack(spacing: 4) {
                        if let instanceLabel = store.instance(for: entry.providerInstanceId)?.label {
                            Text(instanceLabel)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.tertiary)
                        }
                        Text("·")
                            .font(.caption2)
                            .foregroundStyle(.quaternary)
                        Text(reason)
                            .font(.caption2)
                            .foregroundStyle(.red.opacity(0.7))
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 1) {
                    Text(entryId.components(separatedBy: "/").last ?? entryId)
                        .font(.subheadline)
                        .foregroundStyle(Color(UIColor.tertiaryLabel))
                    Text(reason)
                        .font(.caption2)
                        .foregroundStyle(.red.opacity(0.7))
                }
            }

            Spacer()

            // [T-ios-picker-prune-dangling-member] A one-tap prune for members
            // whose entry is gone. The loader deliberately PRESERVES unresolved
            // UUID members (a member missing from the store may just be a
            // sync gap, not a stale id), so the app cannot prune these on its
            // own — which leaves the user looking at rows of raw UUIDs with no
            // way to clear them. This button is that way.
            //
            // Only for genuinely dangling members: see `isDanglingMember`.
            if isDanglingMember(entryId) {
                Button {
                    removeDanglingMember(entryId, from: group)
                } label: {
                    Image(systemName: "minus.circle.fill")
                        .font(.system(size: 17))
                        .foregroundStyle(.red.opacity(0.8))
                }
                // The row sits inside a tappable list; without this the button's
                // tap would also fall through to the row behind it.
                .buttonStyle(.borderless)
                .accessibilityLabel(AppLocalized("Remove from group"))
            }
        }
    }

    // MARK: - Instance Section

    @ViewBuilder
    private func instanceSection(_ item: (instance: ProviderInstance, entries: [ModelEntry])) -> some View {
        let isCollapsed = searchText.isEmpty && collapsedInstanceIds.contains(item.instance.id)
        // When collapsed, surface the currently-selected entry (if it lives in
        // this section) rather than blindly the first — so the active model stays
        // visible with its checkmark even while the section is folded.
        let collapsedEntry: [ModelEntry] = {
            if !isMulti, config.currentGroupId?() == nil, let eid = config.currentEntryId?() {
                // System selection may be the bare sentinel — match by row key.
                if VoiceProviderResolver.isSystemEntry(item.instance.id),
                   let sel = item.entries.first(where: { Self.systemRowKey($0.id) == Self.systemRowKey(eid) }) {
                    return [sel]
                }
                if let selected = item.entries.first(where: { $0.id == eid }) {
                    return [selected]
                }
            }
            return Array(item.entries.prefix(1))
        }()
        let visibleEntries = isCollapsed ? collapsedEntry : item.entries
        Section {
            ForEach(visibleEntries) { entry in
                entryRow(entry)
            }
            if isCollapsed && item.entries.count > 1 {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        _ = collapsedInstanceIds.remove(item.instance.id)
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 11, weight: .medium))
                        Text(AppLocalizedFormat("Show %lld models", Int64(item.entries.count)))
                            .font(.caption)
                    }
                    .foregroundStyle(.tint)
                }
            }
        } header: {
            HStack(spacing: 8) {
                Text(item.instance.label)
                Spacer()
                // [T-quota-header-balance] One balance per provider, on the
                // section header — NOT per model row. The label line stays
                // clean, and the number reads as "what this site costs",
                // which is what the user is deciding between.
                //
                // Order: name → balance → collapse button. The balance is
                // right-aligned but deliberately inset from the 28pt toggle
                // so the tap target is never shared.
                if config.useSessionDisplaySnapshots {
                    SessionPickerQuotaBadge(scope: sessionQuotaScope(item.instance), inHeader: true)
                } else if let q = quotaService.cachedQuota(instanceId: item.instance.id) {
                    Text(q.displayText)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(quotaTint(q))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(quotaBackground(q))
                        .clipShape(Capsule())
                        .textCase(nil)
                }
                if let route = SubscriptionQuotaRoute(item.instance) {
                    SubscriptionQuotaHint(route: route, model: nil)
                }
                if isMulti {
                    Button {
                        toggleAllEntries(in: item.entries)
                    } label: {
                        Text(allEntriesSelected(in: item.entries) ? "取消全选" : "全选")
                            .font(.caption)
                            .foregroundStyle(.tint)
                            .textCase(nil)
                    }
                    .buttonStyle(.plain)
                    .textCase(nil)
                }
                if searchText.isEmpty && item.entries.count > 1 {
                    let collapsed = collapsedInstanceIds.contains(item.instance.id)
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            if collapsed {
                                _ = collapsedInstanceIds.remove(item.instance.id)
                            } else {
                                collapsedInstanceIds.insert(item.instance.id)
                            }
                        }
                    } label: {
                        Image(systemName: collapsed ? "chevron.down" : "chevron.up")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 28, height: 28)
                            .background(Color(UIColor.tertiarySystemFill))
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .textCase(nil)
                }
            }
        }
    }

    /// [T-quota-threshold] Colour rules for the header pill:
    ///   green  = a real balance above the user's threshold
    ///   yellow = a real balance BELOW the user's threshold
    ///   grey   = month-to-date usage only (the site has no balance API, so
    ///            there is nothing to be "low" relative to)
    private func quotaTint(_ q: ProviderQuotaService.QuotaInfo) -> Color {
        if q.kind == .balance {
            return q.highlighted ? .yellow : .green
        }
        return .secondary
    }

    private func quotaBackground(_ q: ProviderQuotaService.QuotaInfo) -> Color {
        if q.kind == .balance {
            return (q.highlighted ? Color.yellow : Color.green).opacity(0.16)
        }
        return Color(UIColor.tertiarySystemFill)
    }

    // MARK: - Entry Row

    private func entryRow(_ entry: ModelEntry) -> some View {
        let disabled = config.isDisabled?(entry) ?? false
        // [T-115-picker-unlisted] An unlisted model (absentSince set: provider
        // no longer lists it) stays VISIBLE but cannot be chosen — routing
        // would 400 — same policy as group-member rows ("Not listed by
        // provider"). The session picker previously rendered it selectable.
        let unlisted = entry.isUnavailableFromProvider
        let traits = entry.displayTraits
        let isSelected: Bool = {
            if isMulti { return selectedEntryIds.contains(entry.id) }
            guard config.currentGroupId?() == nil, let eid = config.currentEntryId?() else { return false }
            // Built-in System entries select by their row key (voice / asr-online|
            // offline / auto), since the stored selection may be the bare sentinel;
            // regular entries match by exact id.
            if VoiceProviderResolver.isSystemEntry(entry.providerInstanceId) {
                return VoiceProviderResolver.isSystemEntry(eid)
                    && Self.systemRowKey(eid) == Self.systemRowKey(entry.id)
            }
            return eid == entry.id
        }()

        // Tap-gesture pattern (not a Button wrapper) so the trailing Quick Test
        // Button nests correctly — a Button inside a Button's label doesn't route
        // taps in SwiftUI.
        return HStack(spacing: 10) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 20))
                    .foregroundStyle(isSelected ? Color.accentColor : Color(UIColor.tertiaryLabel))

                Image(systemName: traits.iconSymbol)
                    .font(.system(size: 11))
                    .foregroundStyle(traits.tint)
                    .frame(width: 14)

                VStack(alignment: .leading, spacing: 1) {
                    Text(entry.model.displayName)
                        .font(.subheadline)
                        .foregroundStyle(disabled || unlisted ? Color(UIColor.tertiaryLabel) : Color(UIColor.label))
                    HStack(spacing: 4) {
                        // Subtitle from traits (e.g. "iOS built-in, works offline")
                        // for built-ins; the raw model id for cloud models.
                        Text(traits.subtitle ?? entry.model.id)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                        let badges = traits.subtitle == nil ? modalityBadges(entry.model) : []
                        if !badges.isEmpty {
                            Text("·")
                                .font(.caption2)
                                .foregroundStyle(.quaternary)
                            ForEach(badges, id: \.self) { badge in
                                Text(badge)
                                    .font(.system(size: 9, weight: .medium))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 4)
                                    .padding(.vertical, 1)
                                    .background(Color(UIColor.tertiarySystemFill))
                                    .clipShape(RoundedRectangle(cornerRadius: 3))
                            }
                        }
                        if disabled {
                            Text("unavailable", comment: "Modality-incompatible model tag")
                                .font(.system(size: 9, weight: .medium))
                                .foregroundStyle(.orange)
                        }
                        // [T-115-picker-unlisted] Provider stopped listing this
                        // model (absentSince set): surface it in the session
                        // picker exactly like the provider-detail page does, so
                        // "why can't I use GPT 6.1 Sol" is answerable from the
                        // picker itself rather than only in Settings.
                        if unlisted {
                            Text("Not listed by provider")
                                .font(.system(size: 9, weight: .medium))
                                .foregroundStyle(.red.opacity(0.8))
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Color.red.opacity(0.12))
                                .clipShape(RoundedRectangle(cornerRadius: 3))
                        }
                    }
                    if let instance = store.instance(for: entry.providerInstanceId),
                       let route = SubscriptionQuotaRoute(instance) {
                        SubscriptionQuotaHint(route: route, model: entry.model.id)
                    }
                }

                Spacer()

                if !isMulti, config.currentGroupId?() != nil,
                   config.currentEntryId?() == entry.id {
                    Text("Active")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.green)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.green.opacity(0.1))
                        .clipShape(Capsule())
                }

                if !unlisted {
                    quickTestButton(entry)
                }
        }
        .opacity(disabled || unlisted ? 0.55 : 1)
        .contentShape(Rectangle())
        .onTapGesture {
            guard !disabled, !unlisted else { return }
            // [T-picker-provider-recency] 同上：点这个供应商下的模型即记住它。
            if !isMulti { rememberProvider(entry.providerInstanceId) }
            if isMulti {
                toggleSelection(entry.id)
            } else {
                config.onSelect?(entry)
                dismissIfNeeded()
            }
        }
        .contextMenu (menuItems: {
            Button {
                UIPasteboard.general.string = "entry:\(entry.compositeKey)"
                MinisToast.show(AppLocalizedFormat("Copied: %@", entry.model.displayName))
            } label: {
                Label(AppLocalized("Copy Shortcut Model ID"), systemImage: "link")
            }
        })
    }

    // MARK: - Empty State

    private var emptySection: some View {
        Section {
            VStack(spacing: 8) {
                Image(systemName: searchText.isEmpty ? "cpu" : "magnifyingglass")
                    .font(.system(size: 28))
                    .foregroundStyle(.quaternary)
                Text(searchText.isEmpty ? "No models available" : "No results")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Text(searchText.isEmpty
                     ? "Configure providers in Settings to see models here."
                     : "Try a different search term.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
        }
    }

    // MARK: - Helpers

    private func dismissIfNeeded() {
        if config.dismissOnSelect { dismiss() }
    }

    @ViewBuilder
    private func providerDot(_ provider: String) -> some View {
        Circle()
            .fill(providerColor(provider))
            .frame(width: 6, height: 6)
    }

    private func providerColor(_ provider: String) -> Color {
        ModelEntry.providerTint(provider)
    }

    private func modalityBadges(_ model: LLMModel) -> [String] {
        let m = model.capabilities.supportedModalities
        var badges: [String] = []
        if m.contains(.imageInput)  { badges.append("img") }
        if m.contains(.audioInput)  { badges.append("audio") }
        if m.contains(.videoInput)  { badges.append("video") }
        if m.contains(.pdfInput)    { badges.append("pdf") }
        if m.contains(.imageOutput) { badges.append("img-out") }
        if m.contains(.audioOutput) { badges.append("audio-out") }
        if m.contains(.videoOutput) { badges.append("video-out") }
        return badges
    }

    private func selectableEntryIds(in entries: [ModelEntry]) -> Set<String> {
        let existing = config.existingIds?() ?? []
        return Set(entries.filter {
            !existing.contains($0.id)
                && !(config.isDisabled?($0) ?? false)
                && !$0.isUnavailableFromProvider
        }.map(\.id))
    }

    private func allEntriesSelected(in entries: [ModelEntry]) -> Bool {
        let ids = selectableEntryIds(in: entries)
        return !ids.isEmpty && ids.isSubset(of: selectedEntryIds)
    }

    private func toggleAllEntries(in entries: [ModelEntry]) {
        let ids = selectableEntryIds(in: entries)
        guard !ids.isEmpty else { return }
        // [T-picker-select-section] Exactly one state update for the entire
        // section, keyed by entry ID.
        // Same display names across providers remain independent entries.
        if ids.isSubset(of: selectedEntryIds) {
            selectedEntryIds.subtract(ids)
        } else {
            selectedEntryIds.formUnion(ids)
        }
    }

    private func toggleSelection(_ entryId: String) {
        if selectedEntryIds.contains(entryId) {
            selectedEntryIds.remove(entryId)
        } else {
            selectedEntryIds.insert(entryId)
        }
    }

    // MARK: - Cache-first loading [T-picker-cache-first]

    /// Serve the MainActor cache synchronously. Only scalar sort keys cross the
    /// worker; original models/instances and every UI/config closure stay here.
    @MainActor
    private func loadSections() {
        refreshGeneration &+= 1
        refreshTask?.cancel()
        let revision = store.configRevision
        let snapshotRevision = store.modelSnapshotRevision
        let existingIds = config.existingIds?()
        let key = makeCacheKey(existingIds: existingIds)
        let ticket = PickerBuildTicket(generation: refreshGeneration, revision: revision,
                                      snapshotRevision: snapshotRevision, key: key)

        if let cached = SectionCache.read(key: key, revision: revision, snapshotRevision: snapshotRevision) {
            sections = cached
            sectionsRevision = revision
            sectionsSnapshotRevision = snapshotRevision
            sectionsKey = key
            return
        }
        if sectionsRevision == revision, sectionsSnapshotRevision == snapshotRevision,
           sectionsKey == key, sections != nil { return }

        refreshTask = Task { @MainActor in
            // Yield helps presentation only; it is NOT the off-main boundary.
            await Task.yield()
            guard isCurrent(ticket) else { return }
            let entries = store.config.modelEntries
            let instances = store.instances
            let input = PickerSortInput.alphabetical(
                instances: instances.enumerated().map { offset, instance in
                    .init(id: instance.id, createdAt: instance.createdAt.timeIntervalSinceReferenceDate, offset: offset)
                },
                entries: entries.enumerated().map { offset, entry in
                    .init(instanceID: entry.providerInstanceId, modelID: entry.baseModel.id, offset: offset)
                })
            do {
                let alphabetical = try await sortWorker.sort(input)
                guard isCurrent(ticket) else { return }
                let sortedEntries = alphabetical[0].map { entries[$0] }
                let candidates = candidateEntries(from: sortedEntries, existingIds: existingIds)
                let captured = buildSections(from: candidates)
                let needsIndex = captured.contains {
                    !VoiceProviderResolver.isSystemEntry($0.instance.id) && $0.entries.count > 1
                }
                guard isCurrent(ticket) else { return }
                let index = needsIndex ? await ModelsDevAPI.prepareReleaseIndex() : nil
                guard isCurrent(ticket) else { return }
                let releaseInput = captureReleaseKeys(captured, index: index)
                guard isCurrent(ticket) else { return }
                let ranked = try await sortWorker.sort(releaseInput)
                guard isCurrent(ticket) else { return }
                let rebuilt: [InstanceSection] = zip(captured, ranked).map { section, offsets in
                    (section.instance, offsets.map { section.entries[$0] })
                }
                // No await between the final ticket check, cache write and UI
                // publish: a cancelled/old generation can never overwrite new.
                SectionCache.write(key: key, revision: revision, snapshotRevision: snapshotRevision, value: rebuilt)
                if sectionsRevision != revision || sectionsSnapshotRevision != snapshotRevision ||
                   sectionsKey != key || !sameSections(sections, rebuilt) {
                    sections = rebuilt
                    sectionsRevision = revision
                    sectionsSnapshotRevision = snapshotRevision
                    sectionsKey = key
                }
            } catch {
                // The pure worker only throws cancellation. Never publish a
                // partial order or fall back to doing the sort on MainActor.
                return
            }
        }
    }

    @MainActor
    private func isCurrent(_ ticket: PickerBuildTicket) -> Bool {
        guard !Task.isCancelled else { return false }
        let current = PickerBuildTicket(generation: refreshGeneration, revision: store.configRevision,
                                        snapshotRevision: store.modelSnapshotRevision, key: cacheKey)
        return ticket.accepts(current: current, cancelled: Task.isCancelled)
    }

    /// Only scalar Rank capture stays MainActor; disk/JSON/release-index build
    /// completed via the shared async catalog worker before this method runs.
    @MainActor
    private func captureReleaseKeys(_ captured: [InstanceSection], index: ModelsDevAPI.ReleaseIndex?) -> PickerSortInput {
        return .release(sections: captured.map { section in
            let preserve = VoiceProviderResolver.isSystemEntry(section.instance.id) || section.entries.count < 2
            return section.entries.enumerated().map { offset, entry in
                PickerSortInput.ReleaseKey(modelID: entry.baseModel.id,
                    rank: preserve ? nil : ModelReleaseIndex.rank(modelId: entry.baseModel.id,
                        displayName: entry.baseModel.displayName, contextWindow: entry.baseModel.contextWindow,
                        index: index), offset: offset)
            }
        })
    }

    private func sameSections(_ a: [InstanceSection]?, _ b: [InstanceSection]) -> Bool {
        guard let a, a.count == b.count else { return false }
        for (x, y) in zip(a, b) {
            if x.instance.id != y.instance.id { return false }
            if x.entries.count != y.entries.count { return false }
            if !zip(x.entries, y.entries).allSatisfy({ $0.id == $1.id }) { return false }
        }
        return true
    }

    private func seedCollapse() {
        // [T-picker-cache-first] Nothing to seed from until rows exist; on the
        // cold path this is re-run once the first build publishes.
        guard !collapseSeeded, sections != nil else { return }
        collapseSeeded = true
        // Voice pickers (Voice Input / Output group binding, or an explicit audio
        // modality preference) exist specifically to browse and add TTS/ASR voices.
        // Dedicated voice providers carry many rows (Azure TTS ~39 voices, Doubao
        // 8, MiMo 9), so the default ">1 model → collapse to one row + Show N"
        // behavior hid every voice but the first behind a disclosure — users
        // reported the voices as "missing" from the Add Models list. In a voice
        // scenario, keep all sections expanded so every voice is immediately
        // visible. Non-voice pickers are unaffected.
        let prefs = config.effectivePreferModality
        let isVoiceScenario = prefs?.contains { $0 == .audioInput || $0 == .audioOutput } == true
        guard !isVoiceScenario else {
            collapsedInstanceIds = []
            return
        }
        var ids = Set<String>()
        // System is now an ordinary entry in the section list (its synthetic
        // instance), so this single loop collapses it too when it has >1 model
        // (the ~60 voice roster shouldn't fill the list).
        // [T-picker-cache-first] Seeds from whatever is loaded now; re-seeded
        // when the first async build lands (see `.onChange(of: sections)`).
        for item in (sections ?? []) where item.entries.count > 1 {
            ids.insert(item.instance.id)
        }
        collapsedInstanceIds = ids
    }
}
