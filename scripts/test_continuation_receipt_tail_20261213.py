#!/usr/bin/env python3
"""Receipt source contracts and exact-production portable Swift fixture.
--source-only is NOT a Swift/UIKit/device pass. Missing swiftc fails native.
"""
from pathlib import Path
import argparse, hashlib, json, shutil, subprocess, tempfile
import test_compact_resume_20261212 as extract
from test_turn_retry_entry_20261212 import declaration
ROOT = Path(__file__).resolve().parents[1]
IOS = ROOT / 'src/ios'
VM = IOS / 'Agent/Chat/AIChatViewModel.swift'
PERSIST = IOS / 'Agent/Chat/AIChatViewModel+Persistence.swift'
MODELS = IOS / 'Agent/Chat/ChatModels.swift'
ENGINE = IOS / 'Providers/ProviderTurnCompaction.swift'
FIXTURE = ROOT / 'scripts/fixtures/continuation_receipt_position_20261214.swift'
NAMES = ['recordTurnContinuation', 'showTurnContinuationReceipt', 'restoreTurnContinuationReceipts']

def code():
    vm, p, m, e = [x.read_text() for x in (VM, PERSIST, MODELS, ENGINE)]
    b = {n: extract.function(vm, ('    private func ' if n == 'showTurnContinuationReceipt' else '    func ') + n + ('(rawMessages:' if n == 'restoreTurnContinuationReceipts' else '(')) for n in NAMES}
    for n in ['clearTurnContinuationReceipt', 'latestTurnContinuationSummary']:
        b[n] = extract.function(vm, '    func ' + n + '(')
    b['restoreLegacyEntry'] = extract.function(vm, '    func restoreTurnContinuationReceipts()')
    for n in ['restoredTurnContinuationAnchor', 'turnContinuationRangeDescription', 'restoredCompactAnchor']:
        b[n] = extract.function(p, '    static func ' + n + '(')
    b['bindTurnContinuationAnchor'] = extract.function(p, '    func bindTurnContinuationAnchor(')
    b['uiIndexForAnchorRaw'] = extract.function((IOS / 'Agent/Chat/AIChatViewModel+Compaction.swift').read_text(), '    static func uiIndexForAnchorRaw(')
    b['receipt'] = declaration(e, 'struct ProviderTurnContinuationReceipt:')
    b['store'] = declaration(e, 'final class ProviderTurnContinuationReceipts {')
    b['notice'] = declaration(m, 'struct TurnContinuationNotice {')
    b['displayBlocks'] = extract.function(m, '    var displayBlocks:')
    b['fingerprint'] = extract.function(e, '    static func fingerprint(')
    return b

def guard(b):
    for n in NAMES:
        s = b[n]
        assert not any(x in s for x in ['messages.append(', 'appendSystemInfo(', 'canResume =', 'resume(', 'runAgentLoop(', '.error =', 'agentHistory.', 'Task {', 'blocks.append(', 'blocks.insert(']), n
    r, s, t = [b[n] for n in NAMES]
    assert 'old == nil ? messages.last(where:' in r and 'existingRow ??' in r
    assert 'pendingTurnContinuationAnchor = (pending.session, pending.run, saved.id, pending.row)' in r
    assert 'row.turnContinuationBlock = block' in s and 'block.turnContinuation = notice' in s
    assert 'if restoring, existing?.toolUseId == identity { return }' in s
    assert 'receipt.sessionHash == CompactLifecycleTrace.fingerprint(sessionId)' in s
    assert 'guard let sessionId, !isProcessing, !isCompacting else { return }' in t
    assert 'guard block.kind == .info' in t and 'UUID(uuidString: String(blockId.dropFirst(prefix.count))) != nil' in t
    assert 'if keptLatestSlot { message.turnContinuationBlock = nil }' in t
    assert 'records(for: sessionId).last' in t and 'messages.first(where:' in t
    assert 'restoredTurnContinuationAnchor(latest, from: rawMessages, in: messages)' in t
    assert 'latest.method == "summary" && latest.summaryMarkerHash != nil' in t
    assert 'latest.summaryMarkerHash == marker.map' in t
    a = b['restoredTurnContinuationAnchor']
    assert 'CompactLifecycleTrace.fingerprint($0.id) == hash' in a
    assert 'candidates.count == 1' in a and '"anchor_missing_or_ambiguous"' in a
    assert '!raw.isInternalBridge' in a and '"hidden_or_ambiguous"' in a
    assert 'visible.role == .assistant' in a and 'restoredCompactAnchor(owner' in a
    assert 'lastIndex(where: { ($0.sourceSortOrder ?? Int.max) <= raw.sortOrder })' in a
    assert 'messages.last' not in a and 'ui.last' not in a
    bind = b['bindTurnContinuationAnchor']
    for tok in ['pending.receiptId == snapshot.receiptId', 'pending.row === snapshot.row', 'learnedTurnRunToken == snapshot.run', 'raw.sessionId == snapshot.session', 'receipt.id == snapshot.receiptId', 'pendingTurnContinuationAnchor = nil']:
        assert tok in bind
    assert 'await ' not in bind.replace('// No await ', '// No suspension ')
    st = b['store']
    assert 'rows.filter { $0.sessionHash != value.sessionHash } + [value]' in st
    assert 'anchorMessageHash: old?.anchorMessageHash' in st and 'pendingAnchor: old == nil ? pendingAnchor : old?.pendingAnchor' in st
    assert 'value.id == receiptId' in st and 'value.anchorMessageHash == nil' in st
    assert 'defaults.data(forKey: key) == data' in st and 'provider.turn-limit.receipts.v1' in st
    assert 'var anchorMessageHash: String? = nil' in b['receipt']
    assert 'var summaryMarkerHash: String? = nil' in b['receipt']
    assert 'displayed.insert(notice' in b['displayBlocks'] and 'blocks.insert' not in b['displayBlocks']
    assert '未生成AI摘要' in b['notice'] and '原记录没有可匹配的历史锚点' in b['notice']

