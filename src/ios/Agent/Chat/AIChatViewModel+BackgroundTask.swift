import Foundation
import UIKit

private let logger = AppLogger(category: "AIChatVM")

// MARK: - Background Task + Background Status Timer

extension AIChatViewModel {

    // MARK: - Current turn [T-bgnotif-current-turn]

    /// Index in `history` where the CURRENT user turn begins: just after the
    /// last user message that the user actually sent (any part that is not a
    /// tool result). Assistant turns at or after this index belong to the run
    /// answering that message; everything before is earlier turns. 0 when no
    /// such message exists.
    ///
    /// Structural rather than a count recorded at run start: `retry()` removes
    /// the failed reply AFTER some entry points begin the run, so a recorded
    /// count can point past the new reply. When a tool-result message carries
    /// extra parts (e.g. a screenshot) the boundary lands later, which only
    /// shrinks the window — it can never reach back into an earlier turn,
    /// which is the property the callers rely on.
    static func currentTurnStartIndex(in history: [AgentMessage]) -> Int {
        guard let userIdx = history.lastIndex(where: { msg in
            msg.role == .user && msg.parts.contains { part in
                if case .toolResult = part { return false }
                return true
            }
        }) else { return 0 }
        return userIdx + 1
    }

    /// [T-bgnotif-outcome] This turn's last assistant row in `messages`.
    /// Queued user bubbles are not sent boundaries; old failures before the
    /// latest sent user message are never used for a new notification.
    func currentTurnAssistantMessage() -> ChatMessage? {
        let rows = messages
        let index = BackgroundTaskNotificationOutcome.currentTurnAssistantIndex(
            count: rows.count,
            isSentUser: { rows[$0].role == .user && !rows[$0].isQueued },
            isAssistant: { rows[$0].role == .assistant }
        )
        return index.map { rows[$0] }
    }

    private static func isInternalBridgeOnly(_ message: AgentMessage) -> Bool {
        guard message.role == .assistant else { return false }
        let raw = message.parts.compactMap { part -> String? in
            if case .text(let text) = part { return text }
            return nil
        }.joined(separator: "\n")
        return RawMessage.isInternalBridgeText(raw)
    }

    private static func hasNotificationText(_ message: AgentMessage) -> Bool {
        let raw = message.parts.compactMap { part -> String? in
            if case .text(let text) = part { return text }
            return nil
        }.joined(separator: "\n")
        return !MarkdownStripper.plainText(raw).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // MARK: - Background Task

    func beginBackgroundProcessing() {
        guard backgroundTaskID == .invalid else { return }
        let remaining = UIApplication.shared.backgroundTimeRemaining
        let remainingStr = remaining > 99999 ? "unlimited" : String(format: "%.1fs", remaining)
        let sessions = SessionActivityTracker.shared.activeSessions.count
        logger.info("[BKA][BGTask] Beginning 'AgentLoop' remaining=\(remainingStr) sessions=\(sessions)")
        backgroundSuspended = false
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "AgentLoop") { [weak self] in
            guard let self else { return }
            let expiringId = self.backgroundTaskID
            // The expiration callback is allowed to arrive more than once while
            // teardown is racing. Invalidate first, then end exactly this grant;
            // no newly-issued ID can be mistaken for the expiring one.
            guard expiringId != .invalid else {
                logger.warning("[BKA][BGTask] duplicate expiry callback ignored")
                return
            }
            self.backgroundTaskID = .invalid
            self.stopBackgroundStatusTimer()
            UIApplication.shared.endBackgroundTask(expiringId)
            AIChatViewModel.noteBackgroundTaskEnded()

            let expRemaining = UIApplication.shared.backgroundTimeRemaining
            let expRemainingStr = expRemaining > 99999 ? "unlimited" : String(format: "%.1fs", expRemaining)
            let backed = BackgroundKeepAliveManager.shared.backgroundExecutionIsBacked
            logger.warning("[BKA][BGTask] Expiry handler fired — id=\(expiringId.rawValue) endedOnce=true remaining=\(expRemainingStr) sessions=\(SessionActivityTracker.shared.activeSessions.count) audioBacked=\(backed)")
            // UIApplication background tasks have a finite budget. Never renew
            // the ID to pretend that budget reset. A current, successful audio
            // owner is a separate survival leg, so leave the agent's shell,
            // delay, and continuation alone when that leg is genuinely live.
            if backed {
                // The agent may continue under the verified audio leg. Preserve
                // one future terminal notification even though the finite grant
                // has already been ended by the OS.
                self.backgroundTaskExpiredWithBacking = true
                logger.info("[BKA][BGTask] finite grant ended; verified audio backing remains — agent continues")
                return
            }

            // No audio backing remains. Suspend instead of cancelling the whole
            // agent: stop the currently running command so the OS can reclaim us,
            // retain persisted/in-memory state, and let the existing foreground
            // continuation resume the loop later.
            logger.warning("[BKA][BGTask] finite grant ended without audio backing — suspending agent loop")
            // No audio backing remains. Suspend instead of cancelling the whole agent:
            // stop the currently running command so the OS can reclaim us, retain
            // state, and let the existing foreground continuation resume later.
            self.backgroundTaskExpiredWithoutBacking = true
            self.backgroundSuspended = true
            BackgroundInterruptionTracker.shared.recordInterruption()
            // [T-session-paused-badge-active-false-positive] The PAUSED badge
            // is driven by canResume, not by this callback directly.
            // [T-tool-bg-suspended-hint] Mark only tools in flight at expiry.
            for msg in self.messages where msg.role == .assistant {
                for block in msg.blocks {
                    switch block.toolStatus {
                    case .streaming, .running:
                        block.wasBackgroundSuspended = true
                    default:
                        break
                    }
                }
            }
            self.stopCurrentCommand()
            // Publish the bounded system pause immediately. The Live Activity
            // stays in its own existing state until foreground continuation; do
            // not mark an unfinished run green or change its 16.2+ protocol.
            self.endBackgroundProcessing(finishLiveActivity: false)
        }
        // [T-ios-bgkeepalive-diag] Only count a grant the OS actually gave
        // us: beginBackgroundTask returns .invalid when the request is refused,
        // and treating that as live is exactly the false "healthy" signal this
        // counter exists to remove.
        if backgroundTaskID != .invalid {
            AIChatViewModel.noteBackgroundTaskBegan()
        } else {
            logger.warning("[BKA][BGTask] beginBackgroundTask REFUSED (.invalid) — no OS grant held")
        }
        logger.info("[BKA][BGTask] started id=\(self.backgroundTaskID.rawValue) sessions=\(sessions) liveGrants=\(AIChatViewModel.liveBackgroundTaskCount)")
        startBackgroundStatusTimer()
    }

