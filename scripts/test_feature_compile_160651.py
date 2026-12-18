#!/usr/bin/env python3
"""Parse actual changed Swift files and execute the actual user_ask / ask_user wait state.
Source extraction and structural contracts run on every host before the swiftc check.
Requires Apple's swiftc on CI; local iSH reports SKIP for native compilation, never a compile PASS.
"""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent.parent
BASE = '2ed178e'


def _region(text, start, end):
    """Never silently extract an empty, partial or ambiguous production region."""
    if text.count(start) != 1 or text.count(end) != 1:
        raise AssertionError(f'Question source boundary missing or duplicated: {start!r} .. {end!r}')
    a, b = text.index(start), text.index(end)
    if a >= b:
        raise AssertionError(f'Question source boundaries reversed: {start!r} .. {end!r}')
    return text[a:b]


def _require_ordered(text, *parts):
    for part in parts:
        _, found, text = text.partition(part)
        if not found:
            raise AssertionError(f'Missing or out-of-order question code: {part!r}')


# No app initialization, system notifications, logger output or real preferences.
SUPPORT = r'''
import Dispatch
struct AppLogger {
    let category: String
    func info(_ message: String) {}
}
func AppLocalized(_ key: String) -> String { key }
@MainActor final class MemoryRecords {
    private var rows: [String: UserAskRecord] = [:]
    func all() -> [String: UserAskRecord] { rows }
    func record(_ id: String) -> UserAskRecord? { rows[id] }
    func save(_ value: UserAskRecord) { rows[value.ask.requestId] = value }
    func remove(_ id: String) { rows.removeValue(forKey: id) }
}
'''

HOST = r'''
    private init() { lastNotifyInBackground = false }
    private let appIsAway = false
    private var settings: UserAskSettings {
        var value = UserAskSettings()
        value.notifyInBackground = false
        return value
    }
    private func makeCategory(_ spec: UserAskNotificationCategorySpec) -> UserAskNotificationCategorySpec { spec }
    private func mergeCategories(_ specs: [UserAskNotificationCategorySpec]) { preconditionFailure("notification") }
    private func postNotification(for ask: PendingAsk) { preconditionFailure("notification") }
    private var finishes: [String: Int] = [:]
    private func removeNotification(requestId: String, dropDynamicCategory: Bool) {
        finishes[requestId, default: 0] += 1
    }
'''

LEGACY_HOST = r'''
@MainActor final class QuestionAlertCenter {
    static let shared = QuestionAlertCenter()
    var ended: [String] = []
    func questionEnded(toolUseId: String) { ended.append(toolUseId) }
}
@MainActor final class LegacyHost {
    var activeQuestionCard: ActiveQuestionCard?
    let logger = AppLogger(category: "legacy")
'''

