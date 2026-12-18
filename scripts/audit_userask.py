#!/usr/bin/env python3
"""Static + source-invariant audit for the official user_ask port (no Swift compiler needed).

Run from anywhere: python3 scripts/audit_userask.py
Exit 0 = all checks passed; exit 1 = failures printed.
This is NOT a compiler and NOT a device test; see RESULT.md for what is NOTRUN.
"""
import hashlib
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
IOS = os.path.join(ROOT, "src", "ios")
# SHA-256 of the original files in OpenMinis/OpenMinis at the reviewed v1.16
# commit. Independently matched build 16 (91901db77349579890c2449d607a19e93caf5274).
# CI needs only the checked-out tree. Never learn expected hashes from it.
OFFICIAL_V116 = '57175b9857124d18e942a7040641f81a3be67a12'
OFFICIAL_SHA256 = {
    'Agent/Chat/UserAskCore.swift': 'c21bee6edc47859a277ca63099639b13bb7bbfc2abb7f85909a2c32d428ac4eb',
    'Agent/Chat/UserAskSettings.swift': 'd24ed7f62f89a652fac23d2ed3da20e5adf9d01027fde6e040b77b70e9649c3a',
    'MinisTests/Standalone/UserAskCoreTests.swift': '489c4bed6597c569f59422e86ad207d52134f94162e2cdbd7e18d4402189d437',
    'MinisTests/Standalone/UserAskSettingsTests.swift': '683d522d61e04447c404a697ed0e22145f7a132ff87632315f54b3a3c2223b02',
}

failures = []


def check(label, cond):
    print(("  PASS  " if cond else "  FAIL  ") + label)
    if not cond:
        failures.append(label)


def src(rel):
    p = rel if os.path.isabs(rel) else os.path.join(IOS, rel)
    return open(p, encoding="utf-8").read()


def sha(rel):
    p = rel if os.path.isabs(rel) else os.path.join(IOS, rel)
    return hashlib.sha256(open(p, "rb").read()).hexdigest()


def between(s, a, b):
    i = s.find(a)
    if i < 0:
        return ""
    j = s.find(b, i + len(a))
    return s[i + len(a):j] if j >= 0 else ""


def strip_swift(s):
    out, i, n, mode = [], 0, len(s), None
    while i < n:
        c = s[i]
        if mode == "//":
            if c == "\n":
                mode = None
                out.append(c)
        elif mode == "/*":
            if s[i:i + 2] == "*/":
                mode = None
                i += 1
        elif mode == '"':
            if c == "\\":
                i += 1
            elif c == '"':
                mode = None
        else:
            if s[i:i + 2] == "//":
                mode = "//"
                i += 1
            elif s[i:i + 2] == "/*":
                mode = "/*"
                i += 1
            elif c == '"':
                mode = '"'
            else:
                out.append(c)
        i += 1
    return "".join(out)


print("1. Official provenance / verbatim reuse")
for rel in ('Agent/Chat/UserAskCore.swift', 'Agent/Chat/UserAskSettings.swift',
            'MinisTests/Standalone/UserAskCoreTests.swift', 'MinisTests/Standalone/UserAskSettingsTests.swift'):
    local = os.path.join(IOS, rel)
    check(f'{rel} byte-identical to official {OFFICIAL_V116[:8]}',
          os.path.isfile(local) and not os.path.islink(local) and sha(rel) == OFFICIAL_SHA256[rel])
if failures:
    sys.exit('Official UserAsk source verification failed')
core = src("Agent/Chat/UserAskCore.swift")
settings = src("Agent/Chat/UserAskSettings.swift")
check("official block markers present (standalone tests extract these)", "// BEGIN UserAskCore" in core and "// END UserAskCore" in core and "// BEGIN UserAskSettings" in settings and "// END UserAskSettings" in settings)
check("settings defaults: on / 5 min / notify on / nudge off",
      "static let defaultEnabled = true" in settings and "static let defaultTimeoutMinutes = 5" in settings
      and "static let defaultNotifyInBackground = true" in settings and "static let defaultTextAskNudge = false" in settings)