def ui_guard():
    p = PERSIST.read_text()
    v3 = (IOS / 'Agent/MessageList/CollectionViewMessageListV3.swift').read_text()
    views = (IOS / 'Views/Chat/ChatMessageViews.swift').read_text()
    card = (IOS / 'Views/Chat/AssistantBlockView.swift').read_text()
    assert 'let continuationAnchor = pendingTurnContinuationAnchor.flatMap {' in p
    assert '$0.row === messages.last(where: { $0.role == .assistant }) ? $0 : nil\n        }\n        await ensureSession()' in p
    assert 'bindTurnContinuationAnchor(raw, snapshot: continuationAnchor)' in p
    assert 'restoreTurnContinuationReceipts(rawMessages: dbMessages)' in p and 'restoreTurnContinuationReceipts(rawMessages: rawMessages)' in p
    assert 'block.sourceSortOrder = raw.sortOrder' in p
    assert v3.count('let blocks = message.displayBlocks') == 1 and 'let displayed = message.displayBlocks' in v3
    assert 'message.displayBlocks.first(where:' in v3 and 'msg(mid)?.displayBlocks.first(where:' in v3
    assert 'ToolFoldPlanner.foldedRuns(in: Array(displayed.prefix(prefixEnd))' in v3
    assert 'message.turnContinuationBlock != nil && message.turnContinuationAfterBlockCount < horizon' in v3
    planner = (IOS / 'Agent/MessageList/MessageListInfrastructure.swift').read_text()
    assert 'case .info, .delegateTool, .questionCard:' in planner and 'return .barrier' in planner
    assert 'if data.block.turnContinuation != nil' in v3 and 'TurnContinuationNoticeDetailView(block: data.block, latestSummary: currentNoticeSummary())' in v3
    assert 'ForEach(message.displayBlocks)' in views and 'message.role != .assistant, let notice' in views
    assert 'if block.turnContinuation != nil' in card and 'detailBlock = block' in card
    assert 'if notice.receipt.method == "summary", let summary = notice.summary' in card
    assert 'CompactSummarySheet(summary: summaryToShow, onRevert: nil)' in card
    assert '.frame(height: 44)' in card

def harness(b):
    # Only storage isolation differs. Engine/store/mapping bodies are exact.
    store = b['store'].replace('static let shared = ProviderTurnContinuationReceipts()', 'static let shared = ProviderTurnContinuationReceipts(defaults: FixtureStorage.defaults)')
    vm = '\n'.join(b[n] for n in NAMES + ['restoreLegacyEntry', 'clearTurnContinuationReceipt', 'latestTurnContinuationSummary', 'restoredTurnContinuationAnchor', 'turnContinuationRangeDescription', 'restoredCompactAnchor', 'uiIndexForAnchorRaw', 'bindTurnContinuationAnchor'])
    return FIXTURE.read_text().replace('/* PRODUCTION_TYPES */', b['receipt'] + '\n@MainActor\n' + store + '\n' + b['notice']).replace('/* PRODUCTION_METHODS */', vm).replace('/* PRODUCTION_DISPLAY */', b['displayBlocks']).replace('/* PRODUCTION_FINGERPRINT */', b['fingerprint'])

