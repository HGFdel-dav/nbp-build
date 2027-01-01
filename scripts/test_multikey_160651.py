#!/usr/bin/env python3
"""[T-multikey] Contract tests for the per-provider key ring.

Design reference: Kelivo (Chevey339/kelivo, AGPL-3.0) —
lib/core/services/api_key_manager.dart and lib/core/models/api_keys.dart.
Only the design was read; every line here is Swift written for Minis.

These are source contracts. Selection behaviour, Keychain writes and the UI
need a device.
"""
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
MODEL = (ROOT / 'src/ios/Providers/ProviderMultiKeys.swift').read_text()
VIEW = (ROOT / 'src/ios/Views/Providers/MultiKeyManagerView.swift').read_text()
DETAIL = (ROOT / 'src/ios/Views/Providers/ProviderInstanceDetailView.swift').read_text()
FACTORY = (ROOT / 'src/ios/Agent/Chat/AIChatViewModel+ProviderFactory.swift').read_text()
PBX = (ROOT / 'src/ios/Minis.xcodeproj/project.pbxproj').read_text()


class Model(unittest.TestCase):
    def test_four_states(self):
        for s in ['case active', 'case disabled', 'case error']:
            self.assertIn(s, MODEL)

    def test_four_strategies(self):
        for s in ['case roundRobin', 'case priority', 'case random', 'case leastUsed']:
            self.assertIn(s, MODEL)

    def test_cooldown_makes_error_keys_come_back(self):
        self.assertIn('recoveryInterval', MODEL)
        # Request-scoped leases park a key with an absolute deadline; the old
        # updatedAt-only arithmetic would let a key fail on every request as
        # soon as the cooldown had elapsed once.
        self.assertIn('if let until = unavailableUntil, now < until', MODEL)
        self.assertIn('now >= (unavailableUntil ?? updatedAt.addingTimeInterval(recoveryInterval))', MODEL)

    def test_park_after_three_consecutive(self):
        self.assertIn('maxConsecutiveFailures = 3', MODEL)
        self.assertIn('k.consecutiveFailures >= Self.maxConsecutiveFailures', MODEL)
        self.assertIn('k.consecutiveFailures = 0', MODEL)

    def test_keys_are_local_only(self):
        # A key ring is a credential: it must not ride iCloud Keychain.
        self.assertIn('kSecAttrSynchronizable as String: false', MODEL)

    def test_mask_hides_the_secret(self):
        self.assertIn('var masked: String', MODEL)
        self.assertIn('String(repeating: "•"', MODEL)


class Selection(unittest.TestCase):
    def test_single_key_when_multi_key_is_off(self):
        # Multi-key off still uses the instance's main credential.
        self.assertIn('func effectiveKey(for instanceId: String) -> String?', MODEL)
        self.assertIn('lease(for: instanceId)?.key', MODEL)

    def test_every_key_parked_falls_back_to_main_once(self):
        # [T-multikey-last-resort] Two empty ring keys plus one funded main key
        # used to end in "no usable Key" until the cooldown. When the pool is
        # empty, main gets one last attempt; the caller's `excluding` set still
        # stops a same-request retry loop.
        idx = MODEL.index('func lease(for instanceId:')
        end = MODEL.index('func recordSuccess(lease:', idx)
        body = MODEL[idx:end]
        self.assertIn('guard !pool.isEmpty else {', body)
        self.assertIn('guard !main.isEmpty, !excluding.contains("main") else { return nil }', body)
        self.assertIn('return ProviderKeyLease(id: "main", key: main)', body)

    def test_switch_on_puts_all_keys_through_the_strategy(self):
        # [T-multikey-all-keys] 开关打开：主 Key + 轮询 Key 全部进池，按用户
        # 选的策略走；开关关闭或空环：只走主 Key，不轮询。
        idx = MODEL.index('func lease(for instanceId:')
        end = MODEL.index('switch strategy(for: instanceId)', idx)
        body = MODEL[idx:end]
        self.assertIn('if !main.isEmpty {', body)
        self.assertIn('pool.append((ProviderKeyLease(id: "main"', body)
        self.assertIn('guard storedEnabled(for: instanceId), !ring.isEmpty else {', body)
        self.assertIn('return main.isEmpty || excluding.contains("main") ? nil : ProviderKeyLease(id: "main", key: main)', body)
        self.assertIn('guard !main.isEmpty, !excluding.contains("main") else { return nil }', body)
        self.assertIn('return ProviderKeyLease(id: "main", key: main)', body)

    def test_round_robin_advances_a_cursor(self):
        self.assertIn('cursorPrefix', MODEL)
        self.assertIn('reserveCursor(for: instanceId, count: usable.count)', MODEL)
        self.assertIn('private func reserveCursor(', MODEL)

    def test_selection_never_mutates_counters(self):
        # Counters move only in recordSuccess / recordFailure.
        idx = MODEL.index('func nextKey(')
        end = MODEL.index('// MARK: - Outcome')
        body = MODEL[idx:end]
        self.assertNotIn('successCount +=', body)
        self.assertNotIn('failureCount +=', body)


