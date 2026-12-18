//
//  AIChatViewModel+UserAsk.swift
//  Minis
//
//  [T-user-ask] Host-adapted port of the official 1.16
//  AIChatViewModel+UserAsk.swift (OpenMinis/OpenMinis@57175b98).
//
//  Reused from official verbatim: UserAskTool name, exposure rules (setting
//  off / sub agent / programmatic silent turn -> deferred), tool description
//  (`UserAskPromptText.toolDescription`), persist -> begin -> wait -> result,
//  Stop/new-message hooks, not-sent grouping + retry.
//
//  Host differences:
//  - The tool schema is expressed with this branch's `AgentToolParam`
//    (array + description) because the host provider layer has no nested
//    schema node; the description carries the exact official question shape.
//  - This branch's tools are `ask_user` (legacy) and `user_ask` (official
//    name). Only `user_ask` is advertised while the setting is on; execution
//    accepts both and normalises a legacy `ask_user` argument shape
//    ({id, question, options:[String]}) into the official request.
//  - Background detection uses UIApplication state (no AppLifecycle helper).
//  - Deferred delivery goes through the owner registered on UserAskCenter
//    instead of the official ViewModelCache/RawMessage recovery machinery.

import Foundation
import UIKit

enum UserAskTool {
    static let name = "user_ask"
    /// This branch's pre-port name; still dispatched, never advertised.
    static let legacyAlias = "ask_user"
    static let allNames: Set<String> = [name, legacyAlias]
}

extension Notification.Name {
    /// [T-user-ask-notsent-merge] A message's run of not-sent user_ask calls
    /// changed (object: the message id).
    static let userAskNotSentRegrouped = Notification.Name("userAskNotSentRegrouped")
}

private let userAskLogger = AppLogger(category: "UserAsk")

extension AIChatViewModel {

    // MARK: - Exposure (setting on, not a sub agent; silent turns deferred)

    /// Official computeUserAskExposure: a run no one can answer while it runs
    /// (programmatic silent turn, or started in the background) has the tool
    /// in deferred mode: the card is shown and stays open, the call returns
    /// at once, and the answer arrives as the user's next message.
    func computeUserAskExposure() -> (exposed: Bool, deferred: Bool, reason: String) {
        guard UserAskSettings.load().enabled else { return (false, false, "setting off") }
        if isHelper { return (false, false, "sub agent") }
        let foreground = UIApplication.shared.applicationState == .active
        if programmaticSilentTurn { return (true, true, "silent programmatic turn") }
        if !foreground { return (true, true, "run started in background") }
        return (true, false, "interactive foreground run")
    }

    var userAskExposed: Bool { computeUserAskExposure().exposed }
    var userAskDeferred: Bool { computeUserAskExposure().deferred }

    /// The official 1.16 `user_ask` definition. The host's AgentToolParam
    /// supports `.array` with a description only, so the 1-4 question object
    /// schema is spelled out there.
    static var userAskToolDefinition: AgentToolDefinition {
        AgentToolDefinition(
            name: UserAskTool.name,
            description: UserAskPromptText.toolDescription,
            parameters: [
                "questions": AgentToolParam(
                    type: .array,
                    description: "Required. 1-4 question objects: [{\"type\":\"options\"|\"confirm\",\"question\":\"…\",\"header\":\"short chip ≤12 chars\" (optional),\"options\":[{\"label\":\"≤12 chars\",\"description\":\"one line\"}] (options only, 2-4, best first; omit for an open-ended question),\"multi_select\":false (options only),\"impact\":\"what can be lost / can it be undone\" (confirm only),\"risk\":\"medium\"|\"high\" (confirm only),\"default\":\"0\" (options only: 0-based index of the option you would pick; never applied, returned on timeout as a suggestion)}]"
                ),
            ],
            required: ["questions"],
            propertyOrdering: ["questions"]
        )
    }

    // MARK: - Execution (parse -> block -> card + wait -> result JSON)