def main():
    p = argparse.ArgumentParser(); p.add_argument('--source-only', action='store_true'); p.add_argument('--require-native', action='store_true'); p.add_argument('--result', type=Path); p.add_argument('--emit-harness', type=Path); a = p.parse_args()
    b = code(); guard(b); ui_guard(); rejected = 0
    mutations = [
        ('recordTurnContinuation', 'old == nil ? messages.last(where:', 'true ? messages.last(where:'),
        ('recordTurnContinuation', 'existingRow ??', 'nil ??'),
        ('showTurnContinuationReceipt', 'row.turnContinuationBlock = block', 'row.blocks.append(block)'),
        ('showTurnContinuationReceipt', 'if restoring, existing?.toolUseId == identity { return }', 'if false { return }'),
        ('showTurnContinuationReceipt', 'receipt.sessionHash == CompactLifecycleTrace.fingerprint(sessionId)', 'true'),
        ('restoreTurnContinuationReceipts', 'guard let sessionId, !isProcessing, !isCompacting else { return }', 'guard let sessionId else { return }'),
        ('restoreTurnContinuationReceipts', 'guard block.kind == .info', 'guard true'),
        ('restoreTurnContinuationReceipts', 'UUID(uuidString: String(blockId.dropFirst(prefix.count))) != nil', 'blockId.hasPrefix(prefix)'),
        ('restoreTurnContinuationReceipts', 'if keptLatestSlot { message.turnContinuationBlock = nil }', 'if false { message.turnContinuationBlock = nil }'),
        ('restoreTurnContinuationReceipts', 'records(for: sessionId).last', 'records(for: sessionId).first'),
        ('restoredTurnContinuationAnchor', 'candidates.count == 1', '!candidates.isEmpty'),
        ('restoredTurnContinuationAnchor', '!raw.isInternalBridge', 'true'),
        ('bindTurnContinuationAnchor', 'pending.receiptId == snapshot.receiptId', 'true'),
        ('bindTurnContinuationAnchor', 'pending.row === snapshot.row', 'true'),
        ('bindTurnContinuationAnchor', 'learnedTurnRunToken == snapshot.run', 'true'),
        ('store', 'anchorMessageHash: old?.anchorMessageHash', 'anchorMessageHash: nil'),
        ('store', 'value.id == receiptId', 'true'),
        ('store', 'defaults.data(forKey: key) == data', 'true'),
    ]
    for name, old, new in mutations:
        mutant = dict(b); assert old in mutant[name]; mutant[name] = mutant[name].replace(old, new)
        try: guard(mutant)
        except AssertionError: rejected += 1
        else: raise AssertionError('unsafe source variant survived: ' + name + ' / ' + old)
    source = harness(b)
    if a.emit_harness: a.emit_harness.parent.mkdir(parents=True, exist_ok=True); a.emit_harness.write_text(source)
    result = {'source': 'PASS', 'static_mutants_rejected': rejected, 'native': 'NOTRUN', 'fixture_baseline': {'cases': 12, 'assertions': 28}, 'fixture_extended': {'cases': 32, 'assertions_min': 86}, 'production_methods_sha256': {n: hashlib.sha256(s.encode()).hexdigest() for n, s in b.items()}, 'UIKit_compiled': False, 'device_tested': False}
    rc = 0 if a.source_only else 1
    if a.require_native or not a.source_only:
        swift = shutil.which('swiftc')
        if not swift: result['reason'] = 'NATIVE_NOTRUN: swiftc unavailable'
        else:
            result['native'] = 'FAIL'
            with tempfile.TemporaryDirectory(prefix='receipt-position-') as d:
                d = Path(d); s = d / 'main.swift'; s.write_text(source); exe = d / 'run'
                logs = a.result.parent / (a.result.stem + '-logs') if a.result else d / 'logs'; logs.mkdir(parents=True, exist_ok=True)
                for v in ('5', '6'):
                    for label, cmd in [('build', [swift, '-swift-version', v, '-parse-as-library', str(s), '-o', str(exe)]), ('run', [str(exe)])]:
                        r = subprocess.run(cmd, capture_output=True, text=True, timeout=120)
                        (logs / ('swift' + v + '-' + label + '.log')).write_text(r.stdout + r.stderr)
                        assert r.returncode == 0, 'inspect persisted ' + label + ' log'
                        if label == 'run':
                            assert 'RECEIPT_TAIL_NATIVE_PASS cases=12 assertions=28' in r.stdout
                            assert 'RECEIPT_POSITION_NATIVE_PASS cases=32 assertions=' in r.stdout
            result['native'] = 'PASS_SWIFT5_SWIFT6'; rc = 0
    if a.result: a.result.parent.mkdir(parents=True, exist_ok=True); a.result.write_text(json.dumps(result, ensure_ascii=False, indent=2) + '\n')
    print(json.dumps(result, ensure_ascii=False, indent=2)); return rc
if __name__ == '__main__': raise SystemExit(main())