class Wiring(unittest.TestCase):
    def test_provider_factory_uses_the_ring(self):
        self.assertEqual(FACTORY.count('effectiveKeyAsync(for: instance.id)'), 7)
        self.assertNotIn('ProviderMultiKeyManager.shared.effectiveKey(for: instance.id)', FACTORY)
        self.assertIn('primaryKeyAsync(for: instance.id)', FACTORY)
        self.assertNotIn('ProviderKeychainHelper.loadAPIKey(instanceId: instance.id)', FACTORY)

    def test_sync_and_backup_keep_the_primary_key(self):
        # Those paths migrate the SINGLE saved key; they must not be rerouted
        # through the ring, or an export would silently pick a rotation slot.
        for name in ['Agent/Backup/BackupSecrets.swift',
                     'Agent/Sync/CloudSyncEngine.swift']:
            src = (ROOT / 'src/ios' / name).read_text()
            self.assertIn('ProviderKeychainHelper.loadAPIKey', src)

    def test_detail_view_has_toggle_and_entry(self):
        self.assertIn('Toggle(isOn: Binding(', DETAIL)
        self.assertIn('MultiKeyManagerView(instance: instance)', DETAIL)
        self.assertIn('ProviderMultiKeyManager.shared.setEnabled(on, for: instance.id)', DETAIL)

    def test_registered_in_project(self):
        self.assertIn('ProviderMultiKeys.swift', PBX)
        self.assertIn('MultiKeyManagerView.swift', PBX)


class Ui(unittest.TestCase):
    def test_stats_and_strategy_present(self):
        for s in ['个 Key', '正常', '错误', '负载均衡策略']:
            self.assertIn(s, VIEW)

    def test_list_rows_keep_masked_credentials(self):
        row = VIEW.split('private func keyRow', 1)[1].split('private func displayNote', 1)[0]
        self.assertIn('k.masked', row)
        self.assertNotIn('Text(k.key)', row)

    def test_saved_note_is_the_visible_row_title(self):
        self.assertIn('Text(displayName(k))', VIEW)
        self.assertIn('displayNote(k) ?? k.masked', VIEW)
        self.assertIn('Text(k.masked)', VIEW)

    def test_name_and_mask_share_one_column(self):
        row = VIEW.split('private func keyRow', 1)[1].split('private func displayNote', 1)[0]
        self.assertIn('VStack(alignment: .leading', row)
        self.assertIn('.frame(maxWidth: .infinity, alignment: .leading)', row)
        self.assertEqual(row.count('.frame(minWidth: 118, maxWidth: 145'), 0)

    def test_editor_loads_full_key_and_has_copy_action(self):
        editor = VIEW.split('struct MultiKeyEditSheet: View', 1)[1].split('struct MultiKeyStrategyView:', 1)[0]
        self.assertIn('TextEditor(text: $replacement)', editor)
        self.assertIn('_replacement = State(initialValue: key.key)', editor)
        self.assertIn('replacement = key.key', editor)
        self.assertNotIn('key.masked', editor)
        self.assertIn('trimmedKey != key.key', editor)
        self.assertIn('keyChanged ? trimmedKey : nil', editor)
        self.assertIn('Label("复制完整 Key", systemImage: "doc.on.doc")', editor)
        self.assertIn('UIPasteboard.general.string = replacement.trimmingCharacters', editor)

    def test_error_keys_can_be_reactivated(self):
        self.assertIn('reactivate(keyId:', VIEW)
        self.assertIn('恢复使用', VIEW)

    def test_strategy_explains_itself(self):
        self.assertIn('s.explanation', VIEW)


