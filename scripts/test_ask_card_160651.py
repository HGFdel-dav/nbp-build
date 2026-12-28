#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Source contracts for build 433 UserAsk and retained 1.15 question history.

Check both dispatch names, the live wait and settings, and the two distinct
notification paths. Swift execution and rendered UI are separate gates.
"""
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
FAILURES = []


def check(name, cond, detail=""):
    if cond:
        print(f"  PASS  {name}")
    else:
        print(f"  FAIL  {name}  {detail}")
        FAILURES.append(name)


def read(rel):
    return (ROOT / rel).read_text(encoding="utf-8")


def section(text, start, end):
    # Missing switch arms should be reported like other failed contracts.
    if text.count(start) != 1:
        check('missing or duplicate entry ' + start, False)
        return ''
    body, found, _ = text.partition(start)[2].partition(end)
    check('bounded entry ' + start, bool(found and body.strip()))
    return body if found else ''


def ordered(text, *parts):
    for part in parts:
        _, found, text = text.partition(part)
        if not found:
            return False
    return True


def code(text):
    return '\n'.join(line for line in text.splitlines() if not line.lstrip().startswith('//'))


print("== UserAsk 433 and legacy question card source contracts ==")

# 1) Kind exists and is NOT a tool kind.
models = read("src/ios/Agent/Chat/ChatModels.swift")
check("AssistantBlockKind has .questionCard", "case questionCard" in models)
infra = read("src/ios/Agent/MessageList/MessageListInfrastructure.swift")
check("isToolKind excludes questionCard",
      re.search(r"case \.text, \.thinking, \.info, \.questionCard:\s*return false", infra) is not None)

# 2-3) Both saved and streaming cards support old and new tool names.
arm = 'case "ask_user", "user_ask":'
store = code(read('src/ios/Agent/Chat/ChatStore.swift'))
sse = code(read('src/ios/Agent/Chat/AIChatViewModel+SSEStream.swift'))
check('both names decode into a stored card', re.search(re.escape(arm) + r'\s*kind = \.questionCard\b', store))
check('both names stream as a card', arm + ' .questionCard' in sse)

# 4) Advertise one tool. The former name is an input alias only.
td = code(read('src/ios/Agent/Chat/AIChatViewModel+ToolDefinitions.swift'))
ext = code(read('src/ios/Agent/Chat/AIChatViewModel+UserAsk.swift'))
center = code(read('src/ios/Agent/Chat/UserAskCenter.swift'))
settings = code(read('src/ios/Agent/Chat/UserAskSettings.swift'))
core = code(read('src/ios/Agent/Chat/UserAskCore.swift'))
schema = section(ext, 'static var userAskToolDefinition:', 'nonisolated static func parseUserAskArgs(')
check('register only the enabled, non-helper official tool',
      re.search(r'if !isHelper && UserAskSettings\.load\(\)\.enabled \{\s*tools\.append\(Self\.userAskToolDefinition\)', td)
      and td.count('tools.append(Self.userAskToolDefinition)') == 1 and 'name: "ask_user"' not in td
      and 'static let name = "user_ask"' in ext and 'static let legacyAlias = "ask_user"' in ext
      and 'name: UserAskTool.name,' in schema)
check('official prompt waits for the user', 'description: UserAskPromptText.toolDescription,' in schema
      and 'the card waits for them' in core)
check('timeout is not approval', 'Only `approved` authorizes a confirm' in core
      and 'On timeout nothing was applied' in core and 'status: .timeout' in core)
check('required questions array', re.search(r'"questions": AgentToolParam\(\s*type: \.array,', schema)
      and 'required: ["questions"]' in schema)
check('legacy options are normalized before dispatch', ordered(ext, 'if out["type"] == nil { out["type"] = "options" }',
      'out["options"] = opts.map { ["label": $0] }', 'return UserAskParser.parse(normalized)'))

# 5) Param type plumbing for .array across providers.
prov = read("src/ios/Providers/AgentProvider.swift")
check("AgentParamType has .array", "case array" in prov)
anthropic = read("src/ios/Providers/Anthropic/AnthropicAgentProvider.swift")
check("Anthropic schema maps .array", re.search(r"case \.array: \.array", anthropic) is not None)
gemini = read("src/ios/Providers/Gemini/GeminiAgentProvider.swift")
check("Gemini schema maps ARRAY", re.search(r"case \.array: return \"ARRAY\"", gemini) is not None)

# 6) Handler wired into the tool dispatch switch.
ct = code(read('src/ios/Agent/Chat/AIChatViewModel+ConcurrentTools.swift'))
dispatch = section(ct, arm, 'case "shell_execute":')
execute = section(ext, 'func executeUserAsk(', 'private func applyUserAskBlock(')
wait = section(center, 'func wait(requestId:', 'func updateAnswer(')
finish = section(center, 'private func finish(', 'func markDeferredConsumed(')
check('both names call the same handler and forward its result',
      ordered(dispatch, 'let askResult = await executeUserAsk(argsJson: argsJson, toolUseId: tu.id, msgIdx: msgIdx, blockIdx: blockIdx)',
              'toolOutput = askResult.output', 'toolSuccess = askResult.success', 'break')
      and 'case "ask_user":' not in ct and 'case "user_ask":' not in ct)
check('disabled or helper calls return unavailable before any wait',
      ordered(execute, 'Self.parseUserAskArgs(argsJson)', 'guard UserAskSettings.load().enabled, !isHelper else {',
              'UserAskResolver.unavailable(request.questions)', 'return (out, true)', 'let s = UserAskSettings.load()'))
check('interactive request binds the card, waits, and records delivery',
      ordered(execute, 'UserAskCenter.shared.begin(record)', 'let result = await UserAskCenter.shared.wait(requestId: ask.requestId)',
              '$0.content = result', 'UserAskCenter.shared.markDelivered(toolUseIds: [toolUseId])', 'return (result, true)'))
check('deferred request returns immediately before the foreground wait',
      ordered(execute, 'if deferred {', 'UserAskCenter.shared.beginDeferred(record)',
              'UserAskDeferred.toolResult(', 'return (out, true)', 'UserAskCenter.shared.begin(record)'))
check('configured timeout defaults to five minutes, zero waits indefinitely',
      'static let defaultTimeoutMinutes = 5' in settings and 'static let timeoutChoices = [1, 2, 5, 10, 30, 60, 0]' in settings
      and 's.timeoutMinutes = clampTimeout((d.object(forKey: timeoutMinutesKey) as? Int) ?? defaultTimeoutMinutes)' in settings
      and 'timeoutMinutes: deferred ? 0 : s.timeoutMinutes' in execute
      and 'self.expiresAt = timeoutMinutes > 0 ? createdAt.addingTimeInterval' in core
      and 'for ask in asks.values where ask.isExpired(at: now) { resolveTimedOut(requestId: ask.requestId) }' in center)
check('cancellation always dismisses the active wait as stopped',
      ordered(wait, 'withTaskCancellationHandler', 'withCheckedContinuation', 'waiters[requestId] = c', 'if Task.isCancelled {',
              'dismiss(requestId: requestId, reason: .stopped)', 'onCancel:', 'dismiss(requestId: requestId, reason: .stopped)')
      and 'state = reason == .stopped ? .cancelled : .dismissed' in core)

# 7) VM state + resume APIs.
vm = read("src/ios/Agent/Chat/AIChatViewModel.swift")
check("@Published activeQuestionCard", "@Published var activeQuestionCard: ActiveQuestionCard?" in vm)
check("card is reference state for timeout task", "final class ActiveQuestionCard" in vm)
check('completed before waiter registration returns the stored result',
      ordered(wait, 'ask.state.isTerminal, let json = ask.resultJSON { return json }', 'withCheckedContinuation',
              'ask.state.isTerminal, let json = ask.resultJSON', 'c.resume(returning: json)', 'waiters[requestId] = c'))
check('clear waiter once and stop shared timer only after the last pending ask',
      ordered(finish, 'removeNotification(requestId: requestId,', 'if let c = waiters.removeValue(forKey: requestId)',
              'c.resume(returning: json)', 'if !asks.values.contains(where: { $0.state == .pending })',
              'tickTask?.cancel()', 'tickTask = nil') and finish.count('c.resume(') == 1)
check('Stop dismisses active waits and leaves deferred cards open',
      re.search(r'func cancel\(scope: StopScope = \.everything, userInitiated: Bool = true\) \{[\s\S]*?cancelPendingUserAsk\(\)', code(vm))
      and 'UserAskCenter.shared.dismissAllPendingForStop(sessionId: sessionId)' in ext
      and 'if reason == .stopped, ask.isDeferred { continue }' in center)
check('new composer message supersedes the pending question',
      'if usingComposer { supersedePendingUserAskForNewUserMessage() }' in code(vm)
      and 'dismissPending(inSession: sessionId, reason: .supersededByUserMessage)' in ext)
check("submitQuestionAnswers API", "func submitQuestionAnswers(_ answers: [String: String])" in vm)
check("cancelQuestionCard API", "func cancelQuestionCard()" in vm)

# 8) UI: card view exists and is rendered.
qcv_path = ROOT / "src/ios/Views/Chat/QuestionCardView.swift"
check("QuestionCardView.swift exists", qcv_path.exists())
qcv = qcv_path.read_text(encoding="utf-8", errors="replace") if qcv_path.exists() else ""
check("card view has live/interactive state", "private var isLive: Bool" in qcv)
check("card view submits via vm", "vm.submitQuestionAnswers" in qcv)
check("card view cancels via vm", "vm.cancelQuestionCard()" in qcv)
check("card view shows unconfirmed notice", "未确认" in qcv)
abv = read("src/ios/Views/Chat/AssistantBlockView.swift")
bridge = code(read('src/ios/Views/Chat/UserAskBlockCardView.swift'))
card = code(read('src/ios/Views/Chat/UserAskCardView.swift'))
check('legacy payloads and current cards render through distinct paths',
      re.search(r'case \.questionCard:\s*UserAskBlockCardView\(block: block\)', code(abv))
      and re.search(r'if UserAskCardModel\.isLegacyPayload\(block.content\) \{\s*QuestionCardView\(block: block\)\s*\} else \{\s*UserAskCardView\(block: block\)', bridge))
check('the new card submits and confirms or denies explicitly',
      'UserAskCenter.shared.submitQuestion(requestId: ask.requestId, index: index)' in card
      and 'UserAskCenter.shared.confirm(requestId: ask.requestId, index: index, choice: .deny, note: answer.note)' in card
      and 'UserAskCenter.shared.confirm(requestId: ask.requestId, index: index, choice: .approve)' in card
      and 'case .deny, .none: return .init(index: index, status: .denied' in core)
check('wizard resolves only on the final completed question',
      ordered(center, 'switch ask.submit(index, now: Date())', 'case .rejected: break', 'case .advanced(let next):',
              'case .complete: resolveNow = true', 'if resolveNow { resolveAnswered(requestId: requestId, source: .app) }'))

# 9) List plumbing: accessibility id, estimate, tool-name logging.
v3 = read("src/ios/Agent/MessageList/CollectionViewMessageListV3.swift")
check("V3 accessibility id", 'case .questionCard: return "assistantQuestionBlock"' in v3)
check("V3 precalc estimate branch", re.search(r"case \.questionCard:\s*// \[T-115-ask-card\][\s\S]*?setEstimatedHeight", v3) is not None)
check("V3 height estimator exists", "estimateQuestionCardHeight" in v3)
check('V3 and message summaries use the advertised tool name',
      'case .questionCard: "user_ask"' in code(v3) and 'case .questionCard: return "user_ask"' in code(vm))
check('V3 keeps estimates for both formats', ordered(code(v3), 'static func estimateQuestionCardHeight(',
      'if !UserAskCardModel.isLegacyPayload(block.content)', 'UserAskCardModel.results(block.content)',
      'UserAskCardModel.request(block)', 'obj["questions"] as? [[String: Any]]'))

# 10) Detail sheet + clipboard export + background-task summary handle it.
toolsheet = read("src/ios/Views/Chat/ToolLiveSheet.swift")
check("ToolLiveSheet nav detail", re.search(r"case \.questionCard:\s*return \"user_ask\"", toolsheet) is not None)
check("ToolLiveSheet icon", "case .questionCard: Image(systemName: \"questionmark.circle\")" in toolsheet)
cmv = read("src/ios/Views/Chat/ChatMessageViews.swift")
check("fullMessageText includes card", "case .questionCard:" in cmv)
bt = read("src/ios/Agent/Chat/AIChatViewModel+BackgroundTask.swift")
check("BackgroundTask tool name", re.search(r"case \.questionCard: toolName = \"user_ask\"", bt) is not None)
check("toolDescription covers card", re.search(r"case \.questionCard:\s*return AppLocalized\(\"向你提问\"\)", models) is not None)

# 11) iOS 15 compatibility: no iOS16-only API in the new view.
check('no LabeledContent in either card', 'LabeledContent' not in qcv + bridge + card)
check('no PageTabViewStyle in either card', 'PageTabViewStyle' not in qcv + bridge + card)

# 12) A question or confirmation cannot use the shell permission setting.
check('no persistent approval or automatic default on either dispatch name',
      dispatch and execute and all(token not in (dispatch + ext + center + card).lower()
      for token in ('hostaccesspermission', 'alwaysallow', 'autodefaultmode')))
check('retired approval preferences are purged',
      '"agent.tools.userAsk.alwaysAllowRules"' in settings and '"agent.tools.userAsk.autoDefaultMode"' in settings
      and 'for k in present { d.removeObject(forKey: k) }' in settings)

# 13) [T-115-ask-alert] Waiting question stays discoverable outside its chat.
life = read("src/ios/Agent/Chat/ChatLifecycleSupport.swift")
check("alert center exists", "final class QuestionAlertCenter" in life)
check("alert registers the waiting card", "func questionAppeared(sessionId: String?, toolUseId: String" in life)
check("alert clears on answer/cancel/timeout", "func questionEnded(toolUseId: String)" in life)
background_observer = section(life, 'private func installObserversIfNeeded()', 'private func postIfNeeded()')
check("background event uses main callback without deferred Task hop",
      "forName: UIApplication.didEnterBackgroundNotification" in background_observer
      and "queue: .main" in background_observer
      and "MainActor.assumeIsolated" in background_observer
      and "self.postIfNeeded()" in background_observer
      and "Task { @MainActor in self?.postIfNeeded() }" not in background_observer)
check("notification delivery acquires a bounded background task", 'beginBackgroundTask(withName: "AskUserNotification")' in life and "endBackgroundTask(taskID)" in life)
check("permission state is checked before submission", "getNotificationSettings" in life and "settings.alertSetting == .enabled" in life and "settings.alertStyle != .none" in life)
check("first-run authorization result is handled", "authorization granted" in life and "authorization denied" in life)
check("system notification submission result is recorded", "submission accepted" in life and "submission failed code=" in life)
check("expired task is tied to its question ID", 'finishNotificationTask(for: taskItemID, reason: "expired")' in life)
check("alert posts a local notification", "UNNotificationRequest(" in life and '"sessionId": item.sessionId' in life)
check("alert notification does not expose the question", 'content.body = AppLocalized("打开 Minis 查看并回答，任务正在等待。")' in life)
check("alert diagnostic logs never contain question content", "question appeared" in life and "questionPrefix" not in life and "sessionPrefix" not in life)
check("question cleanup removes matching pending and delivered request", "removeDeliveredNotifications(withIdentifiers: ids)" in life and "removePendingNotificationRequests(withIdentifiers: ids)" in life)
check("question requests do not replace global notification categories", "setNotificationCategories([" not in life and "QUESTION_WAITING" not in life)
check("late submission callback cannot resurrect an ended question", "submission callback ignored reason=question_ended" in life and "removePendingNotificationRequests(" in life)
click = read("src/ios/Agent/Intents/SendPromptIntent.swift")
check("question notification click routes to its session", 'if let sessionId = userInfo["sessionId"] as? String, !sessionId.isEmpty' in click and 'logger.info("[AskAlert] notification tapped' in click)
check("notification delegate is registered during app launch", "ShortcutNotificationDelegate.shared.register()" in read("src/ios/AppDelegate.swift"))
check("foreground notifications preserve banner and sound", "completionHandler([.banner, .sound])" in click)
check("cold-start notification tap is buffered before navigation", "NotificationNavigationStore.shared.setPending(sessionId)" in click and 'name: Notification.Name("openSessionFromIntent")' in click)
check("alert has an in-app banner", "struct QuestionAlertBanner" in life)
# Active cards now register with UserAskCenter. QuestionAlertCenter above
# remains the legacy implementation and has different notification content.
begin = section(center, 'func begin(_ record:', 'func beginDeferred(')
post = section(center, 'private func postNotification(for ask:', 'private func isObsolete(')
check('register the pending card and notify on background transitions',
      ordered(begin, 'persist(r)', 'asks[r.ask.requestId] = r.ask', 'guard r.ask.state == .pending else { return }',
              'startTicking()', 'if appIsAway { postNotification(for: r.ask) }')
      and 'UserAskCenter.shared.appDidEnterBackground()' in center
      and 'for ask in asks.values where ask.state == .pending { postNotification(for: ask) }' in center)
check('notify only while pending and permitted',
      'guard s.notifyInBackground, appIsAway, ask.state == .pending, !ask.isExpired(at: Date())' in post
      and ordered(center, 'private func addNotification(', 'guard deliveryTokens[requestId] == token',
                  'guard !isObsolete(requestId: requestId, index: index)', 'guard settings.authorizationStatus == .authorized,',
                  'settings.alertSetting == .enabled,', 'settings.alertStyle != .none', 'center.add(request)'))
check('locked chat hides question text and option labels',
      ordered(post, 'let locked = SessionLockStore.shared.isProtectionActive(for: ask.sessionId)',
              'UserAskNotificationPlan.categoryId(for: ask, locked: locked)', 'if !locked,',
              'UserAskNotificationPlan.dynamicCategory(',
              'content.body = locked ? AppLocalized("This session is locked") : Self.notificationBody(ask)',
              'content.categoryIdentifier = categoryId')
      and post.count('content.body =') == 1
      and 'guard locked, id != confirmCategory else { return id }' in core)
check('notification keeps per-request identifiers and only opens the correct session',
      'content.userInfo = ["sessionId": ask.sessionId, "userAskRequestId": ask.requestId,' in post
      and '"userAskQuestionIndex": index]' in post
      and ordered(code(click), 'userInfo["userAskRequestId"] != nil', 'UserAskCenter.shared.handleNotificationResponse(response)',
                  'if outcome == .handled {', 'completionHandler()', 'self.handleNotificationNavigation('))
check('swipe away keeps waiting and stale answers cannot settle an ask',
      'if action == UNNotificationDismissActionIdentifier { return .handled }' in center
      and ordered(center, 'func answerAction(', 'guard ask.state == .pending, !ask.isExpired(at: Date()) else {',
                  'return .handled', 'guard questionsContain(ask, index), index == UserAskNotificationPlan.notifiedIndex(ask)',
                  'action == UserAskNotificationPlan.actionAllow', 'a.confirmChoice = .approve',
                  'action == UserAskNotificationPlan.actionCancel', 'a.confirmChoice = .deny'))
check('remove only matching notifications on resolution',
      ordered(center, 'private func removeNotification(', 'UserAskNotificationPlan.allNotificationIds(requestId: requestId',
              'center.removeDeliveredNotifications(withIdentifiers: ids)', 'center.removePendingNotificationRequests(withIdentifiers: ids)')
      and 'removeAllDeliveredNotifications' not in center and 'removeAllPendingNotificationRequests' not in center)
check("submit clears alert", "QuestionAlertCenter.shared.questionEnded(toolUseId: card.toolUseId)" in vm)
app = read("src/ios/MinisApp.swift")
check("banner mounted at app root", "QuestionAlertBanner()" in app)
chat = read("src/ios/Views/Chat/AIChatView.swift")
check("chat reports its visible session", "QuestionAlertCenter.shared.setVisibleSession(sessionId)" in chat)

print()
if FAILURES:
    print(f"FAILED: {len(FAILURES)} check(s): {FAILURES}")
    sys.exit(1)
print("ALL PASS")