import Foundation
import UserNotifications
import UIKit

private let logger = AppLogger(category: "ScheduledJobRunner")

// [T-p2-minis-scheduled] The execution half of component B: arms a job's
// trigger (once / loop / cron / on-completion / immediate) as an in-process
// Task and, when it fires, lands the job's prompt on its target through
// component A (`submitProgrammaticPrompt`).
//
// Timers only execute in-process. Saved timers recover on next launch;
// insurance notifications remain reminders, never a claim of execution.

@MainActor
enum ScheduledJobRunner {

    static let sourceTag = "scheduled"

    // MARK: - Arm

    /// Arm (or re-arm) the job's trigger. Cancels any previous timer task.
    static func arm(_ job: AgentJob, firstFireAt: Date? = nil) {
        defer { ScheduledJobStore.shared.saveNow() }
        job.task?.cancel()
        job.task = nil
        guard job.isEnabled, job.state == .pending else {
            logger.info("[Sched] not arming \(job.logLabel) enabled=\(job.isEnabled)")
            return
        }
        switch job.trigger {
        case .immediate:
            job.nextFireAt = Date()
            job.task = Task { @MainActor in await fire(job) ; finishIfExhausted(job) }

        case .once(let after):
            let at = firstFireAt ?? Date().addingTimeInterval(after)
            job.nextFireAt = at
            scheduleInsurance(job, at: at)
            job.task = Task { @MainActor in
                guard await sleepUntil(at) else { return }
                await fire(job)
                guard !Task.isCancelled, job.isEnabled else { return }
                AgentJobRegistry.shared.finish(job.id, state: .done, result: nil, keepIfChildRunning: true)
            }

        case .loop(let interval, _):
            let first = firstFireAt ?? Date().addingTimeInterval(interval)
            job.nextFireAt = first
            scheduleInsurance(job, at: first)
            job.task = Task { @MainActor in
                var next = first
                while !Task.isCancelled {
                    guard await sleepUntil(next) else { return }
                    await fire(job)
                    guard !Task.isCancelled, job.isEnabled, job.state == .pending else { return }
                    if let r = job.remaining, r <= 0 {
                        AgentJobRegistry.shared.finish(job.id, state: .done, result: nil, keepIfChildRunning: true)
                        return
                    }
                    next = Date().addingTimeInterval(interval)
                    job.nextFireAt = next
                    ScheduledJobStore.shared.saveNow()
                    scheduleInsurance(job, at: next)
                }
            }

        case .cron(let hour, let minute, let days, let start, let end):
            guard let first = firstFireAt ?? nextCronDate(hour: hour, minute: minute, days: days, start: start, end: end, from: Date()) else {
                logger.info("[Sched] cron has no future fire (window ended) — finishing \(job.id.prefix(8))")
                AgentJobRegistry.shared.finish(job.id, state: .done, result: nil)
                return
            }
            job.nextFireAt = first
            scheduleInsurance(job, at: first)
            job.task = Task { @MainActor in
                var next = first
                while !Task.isCancelled {
                    guard await sleepUntil(next) else { return }
                    await fire(job)
                    guard !Task.isCancelled, job.isEnabled, job.state == .pending else { return }
                    guard let n = nextCronDate(hour: hour, minute: minute, days: days, start: start, end: end,
                                               from: Date().addingTimeInterval(60)) else {
                        AgentJobRegistry.shared.finish(job.id, state: .done, result: nil, keepIfChildRunning: true)
                        return
                    }
                    next = n
                    job.nextFireAt = n
                    ScheduledJobStore.shared.saveNow()
                    scheduleInsurance(job, at: n)
                }
            }

        case .onCompletion(let ofJobId):
            job.nextFireAt = nil
            job.task = Task { @MainActor in
                let seq = NotificationCenter.default.notifications(named: .agentJobDidFinish)
                for await note in seq {
                    if Task.isCancelled { return }
                    if (note.object as? String) == ofJobId { break }
                }
                guard !Task.isCancelled, job.isEnabled else { return }
                await fire(job, upstreamJobId: ofJobId)
                guard !Task.isCancelled, job.isEnabled else { return }
                AgentJobRegistry.shared.finish(job.id, state: .done, result: nil, keepIfChildRunning: true)
            }
        }
        logger.info("[Sched] ARMED \(job.logLabel) next=\(job.nextFireAt.map { Self.iso($0) } ?? "event")")
    }

    /// `run --id`: fire regardless of the trigger, off-schedule. The armed
    /// timer (if any) keeps its own cadence.
    static func fireNow(_ job: AgentJob) async -> [String: Any] {
        if case .childOfCurrent(let parent, _) = job.target,
           AgentToolSwitch.agents.isEnabled, job.state == .pending,
           !AgentJobRegistry.shared.hasSlot(parent: parent) {
            // A manual CLI call must not be held open for a busy parent.
            // fire() keeps the existing exclusive persistence claim, including
            // throughout the wait, so a second manual call cannot fire twice.
            Task { @MainActor in
                _ = await fire(job, manual: true)
                ScheduledJobStore.shared.saveNow()
            }
            return ["fired": false, "deferred": true, "session_id": NSNull()]
        }
        let sid = await fire(job, manual: true)
        ScheduledJobStore.shared.saveNow()
        return ["fired": sid != nil, "session_id": sid ?? NSNull()]
    }