class ManagementUi(unittest.TestCase):
    def test_existing_key_can_be_edited(self):
        self.assertIn('MultiKeyEditSheet', VIEW)
        self.assertIn('manager.update(keyId: key.id', VIEW)
        self.assertIn('TextEditor(text: $replacement)', VIEW)
        self.assertIn('这里显示完整 Key，可以查看、复制或直接修改', VIEW)

    def test_existing_key_can_be_deleted(self):
        self.assertIn('manager.remove(keyId:', VIEW)
        self.assertIn('Button("删除", role: .destructive)', VIEW)
        self.assertIn('删除后不再使用', VIEW)

    def test_row_opens_editor_and_has_explicit_trailing_delete(self):
        self.assertIn('.onTapGesture { editingKey = k }', VIEW)
        self.assertIn('.swipeActions(edge: .trailing', VIEW)
        self.assertIn('Label("删除", systemImage: "trash")', VIEW)
        self.assertNotIn('Image(systemName: "pencil")', VIEW)
        self.assertNotIn('Image(systemName: "trash")', VIEW)
        # A leading-only swipeActions implementation was the reason the row
        # looked untouchable on device; the trailing action is the regression
        # guard.
        self.assertIn('Label("恢复使用", systemImage: "arrow.clockwise")', VIEW)

    def test_duplicate_keys_are_rejected(self):
        self.assertIn('existingKeys.contains(trimmedKey)', VIEW)
        self.assertIn('keys.contains(where: { $0.key == trimmed })', VIEW)

    def test_full_key_is_limited_to_explicit_editor(self):
        listing = VIEW.split('struct MultiKeyEditSheet: View', 1)[0]
        self.assertNotIn('Text(k.key)', listing)
        self.assertNotIn('Text(key.key)', listing)
        editor = VIEW.split('struct MultiKeyEditSheet: View', 1)[1].split('struct MultiKeyStrategyView:', 1)[0]
        self.assertIn('Button("取消") { dismiss() }', editor)
        self.assertEqual(editor.count('onSave(trimmedName'), 1)
        self.assertNotIn('.onChange(of: replacement)', editor)


class EmptyRingAndLockIO(unittest.TestCase):
    def test_empty_ring_is_single_key_mode(self):
        # [T-multikey-empty-ring] A latched-on switch with zero ring keys must
        # not wrap requests; otherwise the only saved key gets parked and every
        # message reports "no usable Key".
        idx = MODEL.index('func lease(for instanceId:')
        end = MODEL.index('func recordSuccess(lease:', idx)
        body = MODEL[idx:end]
        self.assertIn('let ring = unlockedKeys(instanceId)', body)
        self.assertIn('guard storedEnabled(for: instanceId), !ring.isEmpty else {', body)
        self.assertIn('func isActive(for instanceId: String) -> Bool', MODEL)
        self.assertIn('return !keys(for: instanceId).isEmpty', MODEL)
        self.assertIn('func isActiveAsync(for instanceId: String) async -> Bool', MODEL)
        self.assertIn('isActiveAsync(for: instance.id)', FACTORY)

    def test_record_persists_outside_the_ring_lock(self):
        # [T-multikey-lock-io] 05:52 device stackshot: main thread in
        # keys(for:) waiting on `lock`, holder in recordSuccess ->
        # saveMainState -> UserDefaults (cfprefsd). No persistence under `lock`.
        for name in ['func recordSuccess(lease:', 'func recordFailure(lease:']:
            i = MODEL.index(name)
            j = MODEL.index('// MARK: - Selection', i)
            body = MODEL[i:j]
            self.assertNotIn('recordLock.lock()', body)
            self.assertIn('schedulePersistence(for: instanceId)', body)
            self.assertIn('mainSnapshots[instanceId] = state', body) if 'func recordSuccess(lease:' in name and 'lease.id == "main"' in body else None
            self.assertNotIn('writeBlob(', body)
            self.assertNotIn('saveMainState(', body)
            self.assertNotIn('UserDefaults.standard.set', body)

    def assert_detail_uses_cached_rows(self, detail):
        # Keep this exact current signature fail-closed: the vendor flag only
        # chooses presentation, not permission to read the Keychain in body.
        signature = 'private func quotaSection(_ instance: ProviderInstance, vendor: Bool = false) -> some View {'
        self.assertEqual(detail.count(signature), 1)
        i = detail.index(signature)
        j = detail.index('if quotaRefreshing {', i)
        body = detail[i:j]
        self.assertIn('let rows = quotaRowsSnapshot', body)
        self.assertNotIn('quotaRows(for: instance)', body)
        self.assertNotIn('ProviderMultiKeyManager.shared.keys', body)
        self.assertNotIn('ProviderKeychainHelper.', body)
        self.assertIn('Task.detached', detail)

    def test_detail_body_uses_cached_rows_not_keychain(self):
        # The freeze path: quotaRows -> keys(for:) read from SwiftUI body.
        self.assert_detail_uses_cached_rows(DETAIL)

    def test_detail_cache_contract_rejects_synchronous_reads(self):
        anchor = 'let rows = quotaRowsSnapshot'
        self.assertEqual(DETAIL.count(anchor), 1)
        mutations = {
            'snapshot removed': 'let rows: [ProviderQuotaService.KeyQuota] = []',
            'quota read in body': anchor + '\n        let _ = ProviderQuotaService.shared.quotaRows(for: instance)',
            'ring read in body': anchor + '\n        let _ = ProviderMultiKeyManager.shared.keys(for: instance.id)',
            'primary read in body': anchor + '\n        let _ = ProviderKeychainHelper.loadAPIKey(instanceId: instance.id)',
        }
        for name, replacement in mutations.items():
            with self.subTest(name=name):
                mutated = DETAIL.replace(anchor, replacement, 1)
                self.assertNotEqual(mutated, DETAIL)
                with self.assertRaises(AssertionError):
                    self.assert_detail_uses_cached_rows(mutated)
        # This changes all detached sites; it is a source-contract negative,
        # not a claim that each worker's runtime cancellation was exercised.
        without_workers = DETAIL.replace('Task.detached', 'Task')
        self.assertNotEqual(without_workers, DETAIL)
        with self.assertRaises(AssertionError):
            self.assert_detail_uses_cached_rows(without_workers)

    def test_detail_cache_contract_rejects_missing_or_ambiguous_entry(self):
        signature = 'private func quotaSection(_ instance: ProviderInstance, vendor: Bool = false) -> some View {'
        for mutated in (DETAIL.replace(signature, 'private func missingQuotaSection() {', 1),
                        DETAIL + '\n' + signature):
            with self.subTest(ambiguous=mutated.endswith(signature)):
                self.assertNotEqual(mutated, DETAIL)
                with self.assertRaises(AssertionError):
                    self.assert_detail_uses_cached_rows(mutated)
        missing_boundary = DETAIL.replace('if quotaRefreshing {', 'if quotaRefreshing == true {')
        self.assertNotEqual(missing_boundary, DETAIL)
        with self.assertRaises(ValueError):
            self.assert_detail_uses_cached_rows(missing_boundary)