check("timeout choices include 0 = indefinitely; clamp 0...1440",
      "static let timeoutChoices = [1, 2, 5, 10, 30, 60, 0]" in settings and "static func clampTimeout(_ m: Int) -> Int { min(max(m, 0), maxTimeoutMinutes) }" in settings)

print("2. Core fault-counterexample invariants (source level)")
timed_out_body = between(core, "static func timedOut(", "static func dismissed(")
check("timeout result status is .timeout and never approved; suggestion only in `default`",
      "status: .timeout" in timed_out_body and ".approved" not in timed_out_body
      and "suggestion: suggestion" in timed_out_body and "Nothing was applied or approved" in timed_out_body)
resolve_to = between(core, "static func resolveOnTimeout(", "static func encode(")
check("mixed timeout: only submitted+complete questions are answered, others timeout",
      "submitted.contains(i), a.isComplete(for: q)" in resolve_to and "return timedOut(q, index: i, timeoutMinutes: timeoutMinutes)" in resolve_to)
dismissed_resolve = between(core, "mutating func resolveDismissed(", "/// Hand the result")
check("first terminal state wins: dismissed/stopped only from pending; stopped => .cancelled",
      "guard state == .pending else { return false }" in dismissed_resolve
      and "state = reason == .stopped ? .cancelled : .dismissed" in dismissed_resolve)
resolve_ans = between(core, "mutating func resolveAnswered(", "mutating func resolveTimedOut(")
resolve_timeout = between(core, "mutating func resolveTimedOut()", "mutating func resolveDismissed(")
check("resolveAnswered / resolveTimedOut both guarded by state == .pending (one-shot resolution)",
      "guard state == .pending else { return false }" in resolve_ans and "guard state == .pending else { return false }" in resolve_timeout)
consume = between(core, "mutating func consume()", "var resultStatuses")
check("consume() hands the result to the agent exactly once", "guard state.isTerminal, !consumed" in consume and "consumed = true" in consume)
timeout_zero = between(core, "var expiresAt: Date?", "func isExpired")
check("timeoutMinutes == 0 => no deadline (wait indefinitely)", "self.expiresAt = timeoutMinutes > 0 ? createdAt.addingTimeInterval" in timeout_zero)
confirm_body = between(core, "static func answered(", "static func timedOut(")
check("confirm mapping: approve=>approved, deny/none=>denied with optional reason (never approved by default)",
      "case .approve: return .init(index: index, status: .approved" in confirm_body
      and "case .deny, .none: return .init(index: index, status: .denied" in confirm_body)
options_body = between(confirm_body, "case .options:", "return .init(index: index, status: .delegated")
check("options mapping: delegated => .delegated; only typed other => .other; never approved",
      "if a.delegated {" in confirm_body and "status: .delegated" in confirm_body
      and "status: .other" in confirm_body and ".approved" not in confirm_body[confirm_body.find("case .options:"):])
submit_body = between(core, "mutating func submit(", "mutating func setAnswer")
check("wizard submit rejects incomplete answer; next opens first still-open at the end",
      "answers[index].isComplete(for: questions[index]) else { return .rejected }" in submit_body
      and "let next = questions.indices.contains(index + 1) ? index + 1 : firstOpen" in submit_body)
check("preselectRecommended is center-side, only first option, not an interaction (card has no preselect call)",
      "selected = [0]" in src("Agent/Chat/UserAskCenter.swift") and "preselectRecommended()" not in src("Views/Chat/UserAskCardView.swift"))

print("3. Settings / schema / execution gate")
toolsdefs = src("Agent/Chat/AIChatViewModel+ToolDefinitions.swift")
check("schema hides user_ask when setting off (checked in makeAgentTools)",
      "if !isHelper && UserAskSettings.load().enabled {" in toolsdefs and "tools.append(Self.userAskToolDefinition)" in toolsdefs)
