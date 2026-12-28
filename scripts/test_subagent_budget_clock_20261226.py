#!/usr/bin/env python3
"""Strict regression for the isolated Foundation-only sub-agent budget policy."""
from pathlib import Path
import os,re,shutil,subprocess,tempfile
R=Path(__file__).resolve().parents[1]; I=R/'src/ios'
vm=(I/'Agent/Chat/AIChatViewModel.swift').read_text()
clock=(I/'Agent/Jobs/SubAgentBudgetClock.swift').read_text()
test=(I/'MinisTests/Standalone/SubAgentBudgetClockTests.swift').read_text()
pbx=(I/'Minis.xcodeproj/project.pbxproj').read_text()
workflow=(R/'.github/workflows/openminis-app.yml').read_text()
runner=(I/'Agent/Jobs/HelperRunner.swift').read_text()
registry=(I/'Agent/Jobs/AgentJobRegistry.swift').read_text()
tools=(I/'Agent/Chat/AIChatViewModel+ToolDefinitions.swift').read_text()
dispatch=(I/'Agent/Chat/AIChatViewModel+ConcurrentTools.swift').read_text()
checks={
 'model is Foundation-only and registered in the iOS 15.5 app target': 'import Foundation' in clock and 'SubAgentBudgetClock.swift in Sources' in pbx and 'IPHONEOS_DEPLOYMENT_TARGET = 15.5;' in pbx,
 'warn, deadline, tool-stop and cancellation policy is present': all(x in clock for x in ['case none, warn, askWrapUp, stopTool, cancel','wrapUpGrace: TimeInterval = 90','wrapUpToolPatience: TimeInterval = 20','warnLeadMax: TimeInterval = 60']),
 'extensions retain minute, count, total and cut-off caps': all(x in clock for x in ['maxTotalMinutes = 60','maxExtensions = 5','maxExtendMinutes = 30','guard !isCut','guard extensions < Self.maxExtensions','lifetimeMinutes + minutes <= Self.maxTotalMinutes','case cutOff = "cut_off"']),
 'tool and model-wait guard helpers are available': all(x in clock for x in ['mutating func markCut() -> Bool','static func skipsTool(wrapUpRequested: Bool, wrapUpRevoked: Bool)','static func cutsModelWait(_ action: Action, awaitingModel: Bool)']),
 '19 native checks exercise extension and wrap-up boundaries': len(re.findall(r'\bcheck\("',test)) == 19 and all(x in test for x in ['.failure(.budgetCap)','.failure(.extensionCap)','.failure(.cutOff)','extension inside wrap-up adds a fresh segment','only a waiting model call is cut at tool-stop']),
 'native gate is mandatory in full workflow': 'V64R_REQUIRE_SWIFT=1 python3 scripts/test_subagent_budget_clock_20261226.py' in workflow,
 'one registry clock is started once and used in wait plus background': 'registry.startBudget(jobId: job.id, minutes: minutes, startedAt: startedAt)' in runner and runner.count('registry.tickBudget(jobId: job.id)') >= 2 and 'converted: true' in runner,
 'extend is declared, dispatched, and updates the running child': '"extend"' in tools and 'case "status", "steer", "cancel", "extend"' in dispatch and 'registry.extendBudget(jobId: job.id, minutes: amount)' in runner and 'child.helperWrapUpRevoked = true' in runner,
 'extension caps and committed wrap-up cannot be undone': 'maxExtensions = 5' in clock and 'lifetimeMinutes + minutes <= Self.maxTotalMinutes' in clock and '!child.helperWrapUpHasWrittenText' in runner,
 'wrap-up can revoke before text but late tool is not dispatched': 'child.helperWrapUpRevoked = true' in runner and all(x in dispatch for x in ['SubAgentBudgetClock.skipsTool(wrapUpRequested:', 'wrapUpRevoked: helperWrapUpRevoked']),
 'final tool gate uses same budget flag': all(x in dispatch for x in ['if helperConfig != nil,','SubAgentBudgetClock.skipsTool(wrapUpRequested:', 'helperWrapUpRequested,\n                                         wrapUpRevoked: helperWrapUpRevoked']),
 'job status and both final result paths record reason and budget': 'var terminationReason: AgentJobTerminationReason' in registry and all(k in runner for k in ['"termination_reason"','"budget_total_minutes"','"budget_extension_count"']),
 'budget cancellation, parent stop and child self-cancel remain distinct': 'case .cancel:' in runner and 'terminationReason = .budgetExceeded' in registry and 'terminationReason = .userCancelled' in registry and 'terminationReason = .parentStopped' in registry,
 'wait/background keep original stop, wrap-up and bounded settle paths': all(x in runner for x in ['child.helperWrapUpRequested = true','child.stopCurrentCommand()','Self.awaitChildIdle(child, seconds: Self.helperWrapUpGraceSeconds)','if stopKeepsBackgroundWork','converted: true']),
 'model-only patience clears waiting state on first text or tool start': all(x in vm for x in ['helperAwaitingModel = !helperWrapUpInjected','helperAwaitingModel = false']) and all(x in (I/'Agent/Chat/AIChatViewModel+SSEStream.swift').read_text() for x in ['tracksHelper','case .toolUse(_, _)','helperAwaitingModel = false','helperWrapUpHasWrittenText = true']),
 'budget gate returns paired result before dispatch': dispatch.index('SubAgentBudgetClock.skipsTool(') < dispatch.index('content: message, isError: true') < dispatch.index('switch tu.name {', dispatch.index('SubAgentBudgetClock.skipsTool(')),
 'only the original toolUse handler consumes streamed tool calls': 'case .toolUse(_, _):' not in (I/'Agent/Chat/AIChatViewModel+SSEStream.swift').read_text() and 'case .toolUse(let rawTuId, let name):' in (I/'Agent/Chat/AIChatViewModel+SSEStream.swift').read_text(),
 'expiration hands back the wait clock; no duplicate status key': 'expiring: true' in runner and '"budget_expiring"' in runner and runner.count('"status": reportedStatus,') == 2,
 'timeout consistently classified and job monitors cancelled': 'job.budgetClock?.isCut == true' in registry and 'final = .timeout' in registry and 'budget.cancel()' in runner and 'watcher.cancel()' in runner,
 'both tickers re-arm after an unconsumed prior extension': runner.count('case .askWrapUp:') == 2 and all(block.index('child.helperWrapUpRevoked = false') < block.index('child.helperBudgetNotice = nil') < block.index('child.helperWrapUpRequested = true') < block.index('case .stopTool:') for block in runner.split('case .askWrapUp:')[1:]),
 'extension notices never become missed parent steering': 'child.pendingSteerMessages.append("The parent extended' not in runner and 'child.helperBudgetNotice = "The parent extended' in runner,
 'no-deliverable is not successful in the tool result': 'return (json, reportedStatus == "completed")' in runner,
 'extension label survives card reload': 'case "extend":' in (I/'Views/Chat/HelperBlockView.swift').read_text(),
 'wait-mode owner wins over detached registry close': 'job.origin == .tool, job.target.isChildOfCurrent, job.then == .none' in registry,
 'a timer deferred finish can still be claimed later': registry.index('finish deferred — child') < registry.index('job.finishClaimed = true') < registry.index('job.markFinished(final'),
}
ledger=registry.split('final class HelperRunLedger {',1)[1]
row=ledger.split('struct Row: Codable {',1)[1].split('var payload:',1)[0]
checks.update({
 'ledger stores only identifiers, dates, state and budgets': set(re.findall(r'\b(?:let|var) (\w+):',row))==set('child parent job started ended status reason delivery initial total extensions deadline prior'.split()),
 'durable writes are bounded and protected against unreadable state': all(x in ledger for x in ['rows.count > 500','guard loaded, let data','error.code == .fileReadNoSuchFile','.atomic, .completeFileProtectionUntilFirstUserAuthentication']),
 'only persisted running records become interrupted': 'for (key, saved) in disk where key == saved.child && rows[key] == nil' in ledger and 'row.status = "interrupted"' in ledger and 'row.delivery = "unconfirmed"' in ledger,
 'record begins after clock, updates on grant and after finish': registry.index('job.budgetClock = SubAgentBudgetClock') < registry.index('HelperRunLedger.shared.begin(job)') and 'if case .success = result { HelperRunLedger.shared.update(job) }' in registry and registry.index('job.markFinished(final') < registry.index('HelperRunLedger.shared.update(job, finished: true)') < registry.index('job.completionHook?(job)'),
 'delivery belongs to exact run and respects muted parents': ledger.count('row.job == job.id')>=2 and all('delivered(job, "'+x+'")' in registry for x in ('sent','queued','rejected','suppressed','parent_missing')),
 'history is parent-scoped, status-only and not a control action': 'if action == "status" {' in runner and 'history(parent: sid, prefix: jid)' in runner and '$0.parent == parent && $0.job.hasPrefix(prefix)' in ledger,
 'receipt matches job and child; completed runs require explicit follow-up': all(x in runner for x in ['(receipt["job_id"] as? String) == saved.job','let saved = HelperRunLedger.shared.record(child: child, parent: parent)','guard previous.status == "interrupted"','guard !onlyInterrupted','guard status != "completed" || !followUp.isEmpty','receipt.merge(saved.payload)','!registry.activeChildren(parent: parent)']),
})
notice=runner.split('func notifyInterruptedSubAgents(',1)[1].split('private static func validHelperBudget',1)[0]
resume=runner.split('func resumeInterruptedHelper(',1)[1]
view=(I/'Views/Chat/AIChatView.swift').read_text()
checks.update({
 'notice only for active unmuted visible unlocked local parent': all(k in notice for k in ['visible()', 'AppLifecycle.isActive', 'remoteDeviceId == nil', '!delegationResultsAreMuted', '!lock.isVisuallyLocked(parent)', '!lock.isLocked(child)', 'session.parentSessionId == parent', 'Self.activeSessionId == parent', 'permitted(), !lock.isLocked(child)']) and all(k in view for k in ['.task(id: interruptedNoticeParent)', 'helperSheetTarget == nil', 'isChatViewVisible, scenePhase == .active']),
 'notice is not a resume, claims exact run before submitting': 'resumeInterruptedHelper(' not in notice and notice.index('ledger.claimNotice(row)') < notice.index('submitProgrammaticPrompt(') and all(k in ledger for k in ['row.job == previous.job','row.parent == previous.parent','row.delivery == "not_sent"','if save() { return true }','rows[row.child] = previous']),
 'legacy transcript must end in a tool turn': all(k in resume for k in ['loadMessages(sessionId: childId).last','ChatStore.isInterruptedTail(role: tail.role, parts: tail.parts)','if case .toolResult = $0','block.toolInputArgs', 'args?["max_minutes"]']),
 'prior time survives restarts and counts against extension limit': all(k in resume for k in ['previous.total - prior','end.timeIntervalSince(row.started)','maxTotalMinutes - priorMinutes','!(1...left).contains(asked)','asked ?? original ?? Self.helperDefaultMinutes','priorMinutes: priorMinutes']) and 'job.budgetClock?.priorMinutes = priorMinutes' in registry,
 'resume reentry guard and explicit queue failure': all(k in resume for k in ['ledger.claimResume(childId)','defer { ledger.releaseResume(childId) }','!registry.isQueued(toolUseId: toolUseId, parent: parentSid)','guard registry.enqueueDelegation','liveSession.parentSessionId == parentSid','!fromQueue || !delegationResultsAreMuted']),
 'preserve old answers; no fake positional writes': 'msgIdx: 0, blockIdx: 0' not in resume and 'guard !finished.keepParentAnswer' in runner and 'if job.keepParentAnswer { continue }' in runner,
})
drain=registry.split('func drainQueuedDelegations()',1)[1].split('/// Cancel one job',1)[0]
new_job=runner.split('func executeDelegateTask(',1)[1].split('func executeAgentStatus(',1)[0]
delete=(I/'Agent/Chat/ChatStore.swift').read_text().split('private func deleteSessionLocalRowsOnly(',1)[1].split('if #available(iOS 17.0, *)',1)[0]
checks.update({
 'running and starting jobs share three slots per parent': all(k in registry for k in ['let maxConcurrentChildJobs = 3','let maxQueuedDelegations = 10','runningCount(parent: parent) + held < Self.maxConcurrentChildJobs','queuedCount(parent: item.parentSessionId) < Self.maxQueuedDelegations','starts.values.filter { $0.parent == parent }']),
 'scan past blocked parents; reserve before actor hops': drain.index('waiting.append(item); continue') < drain.index('let slot = reserve(') < drain.index('queuedDelegations = waiting') < drain.index('Task { @MainActor') < drain.index('defer { self.release(slot) }') < drain.index('await ChatStore.shared.sessionExists') < drain.index('self.holds(slot)'),
 'new task owns slot across both awaits': new_job.index('registry.reserve(') < new_job.index('await ChatStore.shared.createSession') < new_job.index('registry.holds(start)') < new_job.index('await child.loadSession()') < new_job.rindex('registry.holds(start)') < new_job.index('child.submitProgrammaticPrompt') < new_job.index('registry.markRunning') < new_job.rindex('registry.release(start)'),
 'old token cannot release a newer lease': 'starts.removeValue(forKey: slot.id)' in registry and 'starts = starts.filter { $0.value.parent != parentSessionId }' in registry and 'guard slot.parent == parentSid, slot.tool == toolUseId, registry.holds(slot)' in resume,
 'deletion clears only committed session identity': all(k in delete for k in ['sqlite3_step(stmt) == SQLITE_DONE','sqlite3_changes(db) == 1','sqlite3_finalize(stmt) == SQLITE_OK','removed, finalized, sqlite3_get_autocommit(db) != 0','HelperRunLedger.shared.removeDeletedSession(id)']) and '$0.key != id && $0.value.parent != id' in ledger,
})
scheduled=(I/'Agent/Jobs/ScheduledJobRunner.swift').read_text()
firing=scheduled.split('case .childOfCurrent(let parentSid, _):',1)[1].split('private static func presetFor',1)[0]
checks.update({
 'scheduled children reserve before suspension and recheck before dispatch': firing.index('while !registry.hasSlot(parent: parentSid)') < firing.index('registry.reserve(parent: parentSid') < firing.index('defer { registry.release(slot) }') < firing.index('await parentVM.loadSession()') < firing.index('await child.loadSession()') < firing.rindex('registry.holds(slot)') < firing.index('child.submitProgrammaticPrompt') < firing.index('registry.markRunning'),
 'busy manual child reports deferred and shares normal fire claim': '"deferred": true' in scheduled and 'persistence.begin(job, manual: manual)' in scheduled and 'defer { persistence.end(job) }' in scheduled,
})
for name,ok in checks.items(): print(('PASS ' if ok else 'FAIL ')+name)
if not all(checks.values()): raise SystemExit(1)
xcrun=shutil.which('xcrun')
if not xcrun:
 if os.environ.get('V64R_REQUIRE_SWIFT')=='1': print('FAIL xcrun/swiftc required by CI is unavailable');raise SystemExit(1)
 print('native SubAgentBudgetClock test SKIP (xcrun unavailable)');raise SystemExit(0)
with tempfile.TemporaryDirectory(prefix='subagent-budget-clock-') as tmp:
 exe=Path(tmp)/'budget-clock'
 p=subprocess.run([xcrun,'swiftc','-parse-as-library',str(I/'Agent/Jobs/SubAgentBudgetClock.swift'),str(I/'MinisTests/Standalone/SubAgentBudgetClockTests.swift'),'-o',str(exe)],capture_output=True,text=True)
 if p.returncode: print(p.stdout,end='');print(p.stderr,end='');raise SystemExit(p.returncode)
 p=subprocess.run([str(exe)],capture_output=True,text=True);print(p.stdout,end='');print(p.stderr,end='')
 if p.returncode:raise SystemExit(p.returncode)