    // MARK: - Fire

    /// Land the prompt on the target. Returns the session the prompt went to.
    @discardableResult
    private static func fire(_ job: AgentJob, upstreamJobId: String? = nil, manual: Bool = false) async -> String? {
        let registry = AgentJobRegistry.shared
        let persistence = ScheduledJobStore.shared
        func eligible() -> Bool {
            !Task.isCancelled && registry.job(id: job.id) === job &&
                job.state == .pending && (manual || job.isEnabled)
        }
        guard eligible(), persistence.begin(job, manual: manual) else { return nil }
        defer { persistence.end(job) }
        var prompt = job.prompt ?? ""
        if let up = upstreamJobId, let upstream = registry.job(id: up) {
            prompt = prompt.replacingOccurrences(of: "{{result}}", with: upstream.resultText ?? "")
        }
        // [T-scheduled-task-card] Wrap the injected turn in the callback
        // envelope so the UI renders it as a card instead of a right-aligned
        // user bubble — it is the scheduler firing, not something the user
        // typed. `scheduledEnvelope` keeps `roundPrefix`'s line inside the
        // body verbatim, so what the MODEL reads is unchanged.
        let text = scheduledEnvelope(job, prompt: prompt)
        cancelInsurance(job)

        switch job.target {
        case .new:
            guard let entry = resolveModel(for: job) else {
                logger.warning("[Sched] fire \(job.id.prefix(8)): no model to run on")
                registry.recordFire(job.id, sessionId: nil, ok: false)
                return nil
            }
            let session = await ChatStore.shared.createSession(modelId: entry.model.id,
                                                               title: job.label.map { "Scheduled · \($0)" },
                                                               source: sourceTag)
            if let override = job.modelEntryId, ProviderConfigStore.shared.entry(for: override) != nil {
                ProviderConfigStore.shared.setBinding(
                    SessionModelBinding(sessionId: session.id, primarySource: .directEntry(modelEntryId: override)),
                    for: session.id)
            }
            applyThinkingLevel(job, sessionId: session.id, entry: entry)
            let (vm, _) = ViewModelCache.shared.getOrCreate(for: session.id)
            await vm.loadSession()
            vm.sessionSource = sourceTag
            guard eligible() else { return nil }
            let outcome = vm.submitProgrammaticPrompt(text, origin: .job(jobId: job.id), silent: true,
                                                      presetToolCall: presetFor(job))
            logger.info("[Sched] FIRE \(job.logLabel) → new session \(session.id.prefix(8)) outcome=\(String(describing: outcome))")
            if case .rejected = outcome { registry.recordFire(job.id, sessionId: session.id, ok: false) }
            else { registry.recordFire(job.id, sessionId: session.id, ok: true) }
            return session.id

        case .followUp(let sid):
            guard await ChatStore.shared.getSession(sid) != nil else {
                logger.warning("[Sched] fire \(job.id.prefix(8)): follow-up session \(sid.prefix(8)) is gone — abort")
                registry.recordFire(job.id, sessionId: nil, ok: false)
                return nil
            }
            let (vm, fresh) = ViewModelCache.shared.getOrCreate(for: sid)
            if fresh || vm.messages.isEmpty { await vm.loadSession() }
            applyThinkingLevel(job, sessionId: sid, entry: vm.resolveCurrentEntry())
            guard eligible() else { return nil }
            let outcome = vm.submitProgrammaticPrompt(text, origin: .job(jobId: job.id), silent: true,
                                                      presetToolCall: presetFor(job))
            logger.info("[Sched] FIRE \(job.logLabel) → follow-up \(sid.prefix(8)) outcome=\(String(describing: outcome))")
            if case .rejected = outcome { registry.recordFire(job.id, sessionId: sid, ok: false) }
            else { registry.recordFire(job.id, sessionId: sid, ok: true) }
            return sid

        case .rerun(let sid, let messageId):
            // The sessions bridge blocks its caller with a semaphore and
            // hops to the main actor inside — never call it from here directly.
            let ok: Bool = await Task.detached {
                let dict = SessionsOffloadBridge.retryMessage(sessionId: sid, messageId: messageId, attachmentPaths: [])
                return (dict["ok"] as? Bool) ?? false
            }.value
            logger.info("[Sched] FIRE \(job.logLabel) → rerun \(sid.prefix(8))/\(messageId.prefix(8)) ok=\(ok)")
            registry.recordFire(job.id, sessionId: sid, ok: ok)
            return ok ? sid : nil

        case .childOfCurrent(let parentSid, _):
            // [T-agents-debug-only] Defence in depth behind the CLI check:
            // a job armed while Agents was on must not spawn a helper after
            // the switch went off (or in a Release build, where it is
            // always off). Recorded as a failed fire; no child is created.
            guard AgentToolSwitch.agents.isEnabled else {
                logger.warning("[Sched] fire \(job.id.prefix(8)): child-of-current refused — Sub Agents are off (Settings › Sub Agents)")
                registry.recordFire(job.id, sessionId: nil, ok: false)
                return nil
            }
            // Only scheduled children consume a sub-agent slot. Do not gate
            // regular follow-ups, reruns or new conversations on this queue.
            while !registry.hasSlot(parent: parentSid) {
                do { try await Task.sleep(nanoseconds: 2_000_000_000) } catch { return nil }
                guard eligible(), AgentToolSwitch.agents.isEnabled else { return nil }
            }
            guard eligible(), let slot = registry.reserve(parent: parentSid, tool: "sched:" + job.id) else { return nil }
            defer { registry.release(slot) }
            guard await ChatStore.shared.sessionExists(id: parentSid), eligible(), registry.holds(slot) else { return nil }
            let (parentVM, parentFresh) = ViewModelCache.shared.getOrCreate(for: parentSid)
            if parentFresh { await parentVM.loadSession() }
            guard eligible(), registry.holds(slot), AgentToolSwitch.agents.isEnabled else { return nil }
            guard let resolution = SubAgentModelResolver.resolve(subAgent: nil, parent: parentVM) else {
                logger.warning("[Sched] fire \(job.id.prefix(8)): parent has no model")
                registry.recordFire(job.id, sessionId: nil, ok: false)
                return nil
            }
            let title = job.label ?? job.title
            let session = await ChatStore.shared.createSession(modelId: resolution.entry.model.id,
                                                               title: AgentJobRegistry.childSessionTitle(title),
                                                               source: sourceTag,
                                                               parentSessionId: parentSid,
                                                               parentToolUseId: nil)
            ProviderConfigStore.shared.setBinding(
                SessionModelBinding(sessionId: session.id, primarySource: resolution.source), for: session.id)
            applyThinkingLevel(job, sessionId: session.id, entry: resolution.entry)
            let (child, _) = ViewModelCache.shared.getOrCreate(for: session.id, kind: .child)
            await child.loadSession()
            child.sessionSource = sourceTag
            child.helperConfig = HelperConfig(parentSessionId: parentSid, parentToolUseId: "",
                                              jobId: job.id, maxTurns: AIChatViewModel.helperMaxTurns,
                                              title: title, modelOrigin: resolution.origin)
            child.memoryEnabled = false
            child.suppressGeneralCompletionNotification = true
            child.browserTabPool = parentVM.browserTabPool
            job.modelOrigin = resolution.origin.rawValue
            // [T-agent-model-identity] A scheduled child has no parent block;
            // the job carries its identity so the completion callback and
            // the transcript page still say what it ran on.
            job.modelIdentity = HelperModelIdentity.make(resolution: resolution)
            guard eligible(), registry.holds(slot), AgentToolSwitch.agents.isEnabled else {
                await ChatStore.shared.deleteSession(session.id)
                return nil
            }
            let outcome = child.submitProgrammaticPrompt(text, origin: .job(jobId: job.id), silent: true,
                                                         presetToolCall: presetFor(job))
            logger.info("[Sched] FIRE \(job.logLabel) → child \(session.id.prefix(8)) of \(parentSid.prefix(8)) outcome=\(String(describing: outcome))")
            guard outcome == .sent else {
                registry.recordFire(job.id, sessionId: session.id, ok: false)
                return nil
            }
            // The registry's loop-end observer closes the job and runs
            // `then: .followUpParent`; the insurance notification covers a
            // kill in between (design §8.6).
            registry.markRunning(job.id, sessionId: session.id)
            JobInsuranceNotification.schedule(
                jobId: job.id,
                at: Date().addingTimeInterval(TimeInterval(AIChatViewModel.helperMaxMinutes * 60)),
                title: AppLocalized("Minis agent"),
                body: String(format: AppLocalized("The agent \"%@\" may have finished or been interrupted. Open to check."), title),
                userInfo: ["sessionId": parentSid, "childSessionId": session.id, "helperJobId": job.id])
            return session.id
        }
    }