    /// Parse official arguments; if that fails, tolerate this branch's old
    /// `ask_user` shape (questions with `id` and no `type`) by adding
    /// `type: options` (an old question with no options was open-ended).
    nonisolated static func parseUserAskArgs(_ argsJson: String) -> Result<UserAskRequest, UserAskParseError> {
        guard let data = argsJson.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .failure(UserAskParseError("Tool arguments must be a JSON object with a `questions` array."))
        }
        if case .success = UserAskParser.parse(obj) { return UserAskParser.parse(obj) }
        var normalized = obj
        if let qs = obj["questions"] as? [[String: Any]] {
            normalized["questions"] = qs.map { q -> [String: Any] in
                var out = q
                if out["type"] == nil { out["type"] = "options" }
                if let opts = out["options"] as? [String] {
                    out["options"] = opts.map { ["label": $0] }
                }
                if let raw = out["multi_select"] as? Bool { out["multi_select"] = raw }
                return out
            }
        }
        return UserAskParser.parse(normalized)
    }

    /// Runs inside executeSingleToolUse. Parse -> persist -> card + notification
    /// -> wait -> result JSON. The setting is re-checked here (belt and braces
    /// for a request built before the switch flipped): a disabled ask returns
    /// the official `unavailable` result and never suspends the run.
    func executeUserAsk(argsJson: String, toolUseId: String, msgIdx: Int, blockIdx: Int) async -> (output: String, success: Bool) {
        let request: UserAskRequest
        switch Self.parseUserAskArgs(argsJson) {
        case .success(let r): request = r
        case .failure(let e):
            let out = "Error: \(e.message)"
            applyUserAskBlock(msgIdx: msgIdx, blockIdx: blockIdx) { block in
                block.kind = .questionCard
                block.content = out
                block.toolStatus = .failed(message: out)
            }
            regroupUserAskNotSent(msgIdx: msgIdx)
            return (out, false)
        }
        // The block is a user_ask card from here on: keep the official request
        // arguments on it (the card parses them on reload) and mark it running.
        applyUserAskBlock(msgIdx: msgIdx, blockIdx: blockIdx) { block in
            block.kind = .questionCard
            block.toolInputArgs = argsJson
            block.toolStatus = .running
        }
        guard UserAskSettings.load().enabled, !isHelper else {
            let out = UserAskResolver.encode(UserAskResolver.unavailable(request.questions))
            applyUserAskBlock(msgIdx: msgIdx, blockIdx: blockIdx) { block in
                block.kind = .questionCard
                block.content = out
            }
            return (out, true)
        }
        guard let sessionId else {
            let out = UserAskResolver.encode(UserAskResolver.unavailable(request.questions))
            applyUserAskBlock(msgIdx: msgIdx, blockIdx: blockIdx) { block in
                block.kind = .questionCard
                block.content = out
            }
            return (out, true)
        }
        let s = UserAskSettings.load()
        let exposure = computeUserAskExposure()
        let deferred = exposure.deferred
        var ask = PendingAsk(requestId: UUID().uuidString, sessionId: sessionId, toolCallId: toolUseId,
                             questions: request.questions, createdAt: Date(),
                             timeoutMinutes: deferred ? 0 : s.timeoutMinutes)
        if deferred { ask.deferred = true }
        ask.sessionTitle = await ChatStore.shared.getSession(sessionId)?.title
        let record = UserAskRecord(ask: ask)
        UserAskCenter.shared.registerOwner(self, sessionId: sessionId)
        if deferred {
            UserAskCenter.shared.beginDeferred(record)
            let out = UserAskDeferred.toolResult(questionCount: request.questions.count)
            applyUserAskBlock(msgIdx: msgIdx, blockIdx: blockIdx) { $0.content = out }
            notifyUserAskHeightChanged(msgIdx: msgIdx, blockIdx: blockIdx)
            userAskLogger.info("[UserAsk] DEFERRED sid=\(sessionId.prefix(8)) tool=\(toolUseId.prefix(16)) questions=\(request.questions.count)")
            return (out, true)
        }
        userAskLogger.info("[UserAsk] waiting_user ENTER sid=\(sessionId.prefix(8)) tool=\(toolUseId.prefix(16))")
        UserAskCenter.shared.begin(record)
        notifyUserAskHeightChanged(msgIdx: msgIdx, blockIdx: blockIdx)
        let result = await UserAskCenter.shared.wait(requestId: ask.requestId)
        applyUserAskBlock(msgIdx: msgIdx, blockIdx: blockIdx) { $0.content = result }
        notifyUserAskHeightChanged(msgIdx: msgIdx, blockIdx: blockIdx)
        UserAskCenter.shared.markDelivered(toolUseIds: [toolUseId])
        let statuses = (((try? JSONSerialization.jsonObject(with: Data(result.utf8))) as? [String: Any])?["results"] as? [[String: Any]])?
            .map { $0["status"] as? String ?? "?" } ?? []
        userAskLogger.info("[UserAsk] waiting_user EXIT sid=\(sessionId.prefix(8)) statuses=\(statuses) resultLen=\(result.count)")
        return (result, true)
    }

    private func applyUserAskBlock(msgIdx: Int, blockIdx: Int, _ body: (AssistantBlock) -> Void) {
        guard msgIdx < messages.count, blockIdx < messages[msgIdx].blocks.count else { return }
        body(messages[msgIdx].blocks[blockIdx])
    }

    /// [T-user-ask-notsent-merge] A user_ask call in message `msgIdx` just
    /// ended without being asked: recompute the message's not-sent runs.
    func regroupUserAskNotSent(msgIdx: Int) {
        guard msgIdx < messages.count else { return }
        let message = messages[msgIdx]
        guard UserAskNotSentGrouping.annotate(message.blocks) else { return }
        for (i, b) in message.blocks.enumerated() {
            if case .lead = UserAskNotSentStore.shared.role(b.id) { notifyUserAskHeightChanged(msgIdx: msgIdx, blockIdx: i) }
        }
        NotificationCenter.default.post(name: .userAskNotSentRegrouped, object: message.id)
        trackUserAskRetry()
    }

    // MARK: - New user message / Stop hooks

    /// A new user message in this session replaces any pending question (the
    /// official superseded_by_user_message dismissal). Called from `send()`
    /// when the user's own composer text is accepted.
    func supersedePendingUserAskForNewUserMessage() {
        guard let sessionId, UserAskCenter.shared.hasPendingAsk(inSession: sessionId) else { return }
        userAskLogger.info("[UserAsk] supersede sid=\(sessionId.prefix(8)) by new user message")
        UserAskCenter.shared.dismissPending(inSession: sessionId, reason: .supersededByUserMessage)
    }

    /// Stop: end every wait in this session now (a checked continuation does
    /// not observe task cancellation on its own schedule).
    func cancelPendingUserAsk() {
        guard let sessionId else { return }
        UserAskCenter.shared.dismissAllPendingForStop(sessionId: sessionId)
    }

    // MARK: - Retry a not-sent run

    func trackUserAskRetry() {
        UserAskRetryStore.shared.track(self)
        refreshUserAskRetryable()
    }

    func refreshUserAskRetryable() {
        guard let sid = sessionId else { return }
        var items: [UserAskRetryRule.Item] = []
        for m in messages where !m.isInternalBridge {
            switch m.role {
            case .user:
                items.append(.userTurn)
            case .assistant:
                for b in m.blocks {
                    guard case .questionCard = b.kind else { continue }
                    switch UserAskNotSentStore.shared.role(b.id) {
                    case .lead: items.append(.notSentLead(b.toolUseId ?? ""))
                    case .member: break
                    case .none: items.append(.asked)
                    }
                }
            default:
                break
            }
        }
        let lead = UserAskRetryRule.retryableLead(items, isProcessing: isProcessing,
                                                  retried: Set(UserAskRetryStore.shared.claims.ids))
        UserAskRetryStore.shared.setRetryable(sessionId: sid, leadToolUseId: lead, owner: self)
    }

    /// The user tapped Retry on a not-sent run: ask the model to call user_ask
    /// again through the normal prompt channel (not silent: the user just
    /// tapped, so the retry runs as an interactive foreground turn).
    func retryNotSentUserAsk(leadToolUseId: String) async -> Bool {
        guard !isProcessing, sessionId != nil, remoteDeviceId == nil, !isCompacting else { return false }
        let nudge = "<system-reminder>The user_ask call was not sent to the user. Call user_ask again with the same questions.</system-reminder>"
        let outcome = submitProgrammaticPrompt(nudge, origin: .cli, silent: false)
        switch outcome {
        case .rejected: return false
        default: return true
        }
    }

    /// The card changes height (shown, answered, collapsed): same re-measure
    /// path as a thinking block toggle.
    func notifyUserAskHeightChanged(msgIdx: Int, blockIdx: Int) {
        guard msgIdx < messages.count, blockIdx < messages[msgIdx].blocks.count else { return }
        NotificationCenter.default.post(name: .thinkingBlockToggled, object: messages[msgIdx].blocks[blockIdx].id)
    }

    // MARK: - Deferred / recovered delivery

    /// A deferred card answered while the vm is mid-run: write the real result
    /// into the in-memory transcript too, so every later request carries the
    /// user's choice. In place: no index moves.
    @discardableResult
    func replaceUserAskResultInMemory(toolUseId: String, output: String) -> Bool {
        var replaced = false
        for i in agentHistory.indices {
            for j in agentHistory[i].parts.indices {
                guard case .toolResult(let id, let name, _, let isError, let imageData, let imageMimeType,
                                       let pageURL, let imageLinuxPath, let isOffloadReadback) = agentHistory[i].parts[j],
                      id == toolUseId else { continue }
                agentHistory[i].parts[j] = .toolResult(id: id, name: name, content: output, isError: isError,
                                                      imageData: imageData, imageMimeType: imageMimeType,
                                                      pageURL: pageURL, imageLinuxPath: imageLinuxPath,
                                                      isOffloadReadback: isOffloadReadback)
                replaced = true
            }
        }
        for msg in messages {
            for k in msg.blocks.indices where msg.blocks[k].toolUseId == toolUseId {
                msg.blocks[k].content = output
            }
        }
        return replaced
    }

    /// After a recovered answer was appended to the transcript: continue the
    /// run (same guard as the official resumeAfterUserAsk).
    func resumeAfterUserAsk() {
        guard !isProcessing, canResume else { return }
        resume()
    }
}

