#!/usr/bin/env python3
"""Offline source contracts + byte-exact production-extracted Swift 5/6 harness.
No production imports, credentials, transport, device commands or old tests run.
Local: python3 -B scripts/test_multikey_scope_20261207.py
Native required: V64R_REQUIRE_SWIFT=1 python3 -B scripts/test_multikey_scope_20261207.py
Emit to stdout (no new repository file): --emit-harness
Only access-control removal is permitted on extracted manager declarations,
except mechanically renaming the async snapshot helper. Its body is unchanged;
a thin wrapper waits at a synthetic return gate AFTER the real helper returns.
Foundation UserDefaults is shadowed by a unique-suite IO adapter, not rewritten.
"""
import argparse
import ast
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
P = ROOT / 'src/ios/Providers'
FIX = ROOT / 'scripts/fixtures'
CHAT = (P / 'ProviderChatAPI.swift').read_text()
TURN = (P / 'ProviderTurnCompaction.swift').read_text()
MULTI = (P / 'ProviderMultiKeys.swift').read_text()
AGENT = (P / 'OpenAI/OpenAIAgentProvider.swift').read_text()
OPENAI = (P / 'OpenAI/OpenAIProvider.swift').read_text()
INSTANCE = (P / 'ProviderInstance.swift').read_text()
CAPACITY = (P / 'ProviderCapacityRecovery.swift').read_text()
TURN_REVISION_GUARD = r'''            guard manager.isCurrentCredentialSnapshot(credentials, for: instance.id) else {
                AppLogger(category: "CapacityRecovery").info("scope_veto=credential_revision scope_hash=\(scopedSeed)")
                return false
            }'''
MANAGER_MARKERS = (
    'private struct MainState:', 'private func fingerprint(',
    'private func mainState(', 'private func unlockedKeys(',
    'private func reserveCursor(', 'func lease(for ', 'func leaseAsync(for ',
    'private func currentCredentialKeys(', 'struct CredentialSnapshot:',
    'private func credentialMembers(', 'private func credentialRevision(',
    'func primaryKeyEpoch(', 'func invalidatePrimaryKey(',
    'func notePrimarySync(', 'private func refreshPrimaryStamp(',
    'func isCurrentCredentialSnapshot(', 'private func currentCredentialSnapshot(',
    'func currentCredentialSnapshotAsync(', 'func keysReady(',
    'func save(', 'func setEnabled(', 'func setStrategy(', 'private func mutateKeys(',
    'func add(', 'func remove(', 'func update(',
)
TOP_MARKERS = ('struct ProviderKeyLease:', 'struct ProviderAPIKey:', 'enum MultiKeyStrategy:')
OPTIONS = None


def declaration(text, marker):
    # Same declaration-boundary extraction as test_provider_consumption_20261117:
    # a method/member's closing brace is indented four spaces, not a nested one.
    start = text.index(marker)
    return text[start:text.index('\n    }', start) + 6]


def top(text, marker):
    start = text.index(marker)
    return text[start:text.index('\n}', start) + 2]


def public(text):
    return re.sub(r'\b(?:fileprivate|private)\s+', '', text)


ASYNC_NAME = 'currentCredentialSnapshotAsync'
PRODUCTION_ASYNC_NAME = 'productionCurrentCredentialSnapshotAsync'


def production_fragments():
    fragments = [public(declaration(MULTI, m)) for m in MANAGER_MARKERS]
    index = MANAGER_MARKERS.index('func currentCredentialSnapshotAsync(')
    fragments[index] = fragments[index].replace('func ' + ASYNC_NAME + '(',
                                               'func ' + PRODUCTION_ASYNC_NAME + '(', 1)
    return fragments