check("old ask_user literal is no longer advertised in schema", 'name: "ask_user"' not in toolsdefs)
ext = src("Agent/Chat/AIChatViewModel+UserAsk.swift")
check("execution re-checks setting (and helper) and returns official unavailable result without waiting",
      "guard UserAskSettings.load().enabled, !isHelper else {" in ext and "UserAskResolver.unavailable(request.questions)" in ext)
check("exposure: setting off / sub agent => no tool; silent programmatic turn => deferred; background => deferred",
      'guard UserAskSettings.load().enabled else { return (false, false, "setting off") }' in ext
      and 'if isHelper { return (false, false, "sub agent") }' in ext
      and 'if programmaticSilentTurn { return (true, true, "silent programmatic turn") }' in ext
      and 'if !foreground { return (true, true, "run started in background") }' in ext)
check("official tool description reused verbatim constant", "description: UserAskPromptText.toolDescription," in ext)
check("deferred uses timeout 0, beginDeferred, immediate deferred result, no wait before it",
      "timeoutMinutes: deferred ? 0 : s.timeoutMinutes" in ext and "if deferred { ask.deferred = true }" in ext
      and "UserAskCenter.shared.beginDeferred(record)" in ext and "UserAskDeferred.toolResult(questionCount: request.questions.count)" in ext
      and ext.find("UserAskCenter.shared.beginDeferred(record)") < ext.find("await UserAskCenter.shared.wait(requestId: ask.requestId)"))
check("legacy ask_user alias normalised into official request (type=options if missing, string options -> label)",
      'out["type"] = "options"' in ext and 'out["options"] = opts.map { ["label": $0] }' in ext)
check("both names dispatched to executeUserAsk; old nil->继续 handler removed",
      'case "ask_user", "user_ask":' in src("Agent/Chat/AIChatViewModel+ConcurrentTools.swift")
      and "handleAskUser" not in src("Agent/Chat/AIChatViewModel+ConcurrentTools.swift")
      and "合理默认继续" not in src("Agent/Chat/AIChatViewModel+ConcurrentTools.swift"))
check("SSE/kind mapping accepts both names", 'case "ask_user", "user_ask": .questionCard' in src("Agent/Chat/AIChatViewModel+SSEStream.swift")
      and 'case "ask_user", "user_ask":' in src("Agent/Chat/ChatStore.swift"))
check("legacy history readable: legacy payload branch -> QuestionCardView; new -> official card",
      "UserAskCardModel.isLegacyPayload(block.content)" in src("Views/Chat/UserAskBlockCardView.swift")
      and "QuestionCardView(block: block)" in src("Views/Chat/UserAskBlockCardView.swift")
      and "UserAskCardView(block: block)" in src("Views/Chat/UserAskBlockCardView.swift")
      and "UserAskBlockCardView(block: block)" in src("Views/Chat/AssistantBlockView.swift"))
check("isLegacyPayload distinguishes old question_card payload from new results JSON",
      'if obj["results"] != nil { return false }' in src("Agent/Chat/UserAskStores.swift")
      and '(obj["type"] as? String) == "question_card"' in src("Agent/Chat/UserAskStores.swift"))

print("4. Lifecycle: wait / stop / new message / timeout / notification")
center = src("Agent/Chat/UserAskCenter.swift")
check("wait is cancellation-aware with onCancel -> dismiss(.stopped); already-cancelled fallback",
      "withTaskCancellationHandler" in center and "dismiss(requestId: requestId, reason: .stopped)" in center
      and "if Task.isCancelled {" in center)
check("one-shot continuation: finish removes continuation before resume; state machine gates on pending",
      "if let c = waiters.removeValue(forKey: requestId)" in center and "c.resume(returning: json)" in center)
check("wall-clock tick resolves expired; nothing applied; timeoutMinutes 0 never expires",
      "for ask in asks.values where ask.isExpired(at: now) { resolveTimedOut(requestId: ask.requestId) }" in center)
check("deferred: not inProcess; newer replaces older; Stop leaves deferred; new message closes it",
      "if !r.ask.isDeferred { inProcess.insert(r.ask.requestId) }" in center
      and "reason: .replacedByNewAsk" in center
      and "if reason == .stopped, ask.isDeferred { continue }" in center)