    private static func presetFor(_ job: AgentJob) -> ScheduledPresetToolCallRequest? {
        guard let call = job.presetToolCall, call.isValid else { return nil }
        return ScheduledPresetToolCallRequest(jobId: job.id, call: call, title: job.label ?? job.title)
    }

    private static func finishIfExhausted(_ job: AgentJob) {
        if job.state == .pending {
            AgentJobRegistry.shared.finish(job.id, state: .done, result: nil, keepIfChildRunning: true)
        }
    }

    // MARK: - Pieces

    /// Structured prefix (schedule design §1.5): the model must know which
    /// fire this is, and how many remain, to decide when to wrap up.
    /// [T-scheduled-task-card] The scheduled firing wrapped as an
    /// `<agent_callback kind="scheduled">` envelope.
    ///
    /// The body is EXACTLY what used to be submitted — `roundPrefix(job) +
    /// prompt` — so the model's input is byte-identical to before this change.
    /// That is deliberate: the prompt instructs the model to decide from the
    /// remaining count whether to start wrapping up, and quietly relocating
    /// that fact into an XML attribute it may not attend to would be a
    /// behaviour change disguised as a display change. The attributes exist
    /// only so the card can show fire/remaining without re-parsing prose.
    static func scheduledEnvelope(_ job: AgentJob, prompt: String) -> String {
        var fireIndex: Int?
        var remaining: Int?
        switch job.trigger {
        case .loop, .cron:
            fireIndex = job.firedCount + 1
            remaining = job.remaining.map { max(0, $0 - 1) }
        default:
            break
        }
        // [T-scheduled-next-fire] When this job will fire AGAIN, so the card can
        // say the task is still planned rather than leaving the user to assume
        // the card's appearance meant it finished.
        //
        // Computed here, not read from `job.nextFireAt`: the envelope is built
        // BEFORE `fire()` runs, so that field still holds the fire happening
        // right now. `arm`'s own scheduling maths is mirrored rather than
        // shared because arm computes the next date only AFTER the fire
        // completes, which is too late to put in this envelope.
        //
        // nil means "no more" — the card then says the task is done instead of
        // promising a fire that will never come.
        let nextFire: Date? = {
            switch job.trigger {
            case .loop(let interval, _):
                // `remaining` is decremented by recordFire during this very
                // firing, so the value here is what will be left afterwards.
                if let r = job.remaining, r - 1 <= 0 { return nil }
                return Date().addingTimeInterval(interval)
            case .cron(let h, let m, let days, let start, let end):
                return nextCronDate(hour: h, minute: m, days: days, start: start, end: end,
                                    from: Date().addingTimeInterval(60))
            case .once, .immediate, .onCompletion:
                return nil
            }
        }()
        let callback = AgentCallback(
            kind: .scheduled,
            jobId: job.id,
            childSessionId: nil,
            title: job.label ?? job.title,
            // Not a lifecycle state — this envelope reports one firing that is
            // happening now, and `running` is what the card's neutral styling
            // and `localizedStatus` already key off.
            status: "running",
            tier: nil, elapsed: nil, tool: nil, activity: nil, turn: nil,
            summary: nil,
            body: roundPrefix(job) + (job.presetToolCall?.envelopeNote ?? "") + prompt,
            fireIndex: fireIndex,
            remaining: remaining,
            triggerLabel: job.trigger.logLabel,
            nextFireAt: nextFire.map { iso($0) }
        )
        return callback.xml
    }

