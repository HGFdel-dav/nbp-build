#!/usr/bin/env python3
"""Static wiring + strict Apple-SDK test for background task outcomes."""
from pathlib import Path
import json, os, shutil, subprocess, tempfile

R = Path(__file__).resolve().parents[1]
IOS = R / "src/ios"
bg = (IOS / "Agent/Chat/AIChatViewModel+BackgroundTask.swift").read_text()
vm = (IOS / "Agent/Chat/AIChatViewModel.swift").read_text()
manager = (IOS / "Agent/Background/BackgroundKeepAliveManager.swift").read_text()
registry = (IOS / "Agent/Jobs/AgentJobRegistry.swift").read_text()
helpers = (IOS / "Agent/Jobs/HelperRunner.swift").read_text()
enum = (IOS / "Agent/Chat/BackgroundTaskNotificationOutcome.swift").read_text()
tests = IOS / "MinisTests/Standalone/BackgroundTaskNotificationOutcomeTests.swift"
pbx = (IOS / "Minis.xcodeproj/project.pbxproj").read_text()
workflow = (R / ".github/workflows/openminis-app.yml").read_text()
manifest = json.loads((R / "scripts/app-build-inputs-438.json").read_text())
locales = json.loads((IOS / "Localizable.xcstrings").read_text())["strings"]
end_start = bg.find("func endBackgroundProcessing(finishLiveActivity: Bool = true) {")
end_block = bg[end_start:]