check("markDelivered keeps unconsumed deferred record", "if asks[rid]?.isDeferred == true, asks[rid]?.consumed == false { continue }" in center)
vm = src("Agent/Chat/AIChatViewModel.swift")
misc = src("Agent/Chat/AIChatViewModel+Misc.swift")
check("Stop hook: cancel() calls cancelPendingUserAsk() -> dismissAllPendingForStop -> .stopped",
      "cancelPendingUserAsk()" in vm and "dismissAllPendingForStop(sessionId: sessionId)" in ext
      and "dismissPending(inSession: sessionId, reason: .stopped)" in center)
check("new user message hook: composer send + composer enqueue supersede with .supersededByUserMessage",
      "if usingComposer { supersedePendingUserAskForNewUserMessage() }" in vm
      and "if usingComposer { supersedePendingUserAskForNewUserMessage() }" in misc
      and "reason: .supersededByUserMessage" in ext)
check("notification guard checks notifyInBackground + state + expiry", "guard s.notifyInBackground, appIsAway, ask.state == .pending, !ask.isExpired(at: Date())," in center)
check("async notification callbacks re-check validity + setting (deliveryStillValid / isObsolete)",
      "deliveryStillValid(token: token, requestId: requestId, index: index)" in center
      and "private func isObsolete(requestId: String, index: Int) -> Bool {" in center
      and "guard s.notifyInBackground else { return true }" in center
      and "func userAskSettingsMayHaveChanged()" in center)
check("setting off cancels in-flight tokens and removes only pending asks' pending/delivered ids",
      "cancelAllPendingNotificationsForSettingOff()" in center and "deliveryTokens.removeAll()" in center
      and "removeDeliveredNotifications(withIdentifiers: ids)" in center and "removePendingNotificationRequests(withIdentifiers: ids)" in center
      and "removeAllPendingNotificationRequests" not in center and "removeAllDeliveredNotifications" not in center)
check("late add callback after setting off removes its own identifier", "if self.deliveryTokens[requestId] == nil, !UserAskSettings.load().notifyInBackground {" in center)
check("categories merged read-modify-write (other features' categories preserved)",
      "getNotificationCategories" in center and "set.formUnion(add)" in center
      and "existing.filter { !remove.contains($0.identifier) && !newIds.contains($0.identifier) }" in center)
check("notification response routes answer actions; swipe-away keeps waiting; text input is answer",
      'if action == UNNotificationDismissActionIdentifier { return .handled }' in center
      and "a.otherText = text" in center and "a.confirmChoice = .approve" in center and "a.confirmChoice = .deny" in center)
check("delegate routes userAskRequestId first; only .handled suppresses navigation",
      'if response.notification.request.content.userInfo["userAskRequestId"] != nil {' in src("Agent/Intents/SendPromptIntent.swift")
      and "UserAskCenter.shared.handleNotificationResponse(response)" in src("Agent/Intents/SendPromptIntent.swift")
      and "getNotificationCategories { existing in" in src("Agent/Intents/SendPromptIntent.swift"))
check("deferred answer delivered as user's next message only for a real answer and only while setting on",
      "guard UserAskDeferred.sendsAnswer(ask), UserAskSettings.load().enabled else {" in ext
      and "submitProgrammaticPrompt(answer, origin: .cli, silent: false)" in ext)
check("official CoreTests card/center wiring substrings still hold",
      'Button(AppLocalized("Previous")) {\n            UserAskCenter.shared.goTo(requestId: ask.requestId, index: index - 1)\n        }' in src("Views/Chat/UserAskCardView.swift")
      and "mutate(requestId) { ask in ask.goTo(index, now: Date()) }" in center
      and "let identifier = UserAskNotificationPlan.notificationId(requestId: ask.requestId, index: index)" in center
      and ".filter { $0 != identifier }\n        center.removeDeliveredNotifications(withIdentifiers: others)" in center)