def stage_guards():
    pattern = r'(?m)^ +try Task\.checkCancellation\(\)\n +guard await context\.validate\(\) else[^\n]+'
    guards = re.findall(pattern, AGENT)
    request = [g for g in guards if 'ProviderChatAPIError.requestScopeChanged' in g]
    turn = [g for g in guards if 'confirmedServerRejection: false).stopped(.scopeChanged)' in g]
    assert len(request) == len(turn) == 2, 'four actual adjacent cancellation/validation gates required'
    return request, turn


def task_format_boundary():
    # This suite does not drive a full agent task. Supply only its TaskLocal
    # carrier, with the exact production working-format methods (no rewrite).
    return ('\nfinal class ProviderTurnRun: @unchecked Sendable {\n'
            '    @TaskLocal static var current: ProviderTurnRun?\n'
            '    private let lock = NSLock()\n'
            '    private var workingChatFormats: [String: String] = [:]\n'
            + declaration(TURN, 'struct SummaryRoute: Sendable {') + '\n'
            + declaration(TURN, 'func workingChatFormat(') + '\n'
            + declaration(TURN, 'func acceptWorkingChatFormat(') + '\n}\n')


def fixture_support():
    support = (FIX / 'multikey_scope_support_20261207.swift').read_text()
    # Keep the synthetic transport/config carriers, but use production identity:
    # an empty raw key has no scope; whitespace still needs membership rejection.
    marker = 'var credentialResourceIdentity: String? {'
    assert support.count(marker) == OPENAI.count(marker) == 1
    support = support.replace(declaration(support, marker), declaration(OPENAI, marker), 1)
    for source, field, anchor in (
            (OPENAI, '    var codexAccountId: String?', '    let authMode: Auth'),
            (OPENAI, '    var responsesCompatibilityMode: String?', '    var forceResponsesAPI = false'),
            (INSTANCE, '    var responsesCompatibilityMode: String?', '    var azureMode = false')):
        assert source.splitlines().count(field) == support.splitlines().count(anchor) == 1, field
        support = support.replace(anchor + '\n', anchor + '\n' + field + '\n', 1)
    assert support.count('// PRODUCTION MEMBERS') == 1
    # Keep the complete production catalog; isolate just the disk cache and
    # substitute a reserved .invalid host for the unused nil-base fallback.
    directory = top((P / 'OpenAI/OpenAIModelsAPI.swift').read_text(), 'enum ChatEndpointCatalog {')
    fallback = 'let address = base ?? "https://api.openai.com"'
    assert directory.count(fallback) == 1
    support += '\n' + directory.replace(fallback, 'let address = base ?? "https://offline.invalid"', 1) + '''
enum OpenAIModelsCache { static func readHints(_ id: String) -> (date: Date, values: [String:String])? { nil } }
extension ProviderInstance {
''' + declaration(INSTANCE, 'var supportsCustomUserAgent: Bool {') + '''
}
'''
    return support.replace('// PRODUCTION MEMBERS', '\n\n'.join(production_fragments()))


def fixture_cases():
    cases = (FIX / 'multikey_scope_cases_20261207.swift').read_text()
    # 428 rejects blank keys BEFORE installing a chat context. Keep the old
    # unknown-key pair intact and check both blank cases at the earlier gate.
    pair = '            await pair(configured(raw, trimmed, te), expected: false, label: "empty or unknown", id: trimmed.id)'
    assert cases.count(pair) == 1
    return cases.replace(pair, '''            if raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let state = manager.state(trimmed.id)
                let blank = OpenAIProvider(key: raw, instance: trimmed)
                let returned = ProviderChatAPI.configure(blank, instance: trimmed, entry: te)
                check(returned === blank, "blank preserves provider")
                check(blank.chatAPIContext == nil, "blank rejected before chat configure")
                if raw.isEmpty {
                    check(blank.turnCompactionContext == nil, "empty identity has no turn scope")
                } else {
                    check(blank.turnCompactionContext != nil, "whitespace still validates turn membership")
                    check(await blank.turnCompactionContext!.validate() == false, "whitespace rejected by turn")
                }
                check(manager.state(trimmed.id) == state, "blank validation does not select/count/advance")
                continue
            }
''' + pair, 1)