    static func roundPrefix(_ job: AgentJob) -> String {
        let name = job.label ?? job.title
        switch job.trigger {
        case .loop, .cron:
            let fire = job.firedCount + 1
            let remaining = job.remaining.map { " · remaining \($0 - 1 < 0 ? 0 : $0 - 1)" } ?? ""
            return "[Scheduled task \"\(name)\" · fire \(fire)\(remaining) · \(job.trigger.logLabel)]\n"
        case .onCompletion(let of):
            return "[Scheduled task \"\(name)\" · triggered by completion of job \(of.prefix(8))]\n"
        case .once, .immediate:
            return "[Scheduled task \"\(name)\"]\n"
        }
    }

    /// [T-scheduled-thinking-level] Apply the job's `--thinking` override to
    /// the session it is about to fire into.
    ///
    /// nil means "leave it alone", which is what every pre-existing job has:
    /// a `.followUp` keeps the conversation's own level, and a `.new` session
    /// keeps whatever its group default gave it. Only an explicit flag writes.
    ///
    /// Clamped to the entry's `effectiveMaxThinkingLevel` for the same reason
    /// the send path clamps ([T-fallback-thinking-preclamp]): asking a model
    /// for a level above its ceiling is a 400, and a scheduled job would repeat
    /// that failure on every fire with nobody watching.
    static func applyThinkingLevel(_ job: AgentJob, sessionId: String, entry: ModelEntry?) {
        guard let requested = job.thinkingLevel else { return }
        let store = ProviderConfigStore.shared
        let level = entry.map { min(requested, $0.effectiveMaxThinkingLevel) } ?? requested
        var cfg = store.inferenceConfig(for: sessionId) ?? SessionInferenceConfig()
        guard cfg.thinkingLevel != level else { return }
        cfg.thinkingLevel = level
        store.setInferenceConfig(cfg, for: sessionId)
        logger.info("[Sched] \(job.id.prefix(8)) thinking=\(level.rawValue) on \(sessionId.prefix(8))")
    }

    private static func resolveModel(for job: AgentJob) -> ModelEntry? {
        let store = ProviderConfigStore.shared
        if let override = job.modelEntryId, let e = store.entry(for: override) { return e }
        if let gid = store.defaultPrimaryGroupId, let group = store.group(for: gid),
           let id = ModelGroupRouter.resolve(group: group, sessionId: job.id, store: store),
           let e = store.entry(for: id) { return e }
        return store.resolvedAgentLoopEntries.first
    }

    /// Sleep until `date`. Returns false when cancelled.
    /// [T-scheduled-suspend-drift] Sleep in bounded steps, re-reading the
    /// WALL CLOCK each time, instead of one `Task.sleep` for the whole delta.
    ///
    /// A single sleep is measured in process-execution time: when iOS suspends
    /// the app the countdown stops with it, so a job due in 60s that spent 10
    /// minutes backgrounded fired 10 minutes LATE on resume rather than
    /// immediately. `Date()` keeps running across suspension, so re-deriving
    /// the remaining interval every step means a wake-up finds the deadline
    /// already passed and fires at once. Same wall-clock-over-sleep-relative
    /// reasoning as the compaction watchdog (T-ios-compact-no-timeout) and
    /// BrowserTabPool.
    ///
    /// This does NOT make firing reliable while suspended — nothing can; see
    /// the header note. It only removes the drift for the common case where
    /// the process survived and simply was not scheduled for a while.
    private static let sleepStep: TimeInterval = 30