checks = {
    "iOS 15.5 Foundation-only result model is in the app target":
        "IPHONEOS_DEPLOYMENT_TARGET = 15.5;" in pbx and "BackgroundTaskNotificationOutcome.swift in Sources" in pbx and "import ActivityKit" not in enum,
    "failure is from the current sent-user boundary, not messages.last":
        "currentTurnAssistantMessage()?.error" in bg and "!rows[$0].isQueued" in bg and "messages.last?.error != nil || errorMessage != nil" not in bg,
    "system expiry is recorded only after the verified backing branch":
        bg.find("if backed {") < bg.find("backgroundTaskExpiredWithoutBacking = true") < bg.find("self.stopCurrentCommand()"),
    "system continuation and original keep-alive tracking remain":
        "self.backgroundSuspended = true" in bg and "BackgroundInterruptionTracker.shared.recordInterruption()" in bg and "self.stopCurrentCommand()" in bg,
    "user Stop is separate from model switch and job cleanup":
        ("backgroundNotificationUserStopped = userInitiated" in vm
         and "vm.cancel(userInitiated: false)" in registry
         and helpers.count("child.cancel(") == helpers.count("child.cancel(userInitiated: false)") == 4
         and helpers.count("guard registry.startBudget(jobId:") == 2
         and all(guard.split("else {", 1)[1].lstrip().startswith("child.cancel(userInitiated: false)")
                 for guard in helpers.split("guard registry.startBudget(jobId:")[1:])
         and "child.helperStoppedForTimeout = true\n        child.cancel(userInitiated: false)" in helpers
         and "job.terminationReason = .parentStopped }\n            child.cancel(userInitiated: false)" in helpers
         and helpers.count("Self.cutChildForBudget(job:") == 2),
    "state is consumed once and does not ride into a fresh run":
        "backgroundNotificationUserStopped = false" in bg and bg.count("backgroundTaskExpiredWithoutBacking = false") >= 3 and "if isProcessing && !oldValue" in vm,
    "outcome and summary reach the one scoped notification path":
        "BackgroundTaskNotificationOutcome.decide(" in bg and "outcome: outcome, wasBackground: wasBackground" in bg and '"sessionId": sessionId' in manager,
    "all four title states exist in normal and privacy notifications":
        all(x in manager for x in ["case .completed: mark", "case .failed: mark", "case .userStopped: mark", "case .interrupted: mark", 'AppLocalized("⏹ Task stopped")', 'AppLocalized("⏸ Task paused")', 'AppLocalized("1 task stopped")', 'AppLocalized("1 task paused")']),
    "ActivityKit keeps a separate legacy summary; only local notifications receive the four-state label":
        "lastMessages: sid.isEmpty ? [:] : [sid: liveActivitySummary]" in bg and "lastMessage: liveActivitySummary" in bg and "sessionTitle: sessionTitle, responseSummary: responseSummary, sessionId: sid, outcome: outcome" in bg,
    "privacy body uses outcome only, not prompt or reply text":
        "outcome: BackgroundTaskNotificationOutcome" in manager and "responseSummary" in manager and "if contentMustBeRedacted" in manager and "content.body = Self.privacyNotificationBody" in manager,
    "other notification categories survive task notification registration":
        "center.getNotificationCategories { existing in" in manager and "Set(existing.filter { $0.identifier != Self.bgTaskCategoryId })" in manager and "center.setNotificationCategories(categories)" in manager,
    "Shortcuts duplicate suppression and notification switch are retained":
        "let suppressGenericNotification = suppressGeneralCompletionNotification" in bg and "suppressGeneralCompletionNotification = false" in bg and "guard backgroundNotificationsEnabled else { return }" in manager,
    "system expiry publishes one local pause and leaves ActivityKit in-flight":
        "if finishLiveActivity, let sid = sessionId, !sid.isEmpty" in end_block and "let hadExpiredGrantWithoutBacking = backgroundTaskExpiredWithoutBacking" in end_block and end_block.find("let hadExpiredGrantWithoutBacking = backgroundTaskExpiredWithoutBacking") < end_block.find("backgroundTaskExpiredWithoutBacking = false") < end_block.find("guard backgroundTaskID != .invalid || hadExpiredGrantWithoutBacking || hadExpiredGrantWithBacking else { return }") and "self.endBackgroundProcessing(finishLiveActivity: false)" in bg and "Live Activity completion deferred for system pause" in end_block,
    "session lock and global privacy suppress alert content; reply text stays out of logs":
        "SessionLockStore.shared.isProtectionActive(for: sessionId)" in manager and "let contentMustBeRedacted = liveActivityPrivacyMode" in manager and "[BackgroundNotification] agentTurns[\\(idx)] hasToolUse=\\(hasToolUse(msg)) textLen=\\(textFromTurn(msg).count)" in bg and "first20=\\(String(responseSummary.prefix(20))" not in bg,
'four result enum and native test are listed in build inputs': 'src/ios/Agent/Chat/BackgroundTaskNotificationOutcome.swift' in manifest["files"] and 'src/ios/MinisTests/Standalone/BackgroundTaskNotificationOutcomeTests.swift' in manifest["files"] and tests.is_file() and "V64R_REQUIRE_SWIFT=1" in workflow,
    "localized Chinese status keys exist in both Simplified and Traditional":
        all(k in locales and all(l in locales[k].get("localizations", {}) for l in ("zh-Hans", "zh-Hant")) for k in ("1 task paused", "1 task stopped", "⏸ Task paused", "⏹ Task stopped", "Task paused. Open the session to continue.", "Task stopped by you.", "Task failed.")),
}
for name, ok in checks.items():
    print(("PASS " if ok else "FAIL ") + name)
if not all(checks.values()):
    raise SystemExit(1)

xcrun = shutil.which("xcrun")
if not xcrun:
    if os.environ.get("V64R_REQUIRE_SWIFT") == "1":
        print("FAIL xcrun/swiftc required by CI is unavailable")
        raise SystemExit(1)
    print("native BackgroundTaskNotificationOutcome test SKIP (xcrun unavailable)")
    raise SystemExit(0)
with tempfile.TemporaryDirectory(prefix="bg-task-notification-outcome-") as temp:
    binary = Path(temp) / "outcome-tests"
    command = [xcrun, "swiftc", "-parse-as-library",
               str(IOS / "Agent/Chat/BackgroundTaskNotificationOutcome.swift"),
               str(tests), "-o", str(binary)]
    result = subprocess.run(command, capture_output=True, text=True)
    if result.returncode:
        print(result.stdout, end=""); print(result.stderr, end="")
        raise SystemExit(result.returncode)
    run = subprocess.run([str(binary)], capture_output=True, text=True)
    print(run.stdout, end=""); print(run.stderr, end="")
    if run.returncode:
        raise SystemExit(run.returncode)
    print("native background notification outcome cases passed")