def harness():
    # Only the logging sink is fake; parsing and veto decisions are real.
    support = (fixture_support() + '\nimport CoreFoundation\n'
               + top(CAPACITY, 'enum ProviderCapacityNumbers {')
               + '\nstruct AppLogger { init(category: String) {} ; func info(_ message: String) {} }\n')
    # Full production chat file, including both configure and status, no empty
    # configure fixture. Compaction keeps its real configure/closure intact;
    # only its context carrier is synthetic (history/recovery are out of scope).
    return ('// Generated from CURRENT production, never a Python business model.\n'
            + '\n'.join(top(MULTI, m) for m in TOP_MARKERS) + '\n' + support
            + task_format_boundary()
            + '\n// BEGIN EXACT ProviderChatAPI.swift\n' + CHAT
            + '\n// END EXACT ProviderChatAPI.swift\n@MainActor\n'
            + top(TURN, 'enum ProviderTurnCompaction {')
            + '\n' + top(TURN, 'struct ProviderTurnLimitRejection:')
            + '\n' + '\n'.join(
                f'@MainActor func scope{kind}Gate{i}(_ context: {carrier}) async throws {{\n{guard}\n}}'
                for kind, carrier, guards in [('Request', 'ProviderChatAPIContext', stage_guards()[0]),
                                              ('Turn', 'ProviderTurnContext', stage_guards()[1])]
                for i, guard in enumerate(guards))
            + '\n' + fixture_cases()
            + '\n' + (FIX / 'multikey_membership_cases_20261207.swift').read_text())


FAILURE_PREFIX = 'MULTIKEY_SCOPE_FAILURE:'


def failure_labels(output):
    # A fatalError/backtrace substring is not an exact assertion identity.
    # The fixture writes one complete line before aborting; reject other labels
    # and repeated labels instead of accepting a matching prefix.
    return [line[len(FAILURE_PREFIX):] for line in output.splitlines()
            if line.startswith(FAILURE_PREFIX)]


def behavioral_mutants():
    # The first six retain the previous suite's exact behavioral intent and
    # assertion labels. None may be counted as rejected unless it COMPILES.
    mutants = [
        ('main omitted', 'if !main.isEmpty { result.insert(main) }',
         '// regression: omit main credential', 'scope regression: main strategy-roundRobin chat'),
        ('disabled ring accepted', 'for entry in ring where entry.isEnabled && entry.status != .disabled {',
         'for entry in ring {', 'scope regression: disabled chat'),
        ('late chat entry edit ignored', 'credentials.keys.contains(credentialKey) && matches()\n',
         'credentials.keys.contains(credentialKey)\n', 'scope regression: entry-during-await chat'),
        ('stale primary epoch ignored', '&& manager.primaryKeyEpoch(for: instance.id) == primaryEpoch\n',
         '// regression: ignore revision\n', 'scope regression: primary-aba-before-read chat'),
        ('late turn entry edit ignored', '            return matches() && !Task.isCancelled',
         '            return !Task.isCancelled', 'scope regression: entry-during-await turn'),
        ('trim fingerprint lost', 'credentialFingerprint:fingerprint(credentialKey)',
         'credentialFingerprint:fingerprint(key)', 'scope regression: trim fingerprint'),
    ]
    for label, marker, reason in (
        ('save revision removed', 'func save(', 'membership-return-save-empty-chat'),
        ('mutate revision removed', 'private func mutateKeys(', 'membership-return-remove-chat'),
        ('switch revision removed', 'func setEnabled(', 'membership-return-switch-off-chat'),
    ):
        old = public(declaration(MULTI, marker))
        assignment = 'credentialRevisions[instanceId] = UUID()'
        assert old.count(assignment) == 1, label
        mutants.append((label, old, old.replace(assignment, '// regression: omit credential revision'),
                        'scope regression: ' + reason))
    mutants.extend([
        ('chat postawait revision ignored', '                && manager.isCurrentCredentialSnapshot(credentials, for:instance.id)',
         '                // regression: omit chat final revision check',
         'scope regression: membership-return-save-empty-chat'),
        ('turn postawait revision ignored', TURN_REVISION_GUARD,
         '            // regression: omit turn final revision check',
         'scope regression: membership-return-save-empty-turn'),
        ('status postawait revision ignored', '        guard manager.isCurrentCredentialSnapshot(snapshot, for:instance.id) else{return "自动"}',
         '        // regression: omit status final revision check',
         'scope regression: membership-return-save-empty-status'),
    ])
    return mutants