class FailoverWiring(unittest.TestCase):
    def test_chat_provider_is_wrapped_when_multi_key_is_on(self):
        self.assertIn('MultiKeyAgentProvider(instanceId: instance.id', FACTORY)
        self.assertIn('isActiveAsync(for: instance.id)', FACTORY)

    def test_builder_receives_the_lease_key(self):
        self.assertIn('apiKeyOverride: key', FACTORY)
        self.assertIn('apiKeyOverride ?? ProviderKeychainHelper.loadAPIKey', MODEL + (ROOT / 'src/ios/Providers/LLMProviderFactory.swift').read_text())

    def test_failover_is_request_scoped_and_bounded(self):
        WRAP = (ROOT / 'src/ios/Providers/AgentProvider.swift').read_text()
        self.assertIn('let keyCount = active ? ring.count : 0', WRAP)
        self.assertIn('(keyCount + 1) * (1 + priorityRetries + gatewayRetrySlots)', WRAP)
        self.assertIn('await manager.leaseAsync(for: instanceId, excluding: attempted)', WRAP)
        self.assertIn('await manager.isActiveAsync(for: instanceId)', WRAP)
        self.assertIn('attemptedSecrets.insert(lease.key).inserted', WRAP)

    def test_partial_response_is_not_replayed_on_another_key(self):
        WRAP = (ROOT / 'src/ios/Providers/AgentProvider.swift').read_text()
        pooled = WRAP.split('final class MultiKeyAgentProvider:', 1)[1].split('var pending: [AgentStreamEvent] = []', 1)[1]
        self.assertIn('for try await event in stream {\n                            try Task.checkCancellation()\n'
                      '                            ProviderTurnRun.current?.noteStreamEvent()', pooled)
        self.assertLess(pooled.index('noteStreamEvent()'), pooled.index('if !exposed && prelude {'))
        self.assertIn('if pending.count < 16 { pending.append(event) }', pooled)
        self.assertIn('pending.removeAll(); exposed = true', pooled)
        # 428: stop outright, not the old exclude-and-redispatch path.
        guard = 'if exposed || !pending.isEmpty {'
        diagnostic = guard + ' trace(.blocked, "stream_started") }'
        self.assertEqual(pooled.count(diagnostic), 1)
        self.assertLess(pooled.index('trace(.failed, category)'), pooled.index(diagnostic))
        self.assertLess(pooled.index(diagnostic), pooled.index('guard kind.mayTryAnotherKey else'))
        pooled = pooled.replace(diagnostic, '', 1)
        self.assertEqual(pooled.count(guard), 1)
        branch = pooled.split(guard, 1)[1].split('\n                        }', 1)[0]
        self.assertEqual([line.strip() for line in branch.splitlines() if line.strip() and not line.strip().startswith('//')],
                         ['continuation.finish(throwing: error); return'])
        self.assertNotIn('excludeOnResume(lease.id)', WRAP)
        self.assertLess(pooled.index(guard), pooled.index('if kind == .transient'))
        self.assertLess(pooled.index(guard), pooled.index('if kind == .gatewayTimeout'))


if __name__ == '__main__':
    unittest.main(verbosity=2)