    private static func sleepUntil(_ date: Date) async -> Bool {
        while true {
            if Task.isCancelled { return false }
            let remaining = date.timeIntervalSinceNow
            if remaining <= 0 { return !Task.isCancelled }
            let chunk = min(remaining, sleepStep)
            do { try await Task.sleep(nanoseconds: UInt64(chunk * 1_000_000_000)) }
            catch { return false }
        }
    }

    /// Next occurrence of HH:MM on one of `days` (Calendar weekday numbers,
    /// 1 = Sunday), inside the optional [start, end] window.
    nonisolated static func nextCronDate(hour: Int, minute: Int, days: Set<Int>, start: Date?, end: Date?, from: Date) -> Date? {
        let cal = Calendar.current
        let allowed = days.isEmpty ? Set(1...7) : days
        let base = max(from, start ?? from)
        for offset in 0..<(7 * 53) {
            guard let day = cal.date(byAdding: .day, value: offset, to: cal.startOfDay(for: base)) else { continue }
            guard allowed.contains(cal.component(.weekday, from: day)) else { continue }
            var comps = cal.dateComponents([.year, .month, .day], from: day)
            comps.hour = hour; comps.minute = minute; comps.second = 0
            guard let candidate = cal.date(from: comps) else { continue }
            if candidate <= base { continue }
            if let end, candidate > end { return nil }
            return candidate
        }
        return nil
    }

    /// "30m" / "2h" / "90s" / "1d" / bare seconds.
    nonisolated static func parseDuration(_ s: String) -> TimeInterval? {
        let t = s.trimmingCharacters(in: .whitespaces).lowercased()
        guard !t.isEmpty else { return nil }
        let unit = t.last!
        let numPart = "0123456789.".contains(unit) ? t : String(t.dropLast())
        guard let n = Double(numPart), n >= 0 else { return nil }
        switch unit {
        case "s": return n
        case "m": return n * 60
        case "h": return n * 3600
        case "d": return n * 86400
        default: return "0123456789.".contains(unit) ? n : nil
        }
    }

    nonisolated static func iso(_ d: Date) -> String {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]; return f.string(from: d)
    }

    // MARK: - Insurance

    private static func scheduleInsurance(_ job: AgentJob, at date: Date) {
        let name = job.label ?? job.title
        JobInsuranceNotification.schedule(
            jobId: job.id, at: date.addingTimeInterval(5),
            title: AppLocalized("Minis scheduled task"),
            body: String(format: AppLocalized("\"%@\" is due. Open Minis to see whether it ran."), name),
            userInfo: job.target.parentSessionId.map { ["sessionId": $0] }
                ?? job.target.sessionIdForNavigation.map { ["sessionId": $0] } ?? [:])
    }

    private static func cancelInsurance(_ job: AgentJob) {
        JobInsuranceNotification.cancel(jobId: job.id)
    }
}

// MARK: - Insurance notification (schedule design §3)

/// A local notification registered when a job is armed and withdrawn the
/// moment the app itself handles the fire. If the process is killed first,
/// the notification is the only thing left standing — its text therefore
/// states only what is known (the task was due) and never a result.
enum JobInsuranceNotification {
    static func identifier(_ jobId: String) -> String { "job-\(jobId)" }

    static func schedule(jobId: String, at date: Date, title: String, body: String, userInfo: [String: String]) {
        guard UserDefaults.standard.object(forKey: "backgroundNotificationsEnabled") == nil
                || UserDefaults.standard.bool(forKey: "backgroundNotificationsEnabled") else { return }
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .notDetermined else { return }
            center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
        }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        if #available(iOS 16.0, *) { content.categoryIdentifier = ShortcutNotification.categoryId }
        content.userInfo = userInfo
        let interval = max(1, date.timeIntervalSinceNow)
        let request = UNNotificationRequest(identifier: identifier(jobId), content: content,
                                            trigger: UNTimeIntervalNotificationTrigger(timeInterval: interval, repeats: false))
        // Replace any earlier registration for the same job (loop re-arms).
        center.removePendingNotificationRequests(withIdentifiers: [identifier(jobId)])
        center.add(request)
    }

    /// Both queues: a notification that already fired (app was backgrounded
    /// past the deadline) is only removable from the delivered list.
    static func cancel(jobId: String) {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [identifier(jobId)])
        center.removeDeliveredNotifications(withIdentifiers: [identifier(jobId)])
    }
}

extension AgentJobTarget {
    /// The session a notification tap should open for this target.
    var sessionIdForNavigation: String? {
        switch self {
        case .new: return nil
        case .followUp(let sid): return sid
        case .rerun(let sid, _): return sid
        case .childOfCurrent(let parent, _): return parent
        }
    }
}