class SourceContracts(unittest.TestCase):
    def test_exact_production_not_empty_configure(self):
        text = harness()
        self.assertIn(CHAT, text)
        self.assertEqual(text.count(top(CAPACITY, 'enum ProviderCapacityNumbers {')), 1)
        self.assertIn('import CoreFoundation', text)
        self.assertEqual(text.count(declaration(OPENAI, 'var credentialResourceIdentity: String? {')), 1)
        self.assertEqual(text.count('    var responsesCompatibilityMode: String?\n'), 2)
        self.assertIn('blank.chatAPIContext == nil', text)
        self.assertIn('await blank.turnCompactionContext!.validate() == false', text)
        self.assertIn('@MainActor\n' + top(TURN, 'enum ProviderTurnCompaction {'), text)
        for marker, fragment in zip(MANAGER_MARKERS, production_fragments()):
            extracted_marker = public(marker)
            if marker == 'func currentCredentialSnapshotAsync(':
                extracted_marker = extracted_marker.replace(ASYNC_NAME, PRODUCTION_ASYNC_NAME)
            extracted = declaration(text, extracted_marker)
            self.assertEqual(extracted, fragment, marker)
            restored = extracted.replace('func ' + PRODUCTION_ASYNC_NAME + '(',
                                         'func ' + ASYNC_NAME + '(', 1)
            self.assertEqual(restored.encode(), public(declaration(MULTI, marker)).encode(), marker)
            if marker == 'func currentCredentialSnapshotAsync(':
                self.assertEqual(restored.encode(), declaration(MULTI, marker).encode())
        for marker in TOP_MARKERS:
            self.assertIn(top(MULTI, marker), text)
        for name in ('enum ProviderChatAPI {', 'enum ProviderTurnCompaction {',
                     'final class ProviderMultiKeyManager:'):
            self.assertEqual(text.count(name), 1, name)
        self.assertEqual(text.count('func currentCredentialSnapshotAsync(for instanceId:'), 1)
        self.assertEqual(text.count('func productionCurrentCredentialSnapshotAsync(for instanceId:'), 1)
        self.assertNotIn('currentCredentialKeysAsync', text)
        wrapper = declaration(text, 'func currentCredentialSnapshotAsync(')
        self.assertIn('let snapshot = await productionCurrentCredentialSnapshotAsync(for: instanceId)', wrapper)
        self.assertIn('await gate.hold(producedSnapshot: snapshot != nil)', wrapper)
        self.assertLess(wrapper.index('await productionCurrentCredentialSnapshotAsync'), wrapper.index('await gate.hold'))
        self.assertNotIn('isCurrentCredentialSnapshot', wrapper)
        self.assertNotIn('Task.isCancelled', wrapper)

    def test_identity_is_main_plus_enabled_ring_not_selection(self):
        sync = declaration(MULTI, 'private func currentCredentialKeys(')
        self.assertIn('ProviderKeychainHelper.loadAPIKey(instanceId: instanceId)', sync)
        self.assertIn('if !main.isEmpty { result.insert(main) }', sync)
        self.assertLess(sync.index('guard storedEnabled(for: instanceId)'), sync.index('keys(for: instanceId)'))
        self.assertIn('entry.isEnabled && entry.status != .disabled', sync)
        self.assertIn('entry.key.trimmingCharacters(in: .whitespacesAndNewlines)', sync)
        self.assertIn('if !key.isEmpty { result.insert(key) }', sync)
        self.assertEqual(sync.count('.trimmingCharacters(in: .whitespacesAndNewlines)'), 2)
        for token in ('lease(', 'reserveCursor(', 'mainState(', 'isSelectable(', 'recordSuccess(', 'recordFailure('):
            self.assertNotIn(token, sync)
        async_body = declaration(MULTI, 'func currentCredentialSnapshotAsync(')
        self.assertEqual(async_body.count('guard !Task.isCancelled'), 2)
        self.assertEqual(async_body.count('return nil'), 2)
        self.assertLess(async_body.index('guard !Task.isCancelled'), async_body.index('Task.detached'))
        self.assertGreater(async_body.rindex('guard !Task.isCancelled'), async_body.index('}.value'))
        self.assertIn('self.currentCredentialSnapshot(for: instanceId)', async_body)
        snapshot = declaration(MULTI, 'private func currentCredentialSnapshot(')
        self.assertLess(snapshot.index('credentialRevision(for:'), snapshot.index('currentCredentialKeys(for:'))
        self.assertGreater(snapshot.index('isCurrentCredentialSnapshot('), snapshot.index('currentCredentialKeys(for:'))
        self.assertIn('return isCurrentCredentialSnapshot(snapshot, for: instanceId) ? snapshot : nil', snapshot)

    def test_real_consumers_use_one_identity_and_guard_suspension(self):
        chat = declaration(CHAT, 'static func configure(')
        turn = top(TURN, 'enum ProviderTurnCompaction {')
        status = declaration(CHAT, 'static func status(')
        for body in (chat, turn, status):
            self.assertEqual(body.count('currentCredentialSnapshotAsync(for:'), 1)
            self.assertEqual(body.count('manager.isCurrentCredentialSnapshot('), 1)
            self.assertGreater(body.index('manager.isCurrentCredentialSnapshot('),
                               body.index('await manager.currentCredentialSnapshotAsync('))
            self.assertNotIn('await ', body[body.index('manager.isCurrentCredentialSnapshot('):])
            for old in ('isActiveAsync(', 'keysAsync(', 'primaryKeyAsync(', 'leaseAsync('):
                self.assertNotIn(old, body)
        for body in (chat, turn):
            self.assertIn('credentials.keys.contains(credentialKey)', body)
        self.assertIn('Set(snapshot.keys.map{fingerprint($0)})', status)
        self.assertIn('credentialFingerprint:fingerprint(credentialKey)', chat)
        self.assertIn('let credentialKey = key.trimmingCharacters(in: .whitespacesAndNewlines)', chat)
        self.assertGreaterEqual(chat.count('matches()'), 2)
        self.assertIn('let primaryEpoch = ProviderMultiKeyManager.shared.primaryKeyEpoch(for: instance.id)', chat)
        self.assertIn('manager.primaryKeyEpoch(for: instance.id) == primaryEpoch', chat)
        self.assertNotIn('shared.authRevision', chat)
        self.assertIn('!entry.hasSameRequestConfiguration(as: ProviderConfigStore.shared.entry(for: entry.id))', chat)
        self.assertIn('confirm: matches', turn)
        self.assertGreaterEqual(turn.count('matches()'), 2)
        self.assertIn('let primaryEpoch = ProviderMultiKeyManager.shared.primaryKeyEpoch(for: instance.id)', turn)
        self.assertIn('if ProviderMultiKeyManager.shared.primaryKeyEpoch(for: instance.id) != primaryEpoch { return "primary_key_changed" }', turn)
        self.assertNotIn('shared.authRevision', turn)
        self.assertIn('if let entry, !entry.hasSameRequestConfiguration(as: ProviderConfigStore.shared.entry(for: entry.id)) { return "entry_configuration" }', turn)
        self.assertIn('guard let reason = scopeVeto() else { return true }', turn)
        self.assertIn('scope_hash=\\(scopedSeed)")\n            return false\n        }', turn)
        sequence = ['guard !Task.isCancelled, matches() else { return false }',
                    'await manager.currentCredentialSnapshotAsync(for: instance.id)',
                    'guard !credentialKey.isEmpty, credentials.keys.contains(credentialKey) else {',
                    TURN_REVISION_GUARD, 'return matches() && !Task.isCancelled']
        positions = [turn.index(part) for part in sequence]
        self.assertEqual(positions, sorted(positions))
        self.assertIn('ProviderConfigStore.shared.instance(for:instance.id)==instance', status)
        self.assertIn('ProviderConfigStore.shared.authRevision == revision', status)
        self.assertGreaterEqual(status.count('!Task.isCancelled'), 2)

    def test_synthetic_io_only_and_native_matrix_present(self):
        text = harness()
        self.assertIn('Foundation.UserDefaults(suiteName:', text)
        self.assertIn('final class ProviderKeychainHelper:', text)
        self.assertNotIn('import Security', text)
        for token in ('URLSession', 'SecItemCopyMatching', 'SecItemAdd', 'Process()', 'https://api.openai'):
            self.assertNotIn(token, text)
        catalog = (ROOT / 'src/ios/Providers/OpenAI/OpenAIModelsAPI.swift').read_text()
        self.assertIn('OpenAIModelsCache.readHints(id)', catalog)
        self.assertIn('static func hint(model:', catalog)
        user_agent = 'var supportsCustomUserAgent: Bool {'
        self.assertEqual(text.count(user_agent), 1)
        self.assertEqual(text.count(declaration(INSTANCE, user_agent)), 1)
        generated = top(text, 'enum ChatEndpointCatalog {')
        self.assertEqual(generated.count('"https://offline.invalid"'), 1)
        self.assertEqual(generated.replace('"https://offline.invalid"', '"https://api.openai.com"'),
                         top(catalog, 'enum ChatEndpointCatalog {'))
        self.assertIn('check(await provider.turnCompactionContext!.validate(), "fixed compaction accepts main")', text)
        self.assertIn('"fixed retains real compaction configure"', text)
        self.assertIn('for strategy in MultiKeyStrategy.allCases', text)
        for label in ('disabled-main-fallback', 'empty-ring', 'switch-off', 'trim-dedup',
                      'replaced', 'deleted', 'disabled', 'cooldown', 'status-main',
                      'status-mixed', 'entry-during-await', 'revision-during-await',
                      'cancel-during-await', 'manual fixed route context', 'manual fixed context validates', 'legacy remains fixed', 'save-does-not-upgrade-reply'):
            self.assertIn('"' + label + '"', text)


    def test_membership_tokens_are_locked_real_crud_not_a_model(self):
        self.assertIn('private var credentialRevisions: [String: UUID] = [:]', MULTI)
        members = declaration(MULTI, 'private func credentialMembers(')
        for token in ('$0.isEnabled && $0.status != .disabled',
                      '$0.key.trimmingCharacters(in: .whitespacesAndNewlines)', '!$0.isEmpty'):
            self.assertIn(token, members)
        for token in ('name', 'successCount', 'failureCount', 'unavailableUntil', 'updatedAt'):
            self.assertNotIn(token, members)
        for marker in ('private func credentialRevision(', 'func isCurrentCredentialSnapshot('):
            body = declaration(MULTI, marker)
            self.assertLess(body.index('lock.lock()'), body.index('credentialRevisions['))
            self.assertIn('defer { lock.unlock() }', body)
        check = declaration(MULTI, 'func isCurrentCredentialSnapshot(')
        self.assertIn('snapshot.instanceId == instanceId', check)
        self.assertIn('credentialRevisions[instanceId] == snapshot.revision', check)
        for marker in ('func save(', 'private func mutateKeys(', 'func setEnabled('):
            body = declaration(MULTI, marker)
            self.assertEqual(body.count('credentialRevisions[instanceId] = UUID()'), 1)
            self.assertLess(body.index('lock.lock()'), body.index('credentialRevisions['))
            self.assertLess(body.index('credentialRevisions['), body.index('bump('))
            self.assertLess(body.index('bump('), body.rindex('lock.unlock()'))
        self.assertIn('?? true', declaration(MULTI, 'func save('))
        self.assertIn('enabledSnapshots[instanceId] != on', declaration(MULTI, 'func setEnabled('))
        fixture = (FIX / 'multikey_membership_cases_20261207.swift').read_text()
        for token in ('returnMembershipRaces()', 'readMembershipRaces()', 'snapshotVersionSemantics()',
                      'seedMixedHistory(', 'producedSnapshot', 'return gate helper completed',
                      'membership-return-', 'membership-read-', 'nonmembership-return-',
                      'cancel-return-', 'unknown save revokes', 'unknown switch write revokes'):
            self.assertIn(token, fixture)
        self.assertIn('await membershipRevisionRegressions()', harness())

    def test_behavioral_mutant_targets_and_compile_gate_are_strict(self):
        text = harness()
        matrix = behavioral_mutants()
        self.assertEqual(len(matrix), 12, 'six original plus six membership/postawait mutants')
        for label, old, new, reason in matrix:
            with self.subTest(mutation=label):
                self.assertEqual(text.count(old), 1, label)
                self.assertNotEqual(old, new)
                self.assertTrue(reason.startswith('scope regression: '))
        tree = ast.parse(Path(__file__).read_text())
        native = next(n for n in tree.body if isinstance(n, ast.ClassDef) and n.name == 'NativeBehavior')
        execute = next(n for n in native.body if isinstance(n, ast.FunctionDef) and n.name == 'execute')
        runs = [n for n in ast.walk(execute) if isinstance(n, ast.Call)
                and isinstance(n.func, ast.Attribute) and n.func.attr == 'run']
        self.assertEqual(len(runs), 2)
        for run in runs:
            self.assertEqual([ast.literal_eval(k.value) for k in run.keywords if k.arg == 'timeout'], [120])
        self.assertIn("self.assertEqual(built.returncode, 0, 'A compile failure is NOT behavioral rejection:",
                      Path(__file__).read_text())
        label_checks = [n for n in ast.walk(execute) if isinstance(n, ast.Call)
                        and isinstance(n.func, ast.Attribute) and n.func.attr == 'assertEqual'
                        and n.args and isinstance(n.args[0], ast.Call)
                        and isinstance(n.args[0].func, ast.Name) and n.args[0].func.id == 'failure_labels']
        self.assertEqual(len(label_checks), 1, 'native runner needs one exact failure-label equality')
        self.assertEqual(ast.dump(label_checks[0].args[1]), ast.dump(ast.parse('[reason]', mode='eval').body))
        reason = 'scope regression: membership-return-save-empty-chat'
        self.assertEqual(failure_labels(FAILURE_PREFIX + reason + '\n'), [reason])
        for output in (reason, 'Fatal error: ' + reason,
                       FAILURE_PREFIX + reason + ' no lease/count/cursor mutation\n',
                       FAILURE_PREFIX + reason + '\n' + FAILURE_PREFIX + reason + '\n',
                       FAILURE_PREFIX + 'wrong reason\n'):
            self.assertNotEqual(failure_labels(output), [reason])
        cases = (FIX / 'multikey_scope_cases_20261207.swift').read_text()
        self.assertIn('FileHandle.standardError.write(Data(("MULTIKEY_SCOPE_FAILURE:scope regression: " + label + "\\n").utf8))', cases)

    def test_stage_errors_and_ci_are_not_silent_placeholders(self):
        for group in stage_guards():
            for guard in group:
                self.assertIn(guard, harness())
        self.assertEqual(AGENT.count('try? await context.record(format)'), 1)
        self.assertNotIn('guard await context.validate() else{throw ProviderChatAPIError.scopeChanged}', AGENT)
        required = 'V64R_REQUIRE_SWIFT=1 python3 scripts/test_multikey_scope_20261207.py'
        self.assertEqual((ROOT / '.github/workflows/openminis-app.yml').read_text().count(required), 1)
        self.assertEqual((ROOT / 'scripts/ci_select_tests.py').read_text().count(required), 1)
        tree = ast.parse(Path(__file__).read_text())
        native = [node for node in tree.body if isinstance(node, ast.ClassDef) and node.name == 'NativeBehavior']
        self.assertEqual(len(native), 1)
        methods = {node.name for node in native[0].body if isinstance(node, ast.FunctionDef)}
        self.assertEqual(methods, {'execute', 'test_real_production_swift_and_exact_behavioral_rejections'})
        self.assertIn('await fixedAndStages()', harness())
        self.assertTrue(harness().rstrip().endswith('}'))


