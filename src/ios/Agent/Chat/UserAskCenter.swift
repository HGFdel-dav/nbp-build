//
//  UserAskCenter.swift
//  Minis
//
//  [T-user-ask] Host-adapted port of the official 1.16 runtime
//  (OpenMinis/OpenMinis@57175b98 Agent/Chat/UserAskCenter.swift).
//
//  What is official verbatim logic: the live-ask table, the one-shot
//  continuation wait, task-cancellation -> .stopped dismissal, the wall-clock
//  tick, first-come-first-served resolution, wizard submit, notification
//  categories/actions (UserAskNotificationPlan) and notification answers.
//
//  Host differences (all in this file, none change the user-facing rules):
//  - AppLogger is the host struct; alerts use UIApplication.shared state
//    instead of the official AppLifecycle/KeepAlive helpers (this branch has
//    no such types).
//  - Notification categories have no host `NotificationCategoryCenter`:
//    `mergeCategories` reads the current set and writes it back with only
//    OUR category ids added/replaced/removed, so other features' categories
//    are never dropped.
//  - Every asynchronous notification step (authorization -> settings ->
//    add callback) re-checks `UserAskSettings.load().notifyInBackground`,
//    the ask's state/question and app state. Switching the background-
//    notification setting off bumps a delivery token and removes only the
//    pending asks' delivered/pending notification ids.
//  - Deferred asks (programmatic silent turns) deliver their answer through
//    the owning AIChatViewModel registered here (official uses ViewModelCache
//    + RawMessage snapshots, which this branch does not have).
//  - Pending asks are restored from UserAskRecordStore at launch/activation;
//    if no tool call is waiting any more, the result is handed to the
//    registered owner (if any) and otherwise stays persisted for the card.

import Foundation
import UIKit
import UserNotifications

@MainActor
protocol UserAskSessionDelivering: AnyObject {
    /// A deferred ask was answered / dismissed and its tool result is final.
    func deliverUserAskDeferred(_ ask: PendingAsk, json: String)
    /// A restored ask resolved with no live tool call waiting in this process.
    func deliverUserAskRecovered(_ ask: PendingAsk, json: String)
}

@MainActor
final class UserAskCenter: ObservableObject {
    static let shared = UserAskCenter()

    /// Live asks by requestId (pending and recently resolved, for the card).
    @Published private(set) var asks: [String: PendingAsk] = [:]
    private var requestIdByToolUse: [String: String] = [:]
    private var records: [String: UserAskRecord] = [:]
    private var waiters: [String: CheckedContinuation<String, Never>] = [:]
    /// Asks whose tool call is running in this process. The agent loop owns
    /// their delivery; recovery must never deliver them too.
    private var inProcess: Set<String> = []
    private var tickTask: Task<Void, Never>?
    private var dynamicCategories: [String: UserAskNotificationCategorySpec] = [:]
    private let store = UserAskRecordStore()
    private let logger = AppLogger(category: "UserAsk")
    private var observers: [NSObjectProtocol] = []
    /// Debug asks kept in memory only.
    private var ephemeral: Set<String> = []
    /// One token per in-flight notification delivery for a request.
    private var deliveryTokens: [String: UUID] = [:]
    private var lastNotifyInBackground: Bool

    private struct WeakOwner {
        weak var vm: UserAskSessionDelivering?
    }
    private var owners: [String: WeakOwner] = [:]