// Adapted from official ScheduledJobPersistence. No preset tool schema.
// BEGIN ScheduledJobPersistence
struct ScheduledJobRecord: Codable, Equatable {
    enum Trigger: Codable, Equatable {
        case once(after: TimeInterval)
        case loop(interval: TimeInterval, count: Int?)
        case cron(hour: Int, minute: Int, days: [Int], start: Date?, end: Date?)
        case onCompletion(ofJobId: String)
    }

    enum Target: Codable, Equatable {
        case new
        case followUp(sessionId: String)
        case rerun(sessionId: String, messageId: String)
        case childOfCurrent(parentSessionId: String, parentToolUseId: String?)
    }

    var id: String
    var label: String?
    var title: String
    var origin: String
    var trigger: Trigger
    var target: Target
    var prompt: String?
    var followsUpParent: Bool
    var thenTemplate: String?
    var isEnabled: Bool
    var remaining: Int?
    var firedCount: Int
    var lastFireOk: Bool?
    var nextFireAt: Date?
    /// Set while a fire is being handed over; a record that still carries it
    /// at launch was killed mid-fire.
    var firingStartedAt: Date?
    var createdAt: Date
    var modelEntryId: String?
    var thinkingLevel: String?
    /// Optional so pre-preset scheduled-jobs.json records still decode.
    var presetToolCall: ScheduledPresetToolCall?
    var creatorSessionId: String?
}

struct ScheduledJobFile: Codable, Equatable {
    var version = 1
    var jobs: [ScheduledJobRecord]
}

/// [T-sched-persist] What a launch does with each record. Pure.
enum ScheduledJobRecovery {
    enum Plan: Equatable {
        /// Do not restore.
        case drop(reason: String)
        /// Restore into the list, disabled, unarmed.
        case keepDisabled
        /// Re-arm with this first fire (nil: an event trigger, armed as-is).
        case arm(at: Date?)
        /// A run was missed while the app was not running: fire it once
        /// shortly after launch, then continue the schedule.
        case catchUp
    }

    /// A calendar run missed by up to this much is still run on launch;
    /// older ones are skipped for the next calendar time (Android skips
    /// every missed calendar time; a short grace keeps "Minis was killed at
    /// 7:59, reopened at 8:10" from losing the 8:00 run).
    static let cronLateWindow: TimeInterval = 30 * 60

    /// Counters after a fire the previous process started but may not have
    /// counted: a record killed mid-fire counts that fire once.
    static func settledCounters(_ r: ScheduledJobRecord) -> (fired: Int, remaining: Int?) {
        guard r.firingStartedAt != nil else { return (r.firedCount, r.remaining) }
        return (r.firedCount + 1, r.remaining.map { max(0, $0 - 1) })
    }

    /// `nextCron(after)` is the first calendar time strictly after `after`.
    static func plan(_ r: ScheduledJobRecord, now: Date, upstreamRestored: Bool,
                     nextCron: (Date) -> Date?) -> Plan {
        guard r.isEnabled else { return .keepDisabled }
        let interrupted = r.firingStartedAt
        switch r.trigger {
        case .once(let after):
            if interrupted != nil { return .drop(reason: "its run started before the app was stopped") }
            let at = r.nextFireAt ?? r.createdAt.addingTimeInterval(after)
            return at > now ? .arm(at: at) : .catchUp
        case .loop(let interval, _):
            if let rem = settledCounters(r).remaining, rem <= 0 {
                return .drop(reason: "its runs are used up")
            }
            var next = r.nextFireAt ?? r.createdAt.addingTimeInterval(interval)
            if let started = interrupted { next = max(next, started.addingTimeInterval(interval)) }
            return next > now ? .arm(at: next) : .catchUp
        case .cron:
            var slot = r.nextFireAt
            if let started = interrupted {
                // The slot being fired was used up by the interrupted run.
                slot = nextCron(max(r.nextFireAt ?? started, started))
            } else if slot == nil {
                slot = nextCron(now)
            }
            guard let s = slot else { return .drop(reason: "no calendar time left") }
            if s > now { return .arm(at: s) }
            if now.timeIntervalSince(s) <= cronLateWindow { return .catchUp }
            guard let next = nextCron(now) else { return .drop(reason: "no calendar time left") }
            return .arm(at: next)
        case .onCompletion:
            if interrupted != nil { return .drop(reason: "already started") }
            return upstreamRestored ? .arm(at: nil) : .drop(reason: "the job it waits for is gone")
        }
    }

    /// Resolve event dependencies against jobs that actually survive recovery,
    /// not merely ids in the saved file. Also reject edited cyclic chains.
    static func plans(_ records: [ScheduledJobRecord], now: Date,
                      nextCron: (ScheduledJobRecord, Date) -> Date?) -> [String: Plan] {
        let byID = Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0) })
        var result: [String: Plan] = [:]
        for r in records {
            result[r.id] = plan(r, now: now, upstreamRestored: true) { nextCron(r, $0) }
        }
        for r in records {
            guard case .onCompletion = r.trigger else { continue }
            var cursor = r.id
            var seen = Set<String>()
            while true {
                guard seen.insert(cursor).inserted,
                      let ancestor = byID[cursor], let ancestorPlan = result[cursor] else {
                    result[r.id] = .drop(reason: "its upstream chain is missing or cyclic")
                    break
                }
                if case .drop = ancestorPlan {
                    result[r.id] = .drop(reason: "the job it waits for will not be restored")
                    break
                }
                if case .onCompletion(let parent) = ancestor.trigger { cursor = parent }
                else { break }
            }
        }
        return result
    }
}
// END ScheduledJobPersistence