BEHAVIOR = r'''
// These helpers only drive or observe the production methods in the same file.
extension UserAskCenter {
    private func open(_ id: String, session: String = "active") {
        let q = UserAskQuestion(type: .confirm, question: "Continue?", header: nil,
                                options: nil, multiSelect: false, impact: nil, risk: .medium, defaultValue: nil)
        let ask = PendingAsk(requestId: id, sessionId: session, toolCallId: id,
                             questions: [q], createdAt: Date(), timeoutMinutes: 0)
        begin(UserAskRecord(ask: ask))
        precondition(asks[id]?.state == .pending && tickTask != nil)
    }

    private func registered(_ id: String) async -> Task<String, Never> {
        let pending = Task { @MainActor in await self.wait(requestId: id) }
        let limit = Date().addingTimeInterval(5)
        while waiters[id] == nil {
            precondition(Date() < limit, "waiter registration timed out")
            await Task.yield()
        }
        return pending
    }

    private func check(_ id: String, _ result: String, _ state: UserAskState, _ status: UserAskResultStatus) {
        guard let ask = asks[id] else { preconditionFailure(id) }
        precondition(ask.state == state && ask.resultJSON == result && ask.resultStatuses == [status], id)
        precondition(waiters[id] == nil && finishes[id] == 1, id)
        if state == .cancelled { precondition(ask.dismissReason == .stopped, id) }
        markDelivered(toolUseIds: [id])
        precondition(asks[id]?.consumed == true && records[id] == nil && !inProcess.contains(id), id)
    }

    func exercise() async {
        // A result is available before wait starts, or the caller was already cancelled.
        open("early")
        dismiss(requestId: "early", reason: .stopped)
        let early = await wait(requestId: "early")
        check("early", early, .cancelled, .dismissed)
        open("before")
        let before = Task { @MainActor in
            precondition(Task.isCancelled)
            return await self.wait(requestId: "before")
        }
        before.cancel() // Same actor, before it can register.
        let cancelledBefore = await before.value
        check("before", cancelledBefore, .cancelled, .dismissed)
        open("after")
        let after = await registered("after")
        after.cancel()
        let cancelledAfter = await after.value
        check("after", cancelledAfter, .cancelled, .dismissed)

        // An unrelated indefinite ask must keep the shared timer alive.
        open("other", session: "other")
        guard let timer = tickTask else { preconditionFailure("no shared timer") }
        let other = await registered("other")
        open("answer")
        let answered = await registered("answer")
        confirm(requestId: "answer", index: 0, choice: .approve)
        dismiss(requestId: "answer", reason: .stopped)
        confirm(requestId: "answer", index: 0, choice: .deny)
        resolveTimedOut(requestId: "answer")
        let answer = await answered.value
        check("answer", answer, .answered, .approved)
        open("deny")
        let denied = await registered("deny")
        confirm(requestId: "deny", index: 0, choice: .deny)
        let denial = await denied.value
        check("deny", denial, .answered, .denied)
        open("expired")
        let expired = await registered("expired")
        mutate("expired") { $0.expiresAt = Date(timeIntervalSince1970: 1) }
        tick()
        let timeout = await expired.value
        check("expired", timeout, .timedOut, .timeout)
        open("superseded")
        let old = await registered("superseded")
        dismissPending(inSession: "active", reason: .supersededByUserMessage)
        let replaced = await old.value
        check("superseded", replaced, .dismissed, .dismissed)
        precondition(asks["superseded"]?.dismissReason == .supersededByUserMessage)

        // Each round starts three independent tasks. The real MainActor arbitrates
        // installation vs two stop signals. Neither possible ordering may hang.
        var rounds = 0
        for i in 0..<500 {
            let id = "race-\(i)"
            open(id)
            let w = Task.detached { await UserAskCenter.shared.wait(requestId: id) }
            let a = Task.detached { await UserAskCenter.shared.dismiss(requestId: id, reason: .stopped) }
            let b = Task.detached { await UserAskCenter.shared.dismiss(requestId: id, reason: .stopped) }
            await a.value
            await b.value
            let value = await w.value
            check(id, value, .cancelled, .dismissed)
            rounds += 1
        }
        precondition(asks["other"]?.state == .pending && waiters.count == 1 && !timer.isCancelled)
        dismissAllPendingForStop(sessionId: "other")
        let stopped = await other.value
        check("other", stopped, .cancelled, .dismissed)
        precondition(waiters.isEmpty && tickTask == nil && timer.isCancelled)
        await timer.value
        precondition(rounds == 500 && finishes.count == rounds + 8 && finishes.values.allSatisfy { $0 == 1 })
        print("UserAskCenter races=\(rounds) finishes=\(finishes.count)")
    }
}

@main @MainActor struct Run {
    static func main() async {
        await UserAskCenter.shared.exercise()
        let vm = LegacyHost()
        final class ReplyBox: @unchecked Sendable {
            var values: [String?] = []
        }
        for id in ["cancel", "submit"] {
            let replies = ReplyBox()
            let card = LegacyHost.ActiveQuestionCard(toolUseId: id, questions: [],
                                                      timeoutAt: Date(), resume: { replies.values.append($0) })
            vm.activeQuestionCard = card
            card.timeoutTask = Task {
                do { try await Task.sleep(nanoseconds: 60_000_000_000) }
                catch { return }
            }
            guard let published = vm.activeQuestionCard, let timer = published.timeoutTask else {
                preconditionFailure("missing legacy timer")
            }
            precondition(published === card && !timer.isCancelled)
            if id == "submit" { vm.submitQuestionAnswers(["answer": "ok"]) }
            vm.cancelQuestionCard()
            vm.submitQuestionAnswers(["answer": "duplicate"])
            precondition(vm.activeQuestionCard == nil && replies.values.count == 1)
            if id == "cancel" {
                precondition(replies.values[0] == nil)
            } else {
                let data = Data((replies.values[0] ?? "").utf8)
                let reply = try? JSONDecoder().decode([String: String].self, from: data)
                precondition(reply == ["answer": "ok"])
            }
            precondition(card.timeoutTask?.isCancelled == true && timer.isCancelled)
            await timer.value
        }
        precondition(QuestionAlertCenter.shared.ended == ["cancel", "submit"])
        print("ask-user-state-ok")
    }
}
'''