class NativeBehavior(unittest.TestCase):
    def test_real_production_swift_and_exact_behavioral_rejections(self):
        compiler = shutil.which('swiftc')
        required = OPTIONS.require_native or os.getenv('V64R_REQUIRE_SWIFT') == '1' or sys.platform == 'darwin'
        if not compiler:
            if required:
                self.fail('required native rejected: swiftc missing; no production Swift behavior executed')
            self.skipTest('swiftc missing; production Swift behavior NOT executed')
        text = harness()
        mutants = behavioral_mutants()
        with tempfile.TemporaryDirectory(prefix='multikey-scope-production-') as tmp:
            folder = Path(tmp)
            for language in ('5', '6'):
                self.execute(compiler, text, folder, language, 'good')
            for index, (label, old, new, reason) in enumerate(mutants):
                with self.subTest(mutation=label):
                    self.assertEqual(text.count(old), 1, 'mutant must target exactly one production site')
                    self.execute(compiler, text.replace(old, new, 1), folder, '6', f'bad-{index}', reason)

    def execute(self, compiler, text, folder, language, name, reason=None):
        source = folder / (name + '-' + language + '.swift')
        binary = source.with_suffix('')
        source.write_text(text)
        from nbp_diagnostic_runner import native_phase
        variant = 'good-' + language if name == 'good' else name
        built = subprocess.run([compiler, '-swift-version', language, '-parse-as-library', str(source), '-o', str(binary)],
                               capture_output=True, text=True, timeout=120)
        native_phase('compile', variant, built.returncode, 'passed' if built.returncode == 0 else 'failed')
        self.assertEqual(built.returncode, 0, 'A compile failure is NOT behavioral rejection:\n' + built.stderr)
        print(f'NATIVE_BUILD swift={language} case={name} exit=0', flush=True)
        if built.stderr: print(built.stderr, flush=True)
        result = subprocess.run([str(binary)], capture_output=True, text=True, timeout=120)
        native_phase('execute', variant, result.returncode)
        if reason is None:
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn('multikey-scope-production-ok assertions=', result.stdout)
            print(result.stdout, end='', flush=True)
        else:
            self.assertNotEqual(result.returncode, 0, 'Unsafe mutant passed production fixture')
            self.assertEqual(failure_labels(result.stdout + '\n' + result.stderr), [reason],
                             'Wrong failure label: ' + result.stdout + result.stderr)
            print(f'NATIVE_REJECT swift={language} case={name} exit={result.returncode} reason={reason}', flush=True)
        native_phase('assert', variant, result.returncode, 'passed' if reason is None else 'expected-rejection')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--emit-harness', action='store_true', help='print generated Swift to stdout')
    parser.add_argument('--require-native', action='store_true', help='fail if native Swift cannot run')
    OPTIONS, rest = parser.parse_known_args()
    if OPTIONS.emit_harness:
        sys.stdout.write(harness())
    else:
        unittest.main(argv=[sys.argv[0]] + rest, verbosity=2)