extension AIChatViewModel: UserAskSessionDelivering {
    /// [T-user-ask-deferred] The deferred ask was answered (or closed): write
    /// its real result over the stored `deferred` one and, for a real answer,
    /// send the answer to the conversation as the user's next message.
    func deliverUserAskDeferred(_ ask: PendingAsk, json: String) {
        userAskLogger.info("[UserAsk] DEFERRED deliver req=\(ask.requestId.prefix(8)) state=\(ask.state.rawValue)")
        UserAskCenter.shared.markDeferredConsumed(requestId: ask.requestId)
        _ = replaceUserAskResultInMemory(toolUseId: ask.toolCallId, output: json)
        guard UserAskDeferred.sendsAnswer(ask), UserAskSettings.load().enabled else {
            userAskLogger.info("[UserAsk] DEFERRED req=\(ask.requestId.prefix(8)) state=\(ask.state.rawValue) — result filled in, no message sent")
            return
        }
        let answer = UserAskDeferred.answerMessage(ask)
        let outcome = submitProgrammaticPrompt(answer, origin: .cli, silent: false)
        userAskLogger.info("[UserAsk] DEFERRED req=\(ask.requestId.prefix(8)) answer submitted outcome=\(String(describing: outcome))")
    }

    /// A restored pending ask resolved with no live tool call waiting in this
    /// process: write the result into the visible transcript; an answered or
    /// timed-out ask resumes the run when it is resumable.
    func deliverUserAskRecovered(_ ask: PendingAsk, json: String) {
        userAskLogger.info("[UserAsk] RECOVER deliver req=\(ask.requestId.prefix(8)) state=\(ask.state.rawValue)")
        _ = replaceUserAskResultInMemory(toolUseId: ask.toolCallId, output: json)
        UserAskCenter.shared.markDelivered(toolUseIds: [ask.toolCallId])
        guard !isProcessing else { return }
        guard ask.state == .answered || ask.state == .timedOut else { return }
        resumeAfterUserAsk()
    }
}