    func endBackgroundProcessing(finishLiveActivity: Bool = true) {
        // [T-ios-session-unread-badge / T-ios-unread-dot-reappears] Mark unread
        // when this session finished off-screen and produced NEW content. The
        // red dot means "this session finished and you haven't opened it yet".
        //
        // This funnel is hit from ~15 sites (normal completions, kernel-failure
        // early-returns, cancel cleanup, the bgTask-expiration handler,
        // resumeQueueAfterCancel, …). Pushing unconditionally re-added the dot
        // on late/duplicate calls that carried no new content — e.g. the user
        // reads and leaves the session, then a background keep-alive bgTask
        // expires and its handler calls endBackgroundProcessing(), re-badging a
        // session the user already read. Gate on the assistant-turn count
        // actually having grown since we last badged, so only a run that truly
        // produced a new assistant completion re-marks unread.
        // A system-pause notification ends the finite OS grant, not the user
        // turn. Leave unread/completion badges to the eventual resumed result.
        if finishLiveActivity, let sid = sessionId, !sid.isEmpty {
            let assistantTurns = agentHistory.reduce(0) { $0 + ($1.role == .assistant ? 1 : 0) }
            let hasNewCompletion = assistantTurns > lastBadgedAssistantTurnCount
            if Self.activeSessionId == sid {
                // User is looking at this session right now — they see the
                // completion, so never badge, but DO advance the baseline so a
                // later off-screen call for this same turn can't re-badge it.
                lastBadgedAssistantTurnCount = max(lastBadgedAssistantTurnCount, assistantTurns)
            } else if hasNewCompletion,
                      !AgentJobRegistry.shared.hasActiveChildren(parent: sid) {
                lastBadgedAssistantTurnCount = assistantTurns
                SessionBadgeStore.shared.pushFront(.unread, for: sid)
            } else if hasNewCompletion {
                // [T-sidebar-subagent-running] A sub agent reporting back wakes
                // the parent for a turn, and that turn ending lands here — so a
                // five-agent fan-out raised the red "there is something new to
                // read" dot up to five times while the work was still going,
                // each one reading as if the whole thing had finished. The dot
                // is for a conversation that has come to rest; hold it until
                // the last sibling is in, and let the final turn raise it.
                //
                // The baseline is deliberately NOT advanced: this turn's
                // completion has not been announced yet, so the run that ends
                // the fan-out must still count as new.
                logger.info("[Badge] unread held — \(sid.prefix(8)) still has sub agents running")
            }
        }

        let hadExpiredGrantWithoutBacking = backgroundTaskExpiredWithoutBacking
        backgroundTaskExpiredWithoutBacking = false
        let hadExpiredGrantWithBacking = backgroundTaskExpiredWithBacking
        backgroundTaskExpiredWithBacking = false
        guard backgroundTaskID != .invalid || hadExpiredGrantWithoutBacking || hadExpiredGrantWithBacking else { return }
        stopBackgroundStatusTimer()
        let remaining = UIApplication.shared.backgroundTimeRemaining
        let remainingStr = remaining > 99999 ? "unlimited" : String(format: "%.1fs", remaining)
        logger.info("[BKA][BGTask] Ending id=\(self.backgroundTaskID.rawValue) remaining=\(remainingStr) sessions=\(SessionActivityTracker.shared.activeSessions.count) silentAudio=\(BackgroundKeepAliveManager.shared.silentAudioIsPlaying)")

        // Post local notification if task completed in background.
        // Await Live Activity "completed" state update BEFORE posting the
        // notification so the lock-screen capsule shows the checkmark when
        // the notification arrives, not "Responding · streaming".
        do {
            let sid = sessionId ?? ""
            let wasBackground = UIApplication.shared.applicationState != .active
            let systemInterrupted = hadExpiredGrantWithoutBacking
            let turnError = currentTurnAssistantMessage()?.error
            let userStopped = backgroundNotificationUserStopped
            backgroundNotificationUserStopped = false
            let turnStart = Self.currentTurnStartIndex(in: agentHistory)
            let allAssistantTurns = agentHistory[min(turnStart, agentHistory.count)...].filter { $0.role == .assistant }
            let assistantTurns = allAssistantTurns.filter { !Self.isInternalBridgeOnly($0) }
            let hasInternalBridge = assistantTurns.count != allAssistantTurns.count
            let hasCurrentTurnText = assistantTurns.contains(where: Self.hasNotificationText)
            let internalBridgeInterrupted = hasInternalBridge && !hasCurrentTurnText
            let outcome = BackgroundTaskNotificationOutcome.decide(
                systemInterrupted: systemInterrupted,
                turnError: turnError,
                errorMessage: errorMessage,
                canResume: canResume,
                userStopped: userStopped,
                internalBridgeInterrupted: internalBridgeInterrupted
            )
            logger.info("[BackgroundNotification] outcome=\(outcome) systemInterrupted=\(systemInterrupted) turnError=\(turnError != nil) errorMessage=\(self.errorMessage != nil) canResume=\(self.canResume) userStopped=\(userStopped) session=\(sid)")

            func textFromTurn(_ msg: AgentMessage) -> String {
                let raw = msg.parts.compactMap { part -> String? in
                    if case .text(let text) = part { return text }
                    return nil
                }.joined(separator: "\n")
                return MarkdownStripper.plainText(raw)
            }
            func hasToolUse(_ msg: AgentMessage) -> Bool {
                msg.parts.contains { if case .toolUse = $0 { return true }; return false }
            }

            // Do not log reply text: notification privacy applies to diagnostics too.
            for (idx, msg) in assistantTurns.enumerated() {
                logger.info("[BackgroundNotification] agentTurns[\(idx)] hasToolUse=\(hasToolUse(msg)) textLen=\(textFromTurn(msg).count)")
            }

            let responseSummary: String = {
                switch outcome {
                case .userStopped:
                    return AppLocalized("Task stopped by you.")
                case .interrupted:
                    if internalBridgeInterrupted {
                        return AppLocalized("Task interrupted by a new message. Open the session to continue.")
                    }
                    return AppLocalized("Task paused. Open the session to continue.")
                case .failed:
                    if let error = (turnError ?? errorMessage)?
                        .trimmingCharacters(in: .whitespacesAndNewlines), !error.isEmpty {
                        return String(error.prefix(200))
                    }
                    return AppLocalized("Task failed.")
                case .completed:
                    break
                }

                if let pure = assistantTurns.last(where: { !hasToolUse($0) }) {
                    let text = textFromTurn(pure)
                    if !text.isEmpty { return String(text.prefix(200)) }
                }
                if let any = assistantTurns.last(where: { !textFromTurn($0).isEmpty }) {
                    return String(textFromTurn(any).prefix(200))
                }
                return AppLocalized("Task completed.")
            }()
            let liveActivitySummary: String = {
                // ActivityKit retains its separate legacy completion API in this
                // iOS-15.5-compatible slice. Keep its pre-existing text/error
                // summary independent from the four-state local notification.
                if let pure = assistantTurns.last(where: { !hasToolUse($0) }) {
                    let text = textFromTurn(pure)
                    if !text.isEmpty { return String(text.prefix(200)) }
                }
                if let any = assistantTurns.last(where: { !textFromTurn($0).isEmpty }) {
                    return String(textFromTurn(any).prefix(200))
                }
                if let error = (turnError ?? errorMessage)?
                    .trimmingCharacters(in: .whitespacesAndNewlines), !error.isEmpty {
                    return String(error.prefix(200))
                }
                if hasInternalBridge {
                    return AppLocalized("Task interrupted by a new message. Open the session to continue.")
                }
                return AppLocalized("Task completed.")
            }()
            logger.info("[BackgroundNotification] liveActivitySummary retained separately length=\(liveActivitySummary.count) outcome=\(outcome)")
            logger.info("[BackgroundNotification] responseSummary ready length=\(responseSummary.count) wasBackground=\(wasBackground) outcome=\(outcome)")
            let fallbackTitle = messages.first(where: { $0.role == .user })?.content.prefix(60).description ?? "Agent task"
            let bgTaskID = backgroundTaskID
            backgroundTaskID = .invalid
            // [T-ios-bgkeepalive-diag] Decrement HERE, synchronously with the
            // `.invalid` reset — not inside the Task below. That Task first
            // awaits the Live Activity finish and a ChatStore lookup; if the
            // process is suspended or terminated before it lands, the decrement
            // never runs, while the `backgroundTaskID != .invalid` guard above
            // makes any retry a no-op. The count would then over-report live
            // grants forever — the same false-healthy signal this field was
            // added to eliminate. The OS-side endBackgroundTask stays in the
            // Task (it must outlive the notification work); only our own
            // bookkeeping moves up, so the two can disagree for a few hundred ms
            // in exchange for never leaking.
            if bgTaskID != .invalid {
                AIChatViewModel.noteBackgroundTaskEnded()
            }
            // [T-shortcut-duplicate-completion-notification] Read AND clear here,
            // synchronously, before the Task below: a Shortcuts intent already
            // posted its own completion notification for this run, so the generic
            // one would be a second, overlapping alert for one task. Consuming the
            // flag (rather than leaving it set) means only THIS completion is
            // suppressed — the cached VM stays usable, and a message the user
            // later sends by hand in the same session notifies normally.
            // Scope is deliberately narrow: only the notification is skipped.
            // Live Activity finish, badge counting, and endBackgroundTask all
            // still run below.
            let suppressGenericNotification = suppressGeneralCompletionNotification
            suppressGeneralCompletionNotification = false
            if suppressGenericNotification {
                logger.info("[BackgroundNotification] suppressed — a Shortcuts intent owns this run's notification")
            }
            // [T-scheduled-bka-keepalive] Sessions waiting on a timer they
            // armed count as active here too.
            //
            // `finishActivity` tears the Live Activity down entirely and is the
            // visible "everything is done" state. Doing that while this or
            // another conversation still owns a scheduled job says the work is
            // over when it is only waiting — and it removes the very surface
            // that shows the pending timer. `markSessionCompleted` is the right
            // call in that case: this run finished, the activity stays for what
            // is still outstanding.
            let awaitingScheduled = AgentJobRegistry.shared.sessionsAwaitingScheduledFire
            let otherActive = SessionActivityTracker.shared.activeSessions
                .union(awaitingScheduled)
                .filter { $0 != sid }
            logger.info("[BKA][BGTask] otherActive=\(otherActive.count) ids=[\(otherActive.map { $0.prefix(8) }.joined(separator: ","))] before Task")
            Task {
                if finishLiveActivity {
                    if otherActive.isEmpty {
                        await AgentLiveActivityManager.shared.finishActivity(
                            lastMessages: sid.isEmpty ? [:] : [sid: liveActivitySummary]
                        )
                    } else {
                        AgentLiveActivityManager.shared.markSessionCompleted(
                            sessionId: sid,
                            lastMessage: liveActivitySummary
                        )
                    }
                } else {
                    logger.info("[BackgroundNotification] Live Activity completion deferred for system pause; keep its existing in-flight state")
                }
                let sessionTitle: String
                if systemInterrupted {
                    // Use the in-memory title immediately in the expiry handler;
                    // do not park behind a ChatStore await when iOS may suspend us.
                    sessionTitle = fallbackTitle
                } else if let session = await ChatStore.shared.getSession(sid),
                          let t = session.title, !t.isEmpty {
                    sessionTitle = t
                } else {
                    sessionTitle = fallbackTitle
                }
                if !suppressGenericNotification {
                    BackgroundKeepAliveManager.shared.postBackgroundTaskNotification(
                        sessionTitle: sessionTitle, responseSummary: responseSummary, sessionId: sid, outcome: outcome, wasBackground: wasBackground
                    )
                }
                await MainActor.run {
                    // The expired identifier was ended in its expiration handler.
                    if bgTaskID != .invalid {
                        UIApplication.shared.endBackgroundTask(bgTaskID)
                    }
                }
            }
        }
    }