    private init() {
        lastNotifyInBackground = UserAskSettings.load().notifyInBackground
        // [T-user-ask-no-policy] Drop the stored "Always allow" rules and the
        // removed auto-default mode once, so neither can take effect again.
        let purged = UserAskSettings.purgeLegacyKeys()
        if !purged.isEmpty { logger.info("[UserAsk] removed legacy settings \(purged)") }
        registerStaticCategories()
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in UserAskCenter.shared.appDidEnterBackground() }
        })
        observers.append(nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in UserAskCenter.shared.appDidBecomeActive() }
        })
        observers.append(nc.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in UserAskCenter.shared.userAskSettingsMayHaveChanged() }
        })
        restorePendingFromStore()
    }

    // MARK: - Lookup

    func ask(forToolUseId id: String?) -> PendingAsk? {
        guard let id, let rid = requestIdByToolUse[id] else { return nil }
        return asks[rid]
    }

    func pendingAsks(inSession sessionId: String) -> [PendingAsk] {
        asks.values.filter { $0.sessionId == sessionId && $0.state == .pending }
    }

    func hasPendingAsk(inSession sessionId: String?) -> Bool {
        guard let sessionId else { return false }
        return asks.values.contains { $0.sessionId == sessionId && $0.state == .pending }
            || store.all().values.contains { $0.ask.sessionId == sessionId && $0.ask.state == .pending && !$0.ask.consumed }
    }

    func registerOwner(_ owner: UserAskSessionDelivering, sessionId: String) {
        owners[sessionId] = WeakOwner(vm: owner)
    }

    // MARK: - Start and wait

    /// Register a new ask. Persists first; the card appears as soon as
    /// `asks` publishes; a notification follows if the app is not active.
    /// [T-user-ask-no-policy] Nothing is settled up front - every question,
    /// confirm included, waits for the user.
    func begin(_ record: UserAskRecord) {
        var r = record
        if let first = (0..<r.ask.questions.count).first(where: { !r.ask.submitted.contains($0) }) {
            r.ask.currentIndex = first
            Self.preselectRecommended(&r.ask, at: first)
        }
        persist(r)
        // [T-user-ask-deferred] A deferred ask has no tool call waiting on it.
        if !r.ask.isDeferred { inProcess.insert(r.ask.requestId) }
        asks[r.ask.requestId] = r.ask
        requestIdByToolUse[r.ask.toolCallId] = r.ask.requestId
        // Register the answer category now, well before any notification uses
        // it: registration is asynchronous and a category that is not in place
        // yet shows the notification without its buttons.
        let s = settings
        let specs = UserAskNotificationPlan.dynamicCategories(for: r.ask, otherTitle: AppLocalized("Other…"))
        if s.notifyInBackground, !specs.isEmpty {
            specs.forEach { dynamicCategories[$0.id] = $0 }
            mergeCategories(specs.map(makeCategory))
        }
        logger.info("[UserAsk] BEGIN req=\(r.ask.requestId.prefix(8)) tool=\(r.ask.toolCallId.prefix(16)) sid=\(r.ask.sessionId.prefix(8)) questions=\(r.ask.questions.count) types=\(r.ask.questions.map(\.type.rawValue)) timeout=\(r.ask.timeoutMinutes)m state=\(r.ask.state.rawValue)")
        guard r.ask.state == .pending else { return }
        startTicking()
        if appIsAway { postNotification(for: r.ask) }
    }

    /// [T-user-ask-deferred] Start a deferred ask: only one stays open per
    /// conversation, so an older open deferred card is closed as replaced.
    func beginDeferred(_ record: UserAskRecord) {
        let older = asks.values.filter {
            $0.sessionId == record.ask.sessionId && $0.isDeferred && $0.state == .pending
        }
        for ask in older { dismiss(requestId: ask.requestId, reason: .replacedByNewAsk) }
        begin(record)
    }

    /// Suspend until the ask resolves; returns the tool_result JSON. Stop
    /// (task cancellation) resolves it as cancelled. One-shot: `finish`
    /// removes the continuation before resuming, and every resolve path is
    /// gated on `state == .pending`, so it can never be resumed twice.
    func wait(requestId: String) async -> String {
        if let ask = asks[requestId], ask.state.isTerminal, let json = ask.resultJSON { return json }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<String, Never>) in
                if let ask = asks[requestId], ask.state.isTerminal, let json = ask.resultJSON {
                    c.resume(returning: json)
                } else {
                    waiters[requestId] = c
                    if Task.isCancelled {
                        Task { @MainActor in UserAskCenter.shared.dismiss(requestId: requestId, reason: .stopped) }
                    }
                }
            }
        } onCancel: {
            Task { @MainActor in UserAskCenter.shared.dismiss(requestId: requestId, reason: .stopped) }
        }
    }

    // MARK: - Card actions

    /// `userAction: false` for the card's own preselection of the
    /// recommended option — that must not restart the wall-clock countdown.
    func updateAnswer(requestId: String, index: Int, _ answer: UserAskAnswer, userAction: Bool = true) {
        mutate(requestId) { ask in
            ask.setAnswer(answer, at: index)
            if userAction { ask.noteInteraction(at: Date()) }
        }
    }

    func noteInteraction(requestId: String) {
        mutate(requestId) { $0.noteInteraction(at: Date()) }
    }

    func goTo(requestId: String, index: Int) {
        mutate(requestId) { ask in ask.goTo(index, now: Date()) }
    }

    /// "Next" / "Submit" on one question. When every question is settled
    /// the ask resolves; otherwise the wizard moves to the next unsettled one.
    func submitQuestion(requestId: String, index: Int) {
        var resolveNow = false
        mutate(requestId) { ask in
            switch ask.submit(index, now: Date()) {
            case .rejected: break
            case .advanced(let next): Self.preselectRecommended(&ask, at: next)
            case .complete: resolveNow = true
            }
        }
        if resolveNow { resolveAnswered(requestId: requestId, source: .app) }
    }

    /// A confirm button: records the choice and submits that question.
    func confirm(requestId: String, index: Int, choice: UserAskConfirmChoice, note: String? = nil) {
        guard var a = asks[requestId]?.answers[safe: index] else { return }
        a.confirmChoice = choice
        if choice == .deny, let note { a.note = note }
        updateAnswer(requestId: requestId, index: index, a)
        submitQuestion(requestId: requestId, index: index)
    }

    /// §9.5: the recommended (first) option starts selected so one tap on
    /// Next accepts it — only on an untouched single-choice question, and
    /// not as an interaction (the countdown keeps running).
    static func preselectRecommended(_ ask: inout PendingAsk, at index: Int) {
        guard ask.questions.indices.contains(index) else { return }
        let q = ask.questions[index]
        guard q.type == .options, !q.multiSelect, let options = q.options, !options.isEmpty else { return }
        let a = ask.answers[index]
        guard a.selected.isEmpty, !a.delegated, (a.otherText ?? "").isEmpty else { return }
        ask.answers[index].selected = [0]
    }

    // MARK: - Dismissal

    /// Stop, a new user message in the same session, or an explicit close.
    func dismiss(requestId: String, reason: UserAskDismissReason) {
        var changed = false
        mutate(requestId) { changed = $0.resolveDismissed(reason) }
        if changed {
            logger.info("[UserAsk] DISMISSED req=\(requestId.prefix(8)) reason=\(reason.rawValue)")
            finish(requestId)
        }
    }

    func dismissPending(inSession sessionId: String, reason: UserAskDismissReason) {
        for ask in pendingAsks(inSession: sessionId) {
            // [T-user-ask-deferred] Stop ends the running wait; a deferred card
            // belongs to no running call and stays open. A new user message
            // still replaces it (the user answered in their own words).
            if reason == .stopped, ask.isDeferred { continue }
            dismiss(requestId: ask.requestId, reason: reason)
        }
    }

    /// Stop from the UI: ends every wait in this session now (a checked
    /// continuation does not observe task cancellation on its own schedule).
    func dismissAllPendingForStop(sessionId: String?) {
        guard let sessionId else { return }
        dismissPending(inSession: sessionId, reason: .stopped)
    }

    // MARK: - Resolution

    private func resolveAnswered(requestId: String, source: UserAskAnswerSource) {
        var changed = false
        mutate(requestId) { changed = $0.resolveAnswered(source: source) }
        if changed {
            logger.info("[UserAsk] ANSWERED req=\(requestId.prefix(8)) source=\(source.rawValue) statuses=\(self.asks[requestId]?.resultStatuses.map(\.rawValue) ?? [])")
            finish(requestId)
        }
    }

    private func resolveTimedOut(requestId: String) {
        var changed = false
        mutate(requestId) { changed = $0.resolveTimedOut() }
        if changed {
            let statuses = asks[requestId]?.resultStatuses.map(\.rawValue) ?? []
            logger.info("[UserAsk] TIMED OUT req=\(requestId.prefix(8)) statuses=\(statuses) - nothing applied")
            finish(requestId)
        }
    }

    /// Every resolution ends here: persist, clear the notification and its
    /// category, hand the result to a waiting tool call — or, if none is
    /// waiting (restored ask / deferred), hand it to the session owner.
    private func finish(_ requestId: String) {
        removeNotification(requestId: requestId, dropDynamicCategory: !(asks[requestId]?.isDeferred ?? false))
        guard let ask = asks[requestId], let json = ask.resultJSON else { return }
        if let c = waiters.removeValue(forKey: requestId) {
            c.resume(returning: json)
        } else if ask.isDeferred {
            if let owner = owners[ask.sessionId]?.vm {
                owner.deliverUserAskDeferred(ask, json: json)
            }
        } else if !inProcess.contains(requestId), records[requestId] != nil {
            if let owner = owners[ask.sessionId]?.vm {
                owner.deliverUserAskRecovered(ask, json: json)
            }
        }
        if !asks.values.contains(where: { $0.state == .pending }) {
            tickTask?.cancel(); tickTask = nil
        }
    }

    /// The deferred answer has been handed on: keep the record no longer.
    func markDeferredConsumed(requestId: String) {
        mutate(requestId) { $0.consumed = true }
        store.remove(requestId)
        records.removeValue(forKey: requestId)
    }

    /// The agent loop persisted the tool_result for these tool calls: drop
    /// their records (idempotency is keyed by toolCallId from here on).
    func markDelivered(toolUseIds: [String]) {
        for id in toolUseIds {
            guard let rid = requestIdByToolUse[id] else { continue }
            if asks[rid]?.isDeferred == true, asks[rid]?.consumed == false { continue }
            mutate(rid) { $0.consumed = true }
            store.remove(rid)
            records.removeValue(forKey: rid)
            inProcess.remove(rid)
            logger.info("[UserAsk] DELIVERED req=\(rid.prefix(8)) tool=\(id.prefix(16))")
        }
    }

    // MARK: - Timeout

    private func startTicking() {
        guard tickTask == nil else { return }
        tickTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                self?.tick()
            }
        }
    }

    /// Wall clock: an ask that expired while the process was suspended
    /// resolves on the first tick after it wakes.
    private func tick() {
        let now = Date()
        for ask in asks.values where ask.isExpired(at: now) { resolveTimedOut(requestId: ask.requestId) }
    }

    // MARK: - State plumbing

    private func mutate(_ requestId: String, _ body: (inout PendingAsk) -> Void) {
        guard var ask = asks[requestId] ?? records[requestId]?.ask ?? store.record(requestId)?.ask else { return }
        body(&ask)
        asks[requestId] = ask
        requestIdByToolUse[ask.toolCallId] = requestId
        var r = records[requestId] ?? store.record(requestId) ?? UserAskRecord(ask: ask)
        r.ask = ask
        persist(r)
    }

    private func persist(_ r: UserAskRecord) {
        records[r.ask.requestId] = r
        guard !ephemeral.contains(r.ask.requestId) else { return }
        store.save(r)
    }

    private func restorePendingFromStore() {
        let now = Date()
        var restored = false
        for (rid, r) in store.all() {
            guard r.ask.state == .pending, r.ask.consumed == false else { continue }
            if r.ask.isExpired(at: now) {
                records[rid] = r
                asks[rid] = r.ask
                requestIdByToolUse[r.ask.toolCallId] = rid
                resolveTimedOut(requestId: rid)
                continue
            }
            records[rid] = r
            asks[rid] = r.ask
            requestIdByToolUse[r.ask.toolCallId] = rid
            restored = true
        }
        if restored { startTicking() }
    }

    // MARK: - Notifications (§10)

    private var settings: UserAskSettings { UserAskSettings.load() }

    private var appIsAway: Bool {
        UIApplication.shared.applicationState != .active
    }

    private func registerStaticCategories() {
        let specs = UserAskNotificationPlan.staticCategories(titles: (
            cancel: AppLocalized("Cancel"), allow: AppLocalized("Allow"), open: AppLocalized("Open App")))
        mergeCategories(specs.map(makeCategory))
    }

    private func makeCategory(_ spec: UserAskNotificationCategorySpec) -> UNNotificationCategory {
        let actions: [UNNotificationAction] = spec.actions.map { a in
            var options: UNNotificationActionOptions = []
            if a.requiresAuthentication { options.insert(.authenticationRequired) }
            if a.opensApp { options.insert(.foreground) }
            switch a.kind {
            case .textInput:
                return UNTextInputNotificationAction(identifier: a.id, title: a.title, options: options,
                                                     textInputButtonTitle: AppLocalized("Send"),
                                                     textInputPlaceholder: AppLocalized("Your answer"))
            case .button:
                return UNNotificationAction(identifier: a.id, title: a.title, options: options)
            }
        }
        return UNNotificationCategory(identifier: spec.id, actions: actions, intentIdentifiers: [],
                                      hiddenPreviewsBodyPlaceholder: AppLocalized("A question is waiting for your answer"),
                                      options: [])
    }

    /// Read-modify-write of the notification category set, touching ONLY the
    /// identifiers in `add` and `remove`. Other features' categories survive.
    private func mergeCategories(_ add: [UNNotificationCategory], remove: Set<String> = []) {
        guard !add.isEmpty || !remove.isEmpty else { return }
        let newIds = Set(add.map(\.identifier))
        let center = UNUserNotificationCenter.current()
        center.getNotificationCategories { existing in
            var set = Set<UNNotificationCategory>(existing.filter { !remove.contains($0.identifier) && !newIds.contains($0.identifier) })
            set.formUnion(add)
            center.setNotificationCategories(set)
        }
    }

    /// Shows the question the ask is on (the first not yet answered), under
    /// that question's own identifier, and clears any other question of the
    /// same request still in Notification Center, so one notification per ask
    /// is on screen. Every async step re-checks the live setting and state.
    private func postNotification(for ask: PendingAsk, sound: Bool = true) {
        let s = settings
        guard s.notifyInBackground, appIsAway, ask.state == .pending, !ask.isExpired(at: Date()),
              let index = UserAskNotificationPlan.notifiedIndex(ask) else { return }
        let latest = asks[ask.requestId] ?? ask
        if latest.notifiedIndex == index { return }
        let locked = SessionLockStore.shared.isProtectionActive(for: ask.sessionId)
        let categoryId = UserAskNotificationPlan.categoryId(for: ask, locked: locked)
        if !locked,
           let spec = UserAskNotificationPlan.dynamicCategory(for: ask, otherTitle: AppLocalized("Other…"), sendTitle: AppLocalized("Send")),
           categoryId == spec.id {
            dynamicCategories[spec.id] = spec
            mergeCategories([makeCategory(spec)])
        }
        let content = UNMutableNotificationContent()
        let q = ask.questions[index]
        let title: String
        if q.type == .confirm {
            title = q.risk == .high ? AppLocalized("Needs your approval · High risk") : AppLocalized("Needs your approval")
        } else {
            title = AppLocalized("Needs your answer")
        }
        content.title = "\(UserAskNotificationPlan.actionMarker) \(title)"
        if let t = ask.sessionTitle, !t.isEmpty { content.subtitle = t }
        content.body = locked ? AppLocalized("This session is locked") : Self.notificationBody(ask)
        content.sound = sound ? .default : nil
        content.threadIdentifier = "minis.ask.\(ask.sessionId)"
        content.categoryIdentifier = categoryId
        content.userInfo = ["sessionId": ask.sessionId, "userAskRequestId": ask.requestId,
                            "userAskQuestionIndex": index]
        let identifier = UserAskNotificationPlan.notificationId(requestId: ask.requestId, index: index)
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        let center = UNUserNotificationCenter.current()
        let others = UserAskNotificationPlan.allNotificationIds(requestId: ask.requestId, questionCount: ask.questions.count)
            .filter { $0 != identifier }
        center.removeDeliveredNotifications(withIdentifiers: others)
        center.removePendingNotificationRequests(withIdentifiers: others)
        let token = UUID()
        deliveryTokens[ask.requestId] = token
        let requestId = ask.requestId
        center.getNotificationSettings { [weak self] settings in
            DispatchQueue.main.async {
                guard let self else { return }
                guard self.deliveryStillValid(token: token, requestId: requestId, index: index) else {
                    self.invalidateDelivery(token: token, requestId: requestId, index: index, identifier: identifier)
                    return
                }
                if settings.authorizationStatus == .notDetermined {
                    center.requestAuthorization(options: [.alert, .sound, .badge]) { [weak self] granted, _ in
                        DispatchQueue.main.async {
                            guard let self else { return }
                            guard self.deliveryStillValid(token: token, requestId: requestId, index: index) else {
                                self.invalidateDelivery(token: token, requestId: requestId, index: index, identifier: identifier)
                                return
                            }
                            guard granted else {
                                self.clearToken(token: token, requestId: requestId)
                                return
                            }
                            center.getNotificationSettings { refreshed in
                                DispatchQueue.main.async {
                                    self.addNotification(request, identifier: identifier, requestId: requestId,
                                                         index: index, token: token, settings: refreshed, center: center)
                                }
                            }
                        }
                    }
                    return
                }
                self.addNotification(request, identifier: identifier, requestId: requestId,
                                     index: index, token: token, settings: settings, center: center)
            }
        }
        logger.info("[UserAsk] NOTIFY req=\(ask.requestId.prefix(8)) q=\(index + 1)/\(ask.questions.count) category=\(categoryId) sound=\(sound)")
    }

    private func isObsolete(requestId: String, index: Int) -> Bool {
        let s = UserAskSettings.load()
        guard s.notifyInBackground else { return true }
        guard let ask = asks[requestId], ask.state == .pending, !ask.isExpired(at: Date()) else { return true }
        guard UserAskNotificationPlan.notifiedIndex(ask) == index else { return true }
        return UIApplication.shared.applicationState == .active
    }

    private func deliveryStillValid(token: UUID, requestId: String, index: Int) -> Bool {
        guard deliveryTokens[requestId] == token else { return false }
        return !isObsolete(requestId: requestId, index: index)
    }

    private func clearToken(token: UUID, requestId: String) {
        if deliveryTokens[requestId] == token { deliveryTokens[requestId] = nil }
    }

    /// Called at every async boundary when a delivery is no longer valid. If a
    /// newer delivery owns this request (token differs) leave the notification
    /// alone; if the setting/ask is obsolete remove only our identifier.
    private func invalidateDelivery(token: UUID, requestId: String, index: Int, identifier: String) {
        let ownsToken = deliveryTokens[requestId] == token
        if ownsToken { deliveryTokens[requestId] = nil }
        guard ownsToken else { return }
        if isObsolete(requestId: requestId, index: index) {
            let center = UNUserNotificationCenter.current()
            center.removeDeliveredNotifications(withIdentifiers: [identifier])
            center.removePendingNotificationRequests(withIdentifiers: [identifier])
        }
    }

    private func addNotification(_ request: UNNotificationRequest, identifier: String,
                                 requestId: String, index: Int, token: UUID,
                                 settings: UNNotificationSettings, center: UNUserNotificationCenter) {
        guard deliveryTokens[requestId] == token else { return }
        guard !isObsolete(requestId: requestId, index: index) else {
            invalidateDelivery(token: token, requestId: requestId, index: index, identifier: identifier)
            return
        }
        guard settings.authorizationStatus == .authorized,
              settings.alertSetting == .enabled,
              settings.alertStyle != .none else {
            clearToken(token: token, requestId: requestId)
            logger.info("[UserAsk] NOTIFY skipped req=\(requestId.prefix(8)) — notifications not authorized")
            return
        }
        center.add(request) { [weak self] error in
            DispatchQueue.main.async {
                guard let self else { return }
                guard self.deliveryTokens[requestId] == token else {
                    // The delivery was cancelled by the setting turning off
                    // while center.add was in flight: nothing owns this
                    // request now, so take our notification back out.
                    if self.deliveryTokens[requestId] == nil, !UserAskSettings.load().notifyInBackground {
                        center.removePendingNotificationRequests(withIdentifiers: [identifier])
                        center.removeDeliveredNotifications(withIdentifiers: [identifier])
                    }
                    return
                }
                self.deliveryTokens[requestId] = nil
                if let error {
                    self.logger.warning("[UserAsk] notification failed: \(error.localizedDescription)")
                    return
                }
                guard !self.isObsolete(requestId: requestId, index: index) else {
                    center.removePendingNotificationRequests(withIdentifiers: [identifier])
                    center.removeDeliveredNotifications(withIdentifiers: [identifier])
                    return
                }
                self.mutate(requestId) { ask in
                    if ask.state == .pending, UserAskNotificationPlan.notifiedIndex(ask) == index {
                        ask.notifiedIndex = index
                    }
                }
                self.logger.info("[UserAsk] NOTIFIED req=\(requestId.prefix(8)) q=\(index + 1) id=\(identifier)")
            }
        }
    }

    static func notificationBody(_ ask: PendingAsk) -> String { UserAskNotificationPlan.body(ask) }

    private func removeNotification(requestId: String, dropDynamicCategory: Bool = true) {
        deliveryTokens[requestId] = nil
        let center = UNUserNotificationCenter.current()
        let count = (asks[requestId] ?? records[requestId]?.ask ?? store.record(requestId)?.ask)?.questions.count ?? UserAskParser.maxQuestions
        let ids = UserAskNotificationPlan.allNotificationIds(requestId: requestId, questionCount: count)
        center.removeDeliveredNotifications(withIdentifiers: ids)
        center.removePendingNotificationRequests(withIdentifiers: ids)
        let catIds = UserAskNotificationPlan.dynamicCategoryIds(requestId: requestId, questionCount: count)
        for id in catIds { dynamicCategories.removeValue(forKey: id) }
        if dropDynamicCategory, !catIds.isEmpty {
            mergeCategories([], remove: Set(catIds))
        }
    }

    /// Cancel every notification delivery for a pending ask because the
    /// "Notify when in the background" switch was turned off. Tokens are
    /// bumped first so late async callbacks see themselves as obsolete and
    /// remove anything they add. Only this feature's ids are touched.
    private func cancelAllPendingNotificationsForSettingOff() {
        let center = UNUserNotificationCenter.current()
        deliveryTokens.removeAll()
        for var ask in asks.values where ask.state == .pending {
            let ids = UserAskNotificationPlan.allNotificationIds(requestId: ask.requestId, questionCount: ask.questions.count)
            center.removeDeliveredNotifications(withIdentifiers: ids)
            center.removePendingNotificationRequests(withIdentifiers: ids)
            if ask.notifiedIndex != nil {
                ask.notifiedIndex = nil
                asks[ask.requestId] = ask
                var r = records[ask.requestId] ?? store.record(ask.requestId) ?? UserAskRecord(ask: ask)
                r.ask = ask
                persist(r)
            }
        }
    }

    private func userAskSettingsMayHaveChanged() {
        let on = settings.notifyInBackground
        guard on != lastNotifyInBackground else { return }
        lastNotifyInBackground = on
        if !on {
            cancelAllPendingNotificationsForSettingOff()
        } else if appIsAway {
            for ask in asks.values where ask.state == .pending { postNotification(for: ask) }
        }
    }

    private func appDidEnterBackground() {
        for ask in asks.values where ask.state == .pending { postNotification(for: ask) }
    }

    private func appDidBecomeActive() {
        // The card is on screen again; the notification would only go stale.
        deliveryTokens.removeAll()
        let center = UNUserNotificationCenter.current()
        for ask in asks.values where ask.state == .pending {
            center.removeDeliveredNotifications(withIdentifiers:
                UserAskNotificationPlan.allNotificationIds(requestId: ask.requestId, questionCount: ask.questions.count))
        }
        registerStaticCategories()
        tick()
    }

    enum NotificationOutcome { case notUserAsk, handled, openApp }

    /// A notification action for a user_ask request. First come, first
    /// served: an ask already resolved (in the app, by timeout, or
    /// superseded) ignores it and just clears the notification.
    func handleNotificationResponse(_ response: UNNotificationResponse) -> NotificationOutcome {
        let info = response.notification.request.content.userInfo
        guard let requestId = info["userAskRequestId"] as? String else { return .notUserAsk }
        let action = response.actionIdentifier
        logger.info("[UserAsk] NOTIFICATION action=\(action) req=\(requestId.prefix(8))")
        if action == UNNotificationDismissActionIdentifier { return .handled }  // swiped away: keep waiting
        if action == UNNotificationDefaultActionIdentifier || action == UserAskNotificationPlan.actionOpen {
            return .openApp
        }
        return answerAction(requestId: requestId, questionIndex: info["userAskQuestionIndex"] as? Int ?? 0,
                            action: action, text: (response as? UNTextInputNotificationResponse)?.userText)
    }

    /// The answer half of a notification action, by its ids: an option, typed
    /// text, Allow / Cancel, moving a multi-question ask on, and ignoring an
    /// answer for a question that is no longer the open one or for an ask
    /// already resolved elsewhere (first come, first served).
    func answerAction(requestId: String, questionIndex index: Int, action: String, text: String?,
                      source: UserAskAnswerSource = .notification) -> NotificationOutcome {
        guard var ask = asks[requestId] ?? store.record(requestId)?.ask else {
            removeNotification(requestId: requestId)
            return .handled
        }
        if asks[requestId] == nil { asks[requestId] = ask; requestIdByToolUse[ask.toolCallId] = requestId }
        guard ask.state == .pending, !ask.isExpired(at: Date()) else {
            logger.info("[UserAsk] notification answer ignored — already \(ask.state.rawValue)")
            tick()
            removeNotification(requestId: requestId)
            return .handled
        }
        guard questionsContain(ask, index), index == UserAskNotificationPlan.notifiedIndex(ask) else {
            logger.info("[UserAsk] notification answer for q\(index + 1) ignored")
            if appIsAway { postNotification(for: ask, sound: false) }
            return .handled
        }
        var a = ask.answers[index]
        if let idx = UserAskNotificationPlan.optionIndex(fromActionId: action), (ask.questions[index].options ?? []).indices.contains(idx) {
            a.selected = [idx]
            a.otherText = nil
        } else if action == UserAskNotificationPlan.actionOther,
                  let text,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            a.otherText = text
            a.selected = []
        } else if action == UserAskNotificationPlan.actionAllow {
            a.confirmChoice = .approve
        } else if action == UserAskNotificationPlan.actionCancel {
            a.confirmChoice = .deny
        } else {
            return .openApp
        }
        ask.setAnswer(a, at: index)
        let outcome = ask.submit(index, now: Date())
        if case .advanced(let next) = outcome { Self.preselectRecommended(&ask, at: next) }
        asks[requestId] = ask
        requestIdByToolUse[ask.toolCallId] = requestId
        var r = records[requestId] ?? store.record(requestId) ?? UserAskRecord(ask: ask)
        r.ask = ask
        persist(r)
        switch outcome {
        case .rejected:
            // Not answerable from the notification (e.g. empty text): open
            // the card on this question.
            return .openApp
        case .advanced:
            logger.info("[UserAsk] NOTIFICATION q\(index + 1) answered — next question open")
            if appIsAway { postNotification(for: ask, sound: false) }
            return .handled
        case .complete:
            resolveAnswered(requestId: requestId, source: source)
            return .handled
        }
    }

    private func questionsContain(_ ask: PendingAsk, _ index: Int) -> Bool {
        ask.questions.indices.contains(index) && ask.answers.indices.contains(index)
    }

    /// [FEAT-261030-08] DEBUG ONLY: a live ask that is never saved.
    func beginEphemeralForDebug(_ record: UserAskRecord) {
        let rid = record.ask.requestId
        ephemeral.insert(rid)
        begin(record)
        let toolCallId = record.ask.toolCallId
        Task { @MainActor in
            _ = await self.wait(requestId: rid)
            self.markDelivered(toolUseIds: [toolCallId])
            self.ephemeral.remove(rid)
        }
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