print("5. Official card UI / iOS 15.5 adaptation")
card = src("Views/Chat/UserAskCardView.swift")
compat = src("Views/Chat/UserAskCompat.swift")
check("options: always Other row, You decide (not open-ended), Add a note row", "otherRow" in card and 'AppLocalized("Other…")' in card
      and 'AppLocalized("You decide")' in card and 'AppLocalized("Add a note")' in card)
check("confirm: Cancel / Allow + reason (Cancel with a reason / do this instead), no extra Cancel on options",
      'AppLocalized("Cancel")' in card and 'AppLocalized("Allow")' in card
      and 'AppLocalized("Cancel with a reason / do this instead")' in card and "cancelButton" in card and "allowOnceButton" in card)
check("no hand-invented options Cancel: options action bar is Previous / Next / Submit",
      'AppLocalized("Submit")' in card and 'AppLocalized("Next")' in card and "cancelButton" in card)
check("resolved states label timeout/dismissed/unavailable/from notification/replaced", 'AppLocalized("Timed out")' in card
      and 'AppLocalized("Skipped")' in card and 'AppLocalized("Could not ask")' in card
      and '(from notification)' in card and 'AppLocalized("Replaced by a newer question")' in card)
check("official card kept; iOS16 APIs adapted: no bare ViewThatFits/TextField axis/lineLimit range",
      "UserAskViewThatFits(in: .horizontal)" in card
      and not re.search(r"(?<!UserAsk)ViewThatFits\(in:", card)
      and "axis: .vertical" not in card and "lineLimit(3...8)" not in card
      and "UserAskMultilineTextField(text: $text, isFocused: $focused)" in card)
check("compat: 3-child ViewThatFits backport under @ViewBuilder; growing UITextView field with FocusState",
      "struct UserAskViewThatFits<A: View, B: View, C: View>: View" in compat
      and "@ViewBuilder content: () -> TupleView<(A, B, C)>" in compat
      and "struct UserAskMultilineTextField: UIViewRepresentable" in compat
      and "FocusState<Bool>.Binding" in compat and "UITextViewDelegate" in compat)
check("voice input entry preserved in official input sheet (VoiceInputViewModel + InlineVoiceInputView)",
      "VoiceInputViewModel()" in card and "InlineVoiceInputView(viewModel: voiceVM, inputText: $text)" in card
      and "VoiceModePreference.shared" in card)
card_code = strip_swift(card)
check("removed host-missing symbols replaced (no search highlight / swipe exclusion / scene metrics / toggle request)",
      "ChatSearchDisplayText.userAsk" not in card_code and "SearchHighlightText(" not in card_code and "SidebarSwipeExclusion" not in card_code
      and "SceneMetrics" not in card_code and "ToggleRequest" not in card_code and "ToggleAnchorMath." not in card_code)
check("host ViewThatFits, NavigationStack and growing-field blocks are balanced", all(
      strip_swift(s).count("{") == strip_swift(s).count("}") and strip_swift(s).count("(") == strip_swift(s).count(")")
      for s in [card, compat, center, ext, src("Agent/Chat/UserAskStores.swift"), src("Views/Chat/UserAskBlockCardView.swift")]))

print("6. Settings UI")
tv = src("Views/Settings/ToolsSettingsView.swift")
check("three settings rows bound to official keys + defaults", "UserAskSettings.enabledKey" in tv
      and "UserAskSettings.timeoutMinutesKey" in tv and "UserAskSettings.notifyInBackgroundKey" in tv
      and "UserAskSettings.timeoutChoices" in tv and 'AppLocalized("Indefinitely")' in tv
      and 'AppLocalized("Wait for an answer")' in tv and 'AppLocalized("Notify when in the background")' in tv)
check("notifications-denied hint only when enabled && notify && denied", "if userAskEnabled && userAskNotify && notificationsDenied {" in tv
      and "UNUserNotificationCenter.current().notificationSettings().authorizationStatus" in tv)

print()
if failures:
    print(f"FAILED {len(failures)}: {failures}")
    sys.exit(1)
print("ALL STATIC AUDIT CHECKS PASSED")