def question_source():
    """Build the same unit before the swiftc check on every host, including iSH."""
    chat = ROOT / 'src/ios/Agent/Chat'

    def read(filename):
        return (chat / (filename + '.swift')).read_bytes().decode('utf-8')

    tools = read('AIChatViewModel+ConcurrentTools')
    handler = read('AIChatViewModel+UserAsk')
    center = read('UserAskCenter')
    vm = read('AIChatViewModel')
    core, settings = read('UserAskCore'), read('UserAskSettings')
    _require_ordered(_region(tools, 'case "ask_user", "user_ask":', 'case "shell_execute":'),
                     'await executeUserAsk(', 'toolOutput = askResult.output', 'toolSuccess = askResult.success')
    _require_ordered(_region(handler, 'func executeUserAsk(', 'private func applyUserAskBlock('),
                     'UserAskCenter.shared.begin(record)', 'await UserAskCenter.shared.wait(requestId: ask.requestId)',
                     'UserAskCenter.shared.markDelivered(toolUseIds: [toolUseId])')
    _require_ordered(core, '// BEGIN UserAskCore', 'struct PendingAsk:', 'mutating func resolveAnswered(',
                     'mutating func resolveTimedOut()', 'mutating func resolveDismissed(',
                     'struct UserAskRecord:', 'enum UserAskTextAsk {', '// END UserAskCore')
    # Only the pure model/state machine before `UserAskTextAsk` is needed here;
    # keeping `UserAskTextAsk`'s static `NSRegularExpression` out lets the unit
    # stay clean under Swift 6 strict concurrency while leaving official
    # `UserAskCore.swift` byte-identical (covered by `verify-userask.sh` too).
    core_slice = _region(core, '// BEGIN UserAskCore', 'enum UserAskTextAsk {')
    _require_ordered(settings, '// BEGIN UserAskSettings', 'struct UserAskSettings:', '// END UserAskSettings')
    settings_slice = _region(settings, '// BEGIN UserAskSettings', '// END UserAskSettings')

    # Only the host declaration is adapted. Keep the complete live method bodies,
    # including the actor-isolated waiter table, task cancellation and shared tick.
    head = _region(center, '@MainActor\nprotocol UserAskSessionDelivering:', '    private init() {')
    for old, new in (
        ('@MainActor\nfinal class UserAskCenter: ObservableObject {', '@MainActor\nfinal class UserAskCenter {'),
        ('@Published private(set) var asks:', 'private(set) var asks:'),
        ('private let store = UserAskRecordStore()', 'private let store = MemoryRecords()'),
        ('private var observers: [NSObjectProtocol] = []', 'private var observers: [AnyObject] = []'),
    ):
        if head.count(old) != 1:
            raise AssertionError(f'Unexpected question host declaration: {old}')
        head = head.replace(old, new, 1)
    methods = _region(center, '    func ask(forToolUseId ', '    private func restorePendingFromStore()')
    wait = _region(methods, '    func wait(requestId:', '    func updateAnswer(')
    finish = _region(methods, '    private func finish(', '    func markDeferredConsumed(')
    _require_ordered(wait, 'ask.state.isTerminal', 'return json', 'withTaskCancellationHandler',
                     'withCheckedContinuation', 'ask.state.isTerminal', 'c.resume(returning: json)',
                     'waiters[requestId] = c', 'if Task.isCancelled {', 'reason: .stopped)',
                     'onCancel:', 'reason: .stopped)')
    _require_ordered(finish, 'removeNotification(requestId:', 'waiters.removeValue(forKey: requestId)',
                     'c.resume(returning: json)', 'if !asks.values.contains(where: { $0.state == .pending })',
                     'tickTask?.cancel()', 'tickTask = nil')
    if wait.count('c.resume(') != 1:
        raise AssertionError('Expected exactly one early waiter resumption in wait')
    if finish.count('c.resume(') != 1:
        raise AssertionError('Expected exactly one waiter resumption in finish')
    _require_ordered(methods, 'func begin(', 'startTicking()', 'func wait(', 'func confirm(',
                     'func dismiss(', 'func dismissAllPendingForStop(', 'private func resolveAnswered(',
                     'private func resolveTimedOut(', 'private func finish(', 'func markDelivered(',
                     'private func startTicking()', 'private func tick()', 'private func mutate(', 'private func persist(')
    safe = _region(center, 'private extension Array {', '    subscript(safe index: Int)')
    safe = center[center.index(safe):]
    legacy = _region(vm, '    final class ActiveQuestionCard {', '    // MARK: - Prompt Queue')
    _require_ordered(legacy, 'var timeoutTask: Task<Void, Never>?', 'func submitQuestionAnswers(',
                     'card.timeoutTask?.cancel()', 'card.resume(json)', 'func cancelQuestionCard()',
                     'card.timeoutTask?.cancel()', 'card.resume(nil)')
    return '\n'.join(('import Foundation', core_slice, settings_slice, SUPPORT, head, HOST, methods, '}', safe,
                      LEGACY_HOST, legacy, '}', BEHAVIOR))