    // MARK: - Background Status Timer

    /// Starts a periodic timer that logs tool execution status while backgrounded.
    /// Only emits logs when the app is actually in the background.
    func startBackgroundStatusTimer() {
        stopBackgroundStatusTimer()
        let timer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            // Only log when actually in background
            guard UIApplication.shared.applicationState != .active else { return }
            let remaining = UIApplication.shared.backgroundTimeRemaining
            guard remaining < 99999 else {
                // Background task ended — stop timer
                timer.invalidate()
                self.backgroundStatusTimer = nil
                return
            }
            let remainingStr = String(format: "%.1fs", remaining)
            let status = self.backgroundToolStatusSummary()
            // Escalate to WARN once we're inside the last 15s — past this
            // point iOS is liable to suspend the process at any moment, so
            // any subsequent log noise is ranked accordingly. Below 60s
            // we keep the existing 5s cadence; we don't need finer
            // granularity until we're closer to expiry.
            if remaining < 15 {
                logger.warning("[Background] ⏱ remaining: \(remainingStr) (CRITICAL <15s) | \(status)")
            } else {
                logger.info("[Background] ⏱ remaining: \(remainingStr) | \(status)")
            }
        }
        RunLoop.current.add(timer, forMode: .common)
        backgroundStatusTimer = timer
    }

    func stopBackgroundStatusTimer() {
        backgroundStatusTimer?.invalidate()
        backgroundStatusTimer = nil
    }

    /// Builds a one-line summary of current tool execution state for background logging.
    func backgroundToolStatusSummary() -> String {
        // Find the active assistant message (last one being processed)
        guard let assistantMsg = messages.last, assistantMsg.role == .assistant else {
            return "no active tool"
        }

        // Find the most recent tool block
        guard let toolBlock = assistantMsg.blocks.last(where: { $0.kind != .text }) else {
            return "streaming text (\(assistantMsg.blocks.last?.content.count ?? 0) chars)"
        }

        let toolName: String
        switch toolBlock.kind {
        case .text: toolName = "text"
        case .thinking: toolName = "thinking"
        case .shellTool: toolName = "shell"
        case .fileReadTool: toolName = "file_read"
        case .fileWriteTool: toolName = "file_write"
        case .fileEditTool: toolName = "file_edit"
        case .browserTool: toolName = "browser"
        case .readImageTool: toolName = "read_image"
        case .memoryTool: toolName = "memory"
        case .delegateTool: toolName = SubAgentDefinition.toolName
        case .info: toolName = "info"
        case .questionCard: toolName = "user_ask"
        }

        // [T-ios-tool-title-lost-in-status] Prefer the model-supplied
        // `tool_title` (persisted as `toolSummary`) over the derived
        // `toolDescription`, matching every other display site
        // (AssistantBlockView.displayText, SessionsOffloadBridge,
        // GetSessionStatusIntent, ToolLiveSheet). This site read
        // `toolDescription` alone, so a tool call WITH a title still surfaced
        // the generic derivation — e.g. a `read_image` whose title was
        // "查看页面截图" reported the bare filename / "Read image" instead.
        let desc = toolBlock.toolSummary ?? toolBlock.toolDescription
        let elapsed: String
        if let start = toolBlock.toolStartTime {
            elapsed = String(format: "%.1fs", Date().timeIntervalSince(start))
        } else {
            elapsed = "?"
        }

        let statusStr: String
        switch toolBlock.toolStatus {
        case .streaming(let bytes):
            statusStr = "streaming(\(bytes)B)"
        case .running:
            statusStr = "running"
        case .success:
            statusStr = "success"
        case .failed(let msg):
            statusStr = "failed(\(msg.prefix(50)))"
        case .cancelled:
            statusStr = "cancelled"
        case .none:
            statusStr = "pending"
        }

        let outputPreview: String
        if !toolBlock.content.isEmpty {
            let trimmed = toolBlock.content.suffix(80).replacingOccurrences(of: "\n", with: "↵")
            outputPreview = " output=\"...\(trimmed)\""
        } else {
            outputPreview = ""
        }

        // Browser-specific info
        var browserInfo = ""
        if case .browserTool = toolBlock.kind {
            if let bm = browserTabPool.activeManager {
                let url = bm.currentURL
                if !url.isEmpty {
                    browserInfo = " url=\(url.prefix(60))"
                }
                if bm.isLoading {
                    browserInfo += " loading=true"
                }
            }
        }

        // Running command PID info
        var pidInfo = ""
        if !runningCommandPids.isEmpty {
            let pidList = runningCommandPids.sorted().map(String.init).joined(separator: ",")
            pidInfo = " pids=[\(pidList)]"
        }

        let summary = "tool=\(toolName) status=\(statusStr) elapsed=\(elapsed)\(pidInfo) desc=\"\(desc.prefix(40))\"\(outputPreview)\(browserInfo)"
        SessionActivityTracker.shared.currentToolStatus = "\(toolName): \(statusStr)"
        if let sid = self.sessionId {
            // [T-ios-tool-title-lost-in-status] `toolStatus` is the USER-FACING
            // string (the SSE path at AIChatViewModel+SSEStream.swift ~830
            // passes `toolSummary ?? toolDescription` here, and the Live
            // Activity renders it as the tool's subtitle). This site passed the
            // internal lifecycle token instead — "running" / "streaming(512B)" —
            // so whenever the background path won the race the descriptive
            // title was replaced by machine state. Pass the same descriptive
            // text; the lifecycle token stays in `currentToolStatus` above,
            // which is what actually wants it.
            SessionActivityTracker.shared.updateToolInfo(sessionId: sid, toolName: toolName, toolStatus: desc)
        }
        return summary
    }

    /// Called from the agent loop after a tool result is collected.
    /// If the background task was expired, this suspends the loop until
    /// the app returns to the foreground, then re-registers a background task
    /// so the next iteration can proceed.
    func waitIfBackgroundSuspended() async {
        // If enhanced background keep-alive is active, skip suspension entirely
        if BackgroundKeepAliveManager.shared.enhancedBackgroundEffective { return }
        guard backgroundSuspended else { return }

        // If the app is already in the foreground (user returned before we got here),
        // just clear the flag, re-register background task, and continue.
        if UIApplication.shared.applicationState == .active {
            logger.info("[Background] App already active — resuming immediately")
            backgroundSuspended = false
            backgroundTaskExpiredWithoutBacking = false
            beginBackgroundProcessing()
            return
        }

        logger.info("[Background] Agent loop suspended — waiting for foreground")

        // [ContinuationDiag] (#181) Parks until willEnterForeground. A known
        // registration race here was already fixed once (see the comment further
        // down about T-ios-bgresume-registration-race), so an
        // entering-without-resumed here means the loop is waiting on a
        // foreground event that already passed — the loop then looks stalled
        // even though nothing is wrong with the network.
        let diagStart = Date()
        logger.info("[ContinuationDiag] entering wait for backgroundSuspended at \(Self.diagTimestamp(diagStart)) session=\(self.sessionId ?? "nil") appState=\(Self.diagAppStateName())")

        // Listen for foreground notification to resume
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            self.foregroundContinuation = continuation
            self.foregroundObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.willEnterForegroundNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self else { return }
                logger.info("[Background] Foreground notification — resuming agent loop")
                self.backgroundSuspended = false
                self.backgroundTaskExpiredWithoutBacking = false
                // Re-register a background task for the continued work
                self.beginBackgroundProcessing()
                if let c = self.foregroundContinuation {
                    self.foregroundContinuation = nil
                    c.resume()
                }
                if let obs = self.foregroundObserver {
                    NotificationCenter.default.removeObserver(obs)
                    self.foregroundObserver = nil
                }
            }
            // [T-ios-bgresume-registration-race] The `.active` early-return
            // above and this observer leave a gap: if the loop reaches here
            // during the inactive window of a foreground transition
            // (willEnterForeground already delivered, didBecomeActive not
            // yet), the notification this observer waits for has ALREADY
            // fired and never repeats this cycle — the continuation would
            // park forever and the loop silently dies mid-run with no
            // error and no resume affordance. Re-check AFTER registration
            // (same main-thread turn, so no notification can interleave):
            // any state other than .background means we may have missed the
            // signal — resume through the same idempotent drain the
            // observer uses.
            if UIApplication.shared.applicationState != .background {
                logger.warning("[Background] App left .background before observer registration — resuming immediately (missed willEnterForeground)")
                self.backgroundSuspended = false
                self.backgroundTaskExpiredWithoutBacking = false
                self.beginBackgroundProcessing()
                if let c = self.foregroundContinuation {
                    self.foregroundContinuation = nil
                    c.resume()
                }
                if let obs = self.foregroundObserver {
                    NotificationCenter.default.removeObserver(obs)
                    self.foregroundObserver = nil
                }
            }
        }
        logger.info("[ContinuationDiag] resumed backgroundSuspended after \(Int(Date().timeIntervalSince(diagStart) * 1000))ms appState=\(Self.diagAppStateName())")
    }

    /// Pauses the agent loop when the user activates browser takeover.
    /// The loop suspends here until the user dismisses the browser sheet.
    func waitIfBrowserTakeover() async {
        guard browserTakeoverActive else { return }
        logger.info("[Takeover] Agent loop pausing for browser takeover")
        // [ContinuationDiag] (#181) This continuation has no timeout — if it is
        // never resumed the agent loop parks here forever and the user sees a
        // stalled session. An "entering" line with no matching "resumed" line is
        // the signature of candidate 1 (continuation deadlock).
        let diagStart = Date()
        logger.info("[ContinuationDiag] entering wait for browserTakeover at \(Self.diagTimestamp(diagStart)) session=\(self.sessionId ?? "nil")")
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            self.takeoverContinuation = continuation
        }
        logger.info("[ContinuationDiag] resumed browserTakeover after \(Int(Date().timeIntervalSince(diagStart) * 1000))ms")
        logger.info("[Takeover] Agent loop resumed from browser takeover")

        // Take a screenshot so the agent sees what the user did during takeover
        let screenshotInput = BrowserActionInput(
            action: .screenshot, url: nil, selector: nil, text: nil,
            coordinateX: nil, coordinateY: nil, direction: nil, amount: nil,
            script: nil, userAgent: nil, maxDepth: nil, tabId: nil
        )
        let imageOwner = sessionId
        if let result = try? await browserTabPool.execute(action: screenshotInput, owner: imageOwner),
           let b64 = result.base64Image,
           let data = Data(base64Encoded: b64) {
            let prepared = await AttachmentImageCodec.modelImage(data,
                maxBytes: Self.rawBytesForBase64Budget(Self.kPerImageMaxBytes))
            guard !Task.isCancelled, !userDidCancel, imageOwner == sessionId else { return }
            // Persist the takeover screenshot the same way browser_use
            // does so request-level budget elision can point the model
            // back at it via read_image.
            let timestamp = Int(Date().timeIntervalSince1970)
            let screenshotFilename = "takeover_\(timestamp).jpg"
            let sid = sessionId ?? "unknown"
            let persistDir = Self.minisBrowserPersistentDir(for: sid)
            try? FileManager.default.createDirectory(at: persistDir, withIntermediateDirectories: true)
            let persistPath = persistDir.appendingPathComponent(screenshotFilename)
            try? data.write(to: persistPath)
            let linuxPath = "\(Self.minisBrowserLinuxDir)/\(screenshotFilename)"

            // Inject a user message with the takeover screenshot so the model sees the current state
            let takeoverNote = "[Browser takeover] The user manually operated the browser. Here is a screenshot of the current browser state after their interaction."
            let msg: AgentMessage
            if let image = prepared.data, let mime = prepared.mimeType {
                msg = AgentMessage(role: .user, parts: [
                    .text(takeoverNote), .imageData(data: image, mimeType: mime, linuxPath: linuxPath)
                ])
            } else {
                let note = ModelImageGate.failurePlaceholder(reason: prepared.reason, linuxPath: linuxPath)
                msg = AgentMessage(role: .user, parts: [.text("[Browser takeover] User operated the browser. " + note)])
            }
            agentHistory.append(msg)
        }
    }

    /// Waits for the user to finish a mid-action browser takeover.
    /// Called after `browserTabPool.execute(action:)` when `browserTakeoverActive` is true.
    /// Returns a fresh screenshot result after the user finishes, or nil on timeout.
    func waitForMidActionTakeover() async -> BrowserActionResult? {
        logger.info("[Takeover] Mid-action: pausing browser action for user takeover")

        // Start 5-minute timeout
        let timeoutTask = Task {
            try? await Task.sleep(nanoseconds: 5 * 60 * 1_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                logger.info("[Takeover] Mid-action takeover timed out after 5 minutes")
                self.browserTakeoverActive = false
                if let c = self.midActionTakeoverContinuation {
                    self.midActionTakeoverContinuation = nil
                    c.resume()
                }
            }
        }
        self.takeoverTimeoutTask = timeoutTask

        // Suspend until the user finishes or timeout fires
        // [ContinuationDiag] (#181) This one DOES have a 5-minute timeout, so it
        // should always produce a matching "resumed" line. If a stall shows this
        // entering-without-resumed, the timeout task itself failed to fire —
        // which would point at Task.sleep being stretched (candidate 3) rather
        // than a plain deadlock.
        let diagStart = Date()
        logger.info("[ContinuationDiag] entering wait for midActionTakeover at \(Self.diagTimestamp(diagStart)) session=\(self.sessionId ?? "nil")")
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            self.midActionTakeoverContinuation = continuation
        }
        logger.info("[ContinuationDiag] resumed midActionTakeover after \(Int(Date().timeIntervalSince(diagStart) * 1000))ms")

        // Clean up timeout — if cancel() is a no-op, the timeout already fired
        let timedOut = timeoutTask.isCancelled == false
        timeoutTask.cancel()
        self.takeoverTimeoutTask = nil

        logger.info("[Takeover] Mid-action: resumed (timedOut=\(timedOut))")

        // Take a fresh screenshot so the agent sees the user's changes
        let screenshotInput = BrowserActionInput(
            action: .screenshot, url: nil, selector: nil, text: nil,
            coordinateX: nil, coordinateY: nil, direction: nil, amount: nil,
            script: nil, userAgent: nil, maxDepth: nil, tabId: nil
        )
        if let result = try? await browserTabPool.execute(action: screenshotInput, owner: sessionId) {
            return result
        }
        return nil
    }

    /// Called when the user dismisses the browser takeover sheet.
    func resumeFromBrowserTakeover() {
        browserTakeoverActive = false
        // Cancel mid-action timeout
        takeoverTimeoutTask?.cancel()
        takeoverTimeoutTask = nil
        // Resume mid-action continuation if active
        if let c = midActionTakeoverContinuation {
            midActionTakeoverContinuation = nil
            c.resume()
        }
        // Resume between-turn continuation if active
        if let c = takeoverContinuation {
            takeoverContinuation = nil
            c.resume()
        }
    }

    func stopCurrentCommand() {
        // A tool can be in several cancellable states:
        //   - one or more live iSH processes (runningCommandPids non-empty),
        //   - a pre-execution delay countdown (toolDelayWaitActive),
        //   - an in-flight browser_use load (a tab is mid-navigation).
        // Any of these is a valid stop target. [T-ios-browser-tool-stop-button]
        // Browser tools don't go through iSH, so without the hasLoadingTab arm
        // the per-bubble stop button was a NOOP for a hung `navigate` — it bailed
        // here because runningCommandPids was empty. Bail only when NONE apply,
        // so random taps don't poison the flag for a future real invocation.
        let browserLoading = browserTabPool.hasLoadingTab
        guard !runningCommandPids.isEmpty || toolDelayWaitActive || browserLoading
                || MinisOpenURLBroker.shared.hasRunningPreviews(for: self) else { return }
        commandCancelledByUser = true
        MinisOpenURLBroker.shared.cancelRunningPreviews(for: self)
        // Stop any in-flight browser page loads. stopLoading() resolves the
        // manager's navigationContinuation, so the awaited browserTabPool
        // .execute(action:) returns and the hung tool call completes.
        if browserLoading {
            let n = browserTabPool.stopAllLoading()
            logger.info("⏹️ stopCurrentCommand — stopped \(n) loading browser tab(s)")
        }
        // Stop ALL currently running shells — concurrent tool execution
        // can have many in flight at once and a stop tap should cancel
        // the entire batch. [T-concurrent-tools 2026-05-25]
        if !runningCommandPids.isEmpty {
            // [T-shell-stop-blocked-by-actor] SYNCHRONOUS and nonisolated —
            // deliberately not `Task { await …stopCurrentCommand() }`.
            //
            // That form has to queue on the coordinator actor, and the case
            // Stop exists for is exactly when the coordinator is stuck: a
            // guest process wedged on iSH's global `pids_lock` blocks the
            // actor, so the kill request sat in the queue behind the very
            // thing it was meant to kill. Field crash 2026-08-23 20:11 shows
            // no `Coordinator stopping command` line at all — the user
            // pressed Stop and the code never ran.
            //
            // Killing needs nothing from the actor but the pid, which is
            // mirrored under a lock, so this runs right here on the caller.
            // [T-p0-stop-scope] Only THIS session's pids. The coordinator has
            // always keyed in-flight pids by session and accepted the filter;
            // calling it unfiltered meant a Stop in one chat killed the shell
            // commands of every other concurrently running chat. A vm with no
            // session id yet cannot own a running command (commands run after
            // ensureSession), so nil here is logged rather than widened.
            let killed: Int
            // [T-agent-wrapup-turn] Shell commands run under fsSessionId (the
            // parent's id for an agent child, see the shared workspace) and the
            // coordinator files in-flight pids under THAT id — so a child that
            // scoped the kill to its own sessionId found 0 pids and its tool
            // never stopped.
            if let sid = fsSessionId ?? sessionId {
                killed = ISHExecutionCoordinator.stopAllNonisolated(sessionId: sid)
            } else {
                logger.warning("⏹️ stopCurrentCommand — no sessionId on vm=\(self.vmInstanceId); nothing to scope the kill to")
                killed = 0
            }
            logger.info("⏹️ stopCurrentCommand — signalled \(killed) shell pid(s) sid=\(self.sessionId?.prefix(8) ?? "nil")")
        }
        runningCommandPids.removeAll()
        commandStartTime = nil
    }

    func clearChat() {
        if !clearTurnContinuationReceipt() {
            logger.warning("[TurnContinuationReceipt] clear_readback_failed")
        }
        messages.removeAll()
        agentHistory.removeAll()
        toolSnapshots.removeAll()
        errorMessage = nil
        cachedLatestMarker = nil
        toolLoopDetector.reset()

        if let sessionId {
            Task { await ISHExecutionCoordinator.shared.sessionDidTerminate(sessionId: sessionId) }
            BrowserTabPool.deletePersistedData(for: sessionId)
            BrowserUseOffloadBridge.releasePool(forSession: sessionId)
            Task {
                await ChatStore.shared.deleteMessages(sessionId: sessionId)
                await ChatStore.shared.deleteCompactMarkers(sessionId: sessionId)
            }
        }
    }

}
