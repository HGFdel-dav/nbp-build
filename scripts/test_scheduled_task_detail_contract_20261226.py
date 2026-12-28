#!/usr/bin/env python3
"""Static contract for the scheduled-task detail slice on iOS 15.5."""
from pathlib import Path
import re
import json

ROOT = Path(__file__).resolve().parents[1]
IOS = ROOT / "src/ios"
models = (IOS / "Agent/Jobs/ScheduledTaskModels.swift").read_text()
registry = (IOS / "Agent/Jobs/AgentJobRegistry.swift").read_text()
store = (IOS / "Agent/Chat/ChatStore.swift").read_text()
page = (IOS / "Views/Chat/ScheduledTaskDetailView.swift").read_text()
callback = (IOS / "Views/Chat/AgentCallbackCellView.swift").read_text()
chat = (IOS / "Views/Chat/AIChatView.swift").read_text()
pbx = (IOS / "Minis.xcodeproj/project.pbxproj").read_text()
catalog = json.loads((IOS / "Localizable.xcstrings").read_text())["strings"]

checks = []
def check(name, cond):
    checks.append((name, bool(cond)))
    print(("PASS " if cond else "FAIL ") + name)

check("detail model has explicit non-interrupted status matrix",
      "enum ScheduledTaskStatus" in models and "case waiting, running, disabled, cancelled, failed, timedOut, completed, stopped" in models
      and "case interrupted" not in models)
check("trigger parser covers loop once cron immediate and completion",
      all(x in models for x in ["inner(\"loop\")", "inner(\"once\")", "inner(\"cron\")", "s == \"immediate\"", "inner(\"onCompletion\")"]))
check("history merge is newest-first and marks current/other/running",
      "static func mergeHistory" in models and "isCurrent" in models and "isOtherSession" in models and "isRunning" in models and "rows.sort" in models)
check("detail store reads persisted callback envelopes",
      "func scheduledFireMessages(jobId: String, limit: Int = 500)" in store and "ChatStore.shared.scheduledFireMessages(jobId: callback.jobId)" in models
      and "AgentCallback.parse(text)" in store and "callback.kind == .scheduled" in store)
check("detail store merges bounded in-memory fire log",
      "job?.fireLog" in models and "fireLogLimit = 500" in registry)
check("both scheduled fire paths append history and child completion resolves outcome",
      registry.count("appendFireLog(sessionId: sessionId") >= 2 and "appendFireLog(sessionId: sessionId, ok: nil)" in registry
      and "appendFireLog(sessionId: sessionId, ok: ok)" in registry
      and "fireLog.lastIndex(where: { $0.ok == nil })" in registry and "ok: final == .done" in registry)
check("card opens scheduled callback through the detail sheet",
      "if target.callback.kind == .scheduled" in chat and "ScheduledCallbackTaskDetailView(" in chat
      and "ToolLiveSheet(toolBlocks: [target.block]" in chat)
check("ordinary callback still uses the existing tool sheet",
      "else {" in chat[chat.find(".sheet(item: $agentCallbackDetail)"):chat.find(".onReceive(NotificationCenter.default.publisher(for: .openAgentCallback))")]
      and "ToolLiveSheet(toolBlocks: [target.block]" in chat
      and "callback.kind == .scheduled" in callback)
check("detail page exposes parameters prompt history and cancellation",
      all(x in page for x in ["parametersCard", "promptCard", "historyCard", "Cancel scheduled task", "func openSession"])
      and "struct ScheduledCallbackTaskDetailView" in page)
check("detail page uses iOS pasteboard API and has no duplicate view name",
      "UIPasteboard.general.string" in page and "struct ScheduledTaskDetailView: View" not in page
      and "struct ScheduledTaskDetailView: View" in (IOS / "Views/Settings/ScheduledTasksView.swift").read_text())
check("new detail-page strings exist in the localization catalog",
      all(key in catalog for key in ["Scheduled task", "Run history", "Waiting for next run", "Parameters", "Cancel scheduled task"]))
check("new Swift files are in the Xcode target",
      pbx.count("ScheduledTaskDetailView.swift") >= 3 and pbx.count("ScheduledTaskModels.swift") >= 3
      and "E5STD0002" in pbx and "E5STD0003" in pbx)

failed = [name for name, ok in checks if not ok]
print(f"checks={len(checks)} passed={len(checks)-len(failed)} failed={len(failed)}")
if failed:
    raise SystemExit("failed: " + "; ".join(failed))