extension ScheduledJobRecord.Trigger {
    init?(_ t: AgentJobTrigger) {
        switch t {
        case .immediate: return nil
        case .once(let after): self = .once(after: after)
        case .loop(let interval, let count): self = .loop(interval: interval, count: count)
        case .cron(let h, let m, let days, let start, let end):
            self = .cron(hour: h, minute: m, days: days.sorted(), start: start, end: end)
        case .onCompletion(let id): self = .onCompletion(ofJobId: id)
        }
    }

    var agentTrigger: AgentJobTrigger? {
        switch self {
        case .once(let after): return .once(after: after)
        case .loop(let interval, let count): return .loop(interval: interval, count: count)
        case .cron(let h, let m, let days, let start, let end):
            return .cron(hour: h, minute: m, days: Set(days), start: start, end: end)
        case .onCompletion(let id): return .onCompletion(ofJobId: id)
        }
    }
}

extension ScheduledJobRecord.Target {
    init(_ t: AgentJobTarget) {
        switch t {
        case .new: self = .new
        case .followUp(let sid): self = .followUp(sessionId: sid)
        case .rerun(let sid, let mid): self = .rerun(sessionId: sid, messageId: mid)
        case .childOfCurrent(let p, let tool): self = .childOfCurrent(parentSessionId: p, parentToolUseId: tool)
        }
    }

    var agentTarget: AgentJobTarget {
        switch self {
        case .new: return .new
        case .followUp(let sid): return .followUp(sessionId: sid)
        case .rerun(let sid, let mid): return .rerun(sessionId: sid, messageId: mid)
        case .childOfCurrent(let p, let tool): return .childOfCurrent(parentSessionId: p, parentToolUseId: tool)
        }
    }
}

/// [T-sched-persist] Scheduled jobs on disk, so a timer outlives the app
/// process. The registry stays the live source of truth; this mirrors its
/// scheduled jobs into `Library/MinisChat/scheduled-jobs.json` and rebuilds
/// them once per launch.
///
/// Persisted: jobs made by `minis-scheduled` / Shortcuts (not delegate_task
/// runs) with a timer or completion trigger, while pending or running.
/// Finished, cancelled and deleted jobs drop out of the file with the next
/// save.
@MainActor
final class ScheduledJobStore {
    static let shared = ScheduledJobStore()
    private init() {}

    private let logger = AppLogger(category: "ScheduledJobStore")
    /// No save until the launch restore has run: an early save would replace
    /// the file with whatever is registered so far and lose the rest.
    private(set) var restored = false
    private var unlockObserver: NSObjectProtocol?
    private var busy = Set<String>()
    private var lastWritten: Data?
    /// Job id -> when its in-progress fire started (see `fireStarted`).
    private var firing: [String: Date] = [:]
    /// Delay before a catch-up fire, so the launch settles first.
    static let catchUpDelay: TimeInterval = 10

    var fileURL: URL {
        let library = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        return library.appendingPathComponent("MinisChat/scheduled-jobs.json")
    }

    static func isPersisted(_ job: AgentJob) -> Bool {
        job.origin != .tool && job.trigger != .immediate
            && job.state == .pending
    }

    func record(for job: AgentJob) -> ScheduledJobRecord? {
        guard Self.isPersisted(job), let trigger = ScheduledJobRecord.Trigger(job.trigger) else { return nil }
        var followsUpParent = false
        var template: String?
        if case .followUpParent(let t) = job.then { followsUpParent = true; template = t }
        return ScheduledJobRecord(
            id: job.id, label: job.label, title: job.title, origin: job.origin.rawValue,
            trigger: trigger, target: ScheduledJobRecord.Target(job.target), prompt: job.prompt,
            followsUpParent: followsUpParent, thenTemplate: template,
            isEnabled: job.isEnabled, remaining: job.remaining,
            firedCount: job.firedCount, lastFireOk: job.lastFireOk, nextFireAt: job.nextFireAt,
            firingStartedAt: firing[job.id], createdAt: job.createdAt,
            modelEntryId: job.modelEntryId, thinkingLevel: job.thinkingLevel?.rawValue,
            presetToolCall: job.presetToolCall,
            creatorSessionId: job.creatorSessionId)
    }

    // MARK: Save

    // Save at state transitions, not on every UI read or countdown tick.
    @discardableResult
    func saveNow() -> Bool {
        guard restored else { return false }
        let records = AgentJobRegistry.shared.list().compactMap { record(for: $0) }
            .sorted { $0.id < $1.id }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        do {
            let data = try encoder.encode(ScheduledJobFile(jobs: records))
            if data == lastWritten { return true }
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            lastWritten = data
            return true
        } catch {
            logger.error("[SchedPersist] could not save timer state")
            return false
        }
    }