class FeatureCompileTests(unittest.TestCase):
    def compiler(self):
        compiler = shutil.which('swiftc')
        if not compiler:
            if os.environ.get('V64R_REQUIRE_SWIFT') == '1':
                self.fail('swiftc required; actual Swift validation did not run')
            self.skipTest('swiftc unavailable; actual Swift validation NOT run')
        return compiler

    def test_sidebar_icon_menu_regressions(self):
        # This is an existing CI entry point. Only runs offline checks; actual
        # Swift/iOS checks fail closed on the build host, skip honestly on iSH.
        import sys
        result = subprocess.run(
            [sys.executable, str(ROOT / 'scripts/test_sidebar_icon_menu_160651.py')],
            capture_output=True, text=True, timeout=360,
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        print(result.stdout + result.stderr)

    def test_session_folders_cli_regressions(self):
        import sys
        env = dict(os.environ)
        if shutil.which('swiftc'):
            env['SESSION_FOLDERS_REQUIRE_SWIFT'] = '1'
        result = subprocess.run(
            [sys.executable, str(ROOT / 'scripts/test_session_folders_cli_160651.py')],
            env=env, capture_output=True, text=True, timeout=450,
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        print(result.stdout + result.stderr)

    def test_all_changed_swift_parses(self):
        changed = subprocess.check_output(
            ['git', 'diff', '--name-only', BASE, '--', 'src/ios'],
            cwd=ROOT, text=True).splitlines()
        paths = [p for p in changed if p.endswith('.swift') and (ROOT / p).is_file()]
        self.assertTrue(paths, 'No changed Swift files found')
        compiler = self.compiler()
        for path in paths:
            with self.subTest(path=path):
                result = subprocess.run([compiler, '-frontend', '-parse', path],
                                        cwd=ROOT, capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stderr)

    def test_actual_question_state_compiles_and_resumes_once(self):
        unit = question_source()
        compiler = self.compiler()
        with tempfile.TemporaryDirectory(prefix='minis-feature-compile-') as tmp:
            source = Path(tmp) / 'QuestionState.swift'
            source.write_text(unit, encoding='utf-8')
            for version in ('5', '6'):
                binary = Path(tmp) / f'question-state-swift{version}'
                result = subprocess.run([compiler, '-swift-version', version, '-parse-as-library',
                                         str(source), '-o', str(binary)], capture_output=True, text=True, timeout=180)
                self.assertEqual(result.returncode, 0, f'Swift {version} compile failed:\n' + result.stderr)
                result = subprocess.run([str(binary)], capture_output=True, text=True, timeout=60)
                self.assertEqual(result.returncode, 0, f'Swift {version} run failed:\n' + result.stdout + result.stderr)
                self.assertIn('UserAskCenter races=500 finishes=508', result.stdout)
                self.assertIn('ask-user-state-ok', result.stdout)

    def test_subscription_billing_regressions(self):
        import sys
        result = subprocess.run(
            [sys.executable, str(ROOT / 'scripts/test_subscription_billing_20261113.py')],
            cwd=ROOT, env=dict(os.environ), capture_output=True, text=True, timeout=300,
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        print(result.stdout + result.stderr)

    def test_trae_callback_contract(self):
        """The Trae sign-in callback parser and its one-shot state, compiled
        from the real source region: only a callback carrying THIS login's
        trace id, on the bound loopback port, may end a sign-in."""
        source = (ROOT / 'src/ios/Providers/Subscription/TraeOAuth.swift').read_text()
        begin = '// BEGIN SUBSCRIPTION_CALLBACK_PURE'
        end = '// END SUBSCRIPTION_CALLBACK_PURE'
        self.assertEqual(source.count(begin), 1)
        self.assertEqual(source.count(end), 1)
        region = source[source.index(begin):source.index(end) + len(end)]
        harness = (ROOT / 'scripts/fixtures/trae_callback_harness.swift').read_text()
        compiler = self.compiler()
        with tempfile.TemporaryDirectory(prefix='trae-callback-') as tmp:
            path = Path(tmp) / 'TraeCallback.swift'
            binary = Path(tmp) / 'trae-callback'
            path.write_text('import Foundation\n\n' + region + '\n\n' + harness)
            result = subprocess.run([compiler, '-swift-version', '5', str(path), '-o', str(binary)],
                                    capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            result = subprocess.run([str(binary)], capture_output=True, text=True, timeout=60)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn('trae-callback-ok', result.stdout)


if __name__ == '__main__':
    unittest.main(verbosity=2)