    // A timer that was being handed off when iOS stopped the app must not
    // deliver that same slot twice. A manual off-schedule run is not a slot.
    func begin(_ job: AgentJob, manual: Bool) -> Bool {
        guard busy.insert(job.id).inserted else { return false }
        if !manual && Self.isPersisted(job) {
            firing[job.id] = Date()
            guard saveNow() else {
                busy.remove(job.id)
                firing.removeValue(forKey: job.id)
                return false
            }
        }
        return true
    }

    func end(_ job: AgentJob) {
        busy.remove(job.id)
        firing.removeValue(forKey: job.id)
        saveNow()
    }

    private static func valid(_ r: ScheduledJobRecord) -> Bool {
        guard UUID(uuidString: r.id) != nil,
              let origin = AgentJobOrigin(rawValue: r.origin), origin != .tool,
              (0..<(Int.max - 1)).contains(r.firedCount), (r.remaining ?? 0) >= 0,
              (r.presetToolCall?.isValid ?? true) else { return false }
        switch r.trigger {
        case .once(let delay): return delay > 0 && delay.isFinite
        case .loop(let interval, let count): return interval >= 60 && interval.isFinite && (count ?? 1) > 0
        case .cron(let h, let m, let days, _, _):
            return (0...23).contains(h) && (0...59).contains(m) && days.allSatisfy { (1...7).contains($0) }
        case .onCompletion(let id): return id != r.id && !id.isEmpty
        }
    }

    // MARK: Restore

    /// Rebuild and re-arm the jobs of the previous process. Once per launch;
    /// later calls do nothing.
    ///
    /// [FIX-261019-19] Before the first unlock after a reboot the file exists
    /// but cannot be read. That used to count as "no saved jobs": `restored`
    /// was set and the (empty) registry saved over the file, so every
    /// scheduled task was gone. Now the restore waits for protected data and
    /// nothing is saved until it has run.
    func restoreAtLaunch(now: Date = Date()) {
        guard !restored else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard UIApplication.shared.isProtectedDataAvailable else {
            if unlockObserver == nil {
                unlockObserver = NotificationCenter.default.addObserver(
                    forName: UIApplication.protectedDataDidBecomeAvailableNotification,
                    object: nil, queue: .main) { [weak self] _ in
                        Task { @MainActor in self?.restoreAtLaunch() }
                    }
            }
            return
        }
        if let observer = unlockObserver {
            NotificationCenter.default.removeObserver(observer)
            unlockObserver = nil
        }
        let file: ScheduledJobFile
        do {
            let data = try Data(contentsOf: fileURL)
            file = try decoder.decode(ScheduledJobFile.self, from: data)
            guard file.version == 1, file.jobs.allSatisfy({ Self.valid($0) }),
                  Set(file.jobs.map(\.id)).count == file.jobs.count else {
                logger.error("[SchedPersist] invalid or newer timer file retained")
                return
            }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            restored = true
            saveNow()
            return
        } catch {
            // Never replace inaccessible, corrupt or unsupported data with [].
            logger.error("[SchedPersist] unreadable timer file retained; retry on next activation")
            return
        }
        defer {
            restored = true
            saveNow()
        }
        let plans = ScheduledJobRecovery.plans(file.jobs, now: now) { r, after in
            guard case .cron(let h, let m, let days, let start, let end) = r.trigger else { return nil }
            return ScheduledJobRunner.nextCronDate(hour: h, minute: m, days: Set(days), start: start, end: end,
                                                   from: after)
        }
        let registry = AgentJobRegistry.shared
        var restoredCount = 0, caughtUp = 0, dropped = 0
        for r in file.jobs {
            guard let plan = plans[r.id] else { continue }
            if case .drop(let reason) = plan {
                logger.info("[SchedPersist] not restoring job \(r.id.prefix(8)) \(r.trigger): \(reason)")
                JobInsuranceNotification.cancel(jobId: r.id)
                dropped += 1
                continue
            }
            let counters = ScheduledJobRecovery.settledCounters(r)
            if r.firingStartedAt != nil {
                logger.info("[SchedPersist] job \(r.id.prefix(8)) was stopped mid-fire — counted that run, not running it again")
            }
            guard let job = registry.restoreScheduled(r, firedCount: counters.fired, remaining: counters.remaining) else {
                continue
            }
            restoredCount += 1
            switch plan {
            case .keepDisabled, .drop:
                JobInsuranceNotification.cancel(jobId: r.id)
            case .arm(let at):
                ScheduledJobRunner.arm(job, firstFireAt: at)
            case .catchUp:
                caughtUp += 1
                logger.info("[SchedPersist] job \(r.id.prefix(8)) missed its run at \(r.nextFireAt.map { ScheduledJobRunner.iso($0) } ?? "?") while the app was not running — catching up")
                ScheduledJobRunner.arm(job, firstFireAt: now.addingTimeInterval(Self.catchUpDelay))
            }
        }
        logger.info("[SchedPersist] restored \(restoredCount) scheduled job(s) (catch-up \(caughtUp), dropped \(dropped)) from \(file.jobs.count) saved")
        registry.objectWillChange.send()
    }
}
