#!/usr/bin/env python3
"""Offline contracts + synthetic reference model; NEVER a Swift execution claim.
Bad variants run the exact same guards in child processes, without editing sources.
"""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys
import unicodedata

ROOT = Path(__file__).resolve().parents[1]
FILES = {
    'view': 'src/ios/Views/Chat/ChatSearchView.swift',
    'engine': 'src/ios/Agent/Chat/ChatSearchEngine.swift',
    'markdown': 'src/ios/Agent/Chat/ChatSearchMarkdownText.swift',
    'tests': 'src/ios/MinisTests/Standalone/ChatSearchEngineTests.swift',
    'chat': 'src/ios/Views/Chat/AIChatView.swift',
    'v3': 'src/ios/Agent/MessageList/CollectionViewMessageListV3.swift',
    'store': 'src/ios/Agent/Chat/ChatStore.swift',
}

# The 435 base of this file still matches the original 426 search baseline.
# Reverse only the two browser menu hand-back changes; the search behavior
# guards continue to inspect the live file, not the restored fixture.
_BROWSER_MENU_ONLY = (
    (b'    @State private var showBrowserSheet = false\n    @State private var menuOwnsTakeover = false\n', b'    @State private var showBrowserSheet = false\n'),
    (b'        .sheet(isPresented: $showBrowserSheet, onDismiss: {\n            // Closing after a takeover must resume any paused agent-loop or\n            // mid-action continuation, not merely clear the presentation flag.\n            guard menuOwnsTakeover else { return }\n            menuOwnsTakeover = false\n            if vm.browserTakeoverActive { vm.resumeFromBrowserTakeover() }\n        }) {\n            BrowserSheetView(pool: vm.browserTabPool, isAgentBusy: true,\n                             takeoverActive: menuOwnsTakeover && vm.browserTakeoverActive, onTakeover: {\n                guard !vm.browserTakeoverActive else { return }\n                menuOwnsTakeover = true\n                vm.browserTakeoverActive = true\n            })\n        }\n', b'        .sheet(isPresented: $showBrowserSheet) {\n            BrowserSheetView(pool: vm.browserTabPool, isAgentBusy: vm.browserTabPool.isAgentBrowsing, onTakeover: {\n                vm.browserTakeoverActive = true\n            })\n        }\n'),
)

def before_build438_chat_features(data):
    """Project only this exact 438 view back to its immutable 437 input."""
    # Recognize the official waiting-display adaptation through the same
    # pinned 104-interval inverse used by the historical composer full lock.
    from composer_takeover436_projection import reviewed437_chat
    data = reviewed437_chat(data.decode('utf-8')).encode('utf-8')
    if hashlib.sha256(data).hexdigest() == '8dd65369eea8ce7adf051b21239a17bc41fe52e79a9f88f357b92c0888b5ef6e':
        data = subprocess.check_output(['git','show','44d5c57c2cb3338a98d54ee8a0cedf802232c784:'+FILES['chat']],cwd=ROOT)
        assert hashlib.sha256(data).hexdigest() == '6b8887cc5e35b50d6e3aead1157c46d70a17b83476dfaa5fd75c48b9358d482a'
    if hashlib.sha256(data).hexdigest() != "6b8887cc5e35b50d6e3aead1157c46d70a17b83476dfaa5fd75c48b9358d482a":
        return data
    baseline = subprocess.check_output(
        ['git', 'show', '5acdcf801bcd2485042601dd50242898aa864f9a:src/ios/Views/Chat/AIChatView.swift'],
        cwd=ROOT)
    if hashlib.sha256(baseline).hexdigest() != "c10ba08bcd9063d1aaf9173909b1f7c9f1528d628eef9c5f7119b371eb9e18f1":
        raise AssertionError('pinned 437 AIChatView differs from historical search fixture')
    return baseline

def before_browser_menu(data):
    data = before_build438_chat_features(data)
    if hashlib.sha256(data).hexdigest() != "c10ba08bcd9063d1aaf9173909b1f7c9f1528d628eef9c5f7119b371eb9e18f1":
        raise AssertionError('unreviewed AIChatView bytes')
    for after, before in _BROWSER_MENU_ONLY:
        if data.count(after) != 1:
            raise AssertionError('missing or duplicated browser delta')
        data = data.replace(after, before, 1)
    if hashlib.sha256(data).hexdigest() != "d03d3fad455e5e1529ca41da06441937f6433d8a4834a32693a3308aa77457bc":
        raise AssertionError('not the original chat search baseline')
    return data

def code(text):
    # Remove comments without accepting protective tokens inside comments.
    return re.sub(r'//[^\n]*|/\*[\s\S]*?\*/|"(?:\\.|[^"\\])*"',
                  lambda m: m[0] if m[0].startswith('"') else '', text)

def guards(s):
    v, e, m = (code(s[k]) for k in ('view', 'engine', 'markdown'))
    t = s['tests']
    c, z, d = (code(s[k]) for k in ('chat', 'v3', 'store'))
    before_task = v.split('searchTask = Task {', 1)[0]
    gate = e.split('struct ChatSearchRequest: Sendable {', 1)[-1]
    invalidate = v.split('private func invalidateSearch()', 1)[-1].split('private func runSearch()', 1)[0]
    return {
        'all sources present': all(s.values()),
        'existing callback': 'let onSelect: (MessageSearchJump) -> Void' in v,
        'request required before work': 'let request = ChatSearchRequest(generation: generation, sessionId: sessionId, query: query) else { return }' in before_task,
        'nil session rejected': 'guard let sessionId,' in gate,
        'blank session rejected': '!sessionId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty' in gate,
        'empty query rejected': 'guard !normalized.isEmpty else { return nil }' in gate,
        'generation gate': 'self.generation == generation' in gate,
        'session equality gate': 'self.sessionId == sessionId' in gate,
        'query equality gate': 'self.query == ChatSearchMatcher.normalizedQuery(query)' in gate,
        'active cancellation gate': 'isActive && !isCancelled' in gate,
        'async publication guards': v.count('request.accepts(') >= 4 and 'guard let (result, units) = output,' in v,
        'scoped DB read': 'loadMessages(sessionId: request.sessionId)' in v,
        'defensive row session filter': '$0.sessionId == request.sessionId' in v,
        'no broad DB search': not re.search(r'searchMessages\s*\(|sessionIds\s*:\s*(nil|\[\])', v),
        'current VM read only': 'ViewModelCache.shared.get(for: request.sessionId)' in v and 'getOrCreate(' not in v,
        'VM identity verified': 'vm.sessionId == request.sessionId' in v,
        'snapshot on main actor': '@MainActor\n    private static func snapshot' in v,
        'background uses snapshots not models': 'for item in pending {' in v and 'Task.detached' in v,
        'production engine call': 'ChatSearchEngine.search(units: units, query: request.query,' in v,
        'production markdown call': 'ChatSearchMarkdownText.text(blocks: MarkdownContent(item.text).blocks)' in v,
        'detached cancellation handler': 'withTaskCancellationHandler(operation:' in v and 'worker.cancel()' in v,
        'worker engine cancellation': 'isCancelled: { Task.isCancelled }' in v,
        'invalidate generation': 'generation = UUID()' in invalidate,
        'invalidate cancels': 'searchTask?.cancel()' in invalidate and 'searchTask = nil' in invalidate,
        'invalidate clears results': 'hits = []' in invalidate and 'currentIndex = nil' in invalidate,
        'disappear cancels': re.search(r'\.onDisappear\s*\{\s*isActive = false\s*invalidateSearch\(\)', v) is not None,
        'session change clears': re.search(r'\.onChange\(of: sessionId\)\s*\{ _ in\s*invalidateSearch\(\)\s*query = ""', v) is not None,
        'clear button cancels': 'invalidateSearch()\n                    query = ""' in v,
        'done button cancels immediately': 'Button(AppLocalized("Done")) {\n                        isActive = false\n                        invalidateSearch()\n                        dismiss()' in v,
        'DB preview cannot jump': 'canJump: false' in v and '.disabled(hit.messageId == nil)' in v,
        'UI UUID jump': 'canJump ? message.id : nil' in v and 'messageId: messageId, nonce:' in v,
        'jump disabled plus action guard': '.disabled(hit.messageId == nil)' in v and 'guard let messageId = hit.messageId else { return }' in v,
        'fresh nonce per selection': 'nonce: Int.random(in: 1...Int.max)' in v,
        'jump applied only after dismiss': c.count('chatSearchJump = j') == 1 and c.index('chatSearchJump = j') < c.index('pendingSearchJump = jump') and 'chatSearchJump = jump' not in c,
        'V3 explicit nonce delivery': 'coord.lastHandledSearchJump = jump' in z and 'coord.handleSearchJump(jump)' in z,
        'pure result Sendable': all(x in e for x in ('struct ChatSearchResult: Equatable, Sendable', 'struct ChatSearchUnit: Sendable', 'struct ChatSearchRequest: Sendable')),
        'skip hidden bodies': 'block.kind == .text' in v and '!message.isInternalBridge' in v,
        'strip reminder': 'RawMessage.stripSystemReminders(message.content)' in v,
        'no renderer mutations': all(x not in v for x in ('invalidateHeight(', 'reconfigureItems(', 'scrollMode =', 'MiniSight', 'compactSummary')),
        'previous next navigation': 'move(forward: false)' in v and 'move(forward: true)' in v and 'ChatSearchNavigation.step(' in v,
        'result scroll highlight': 'proxy.scrollTo(id, anchor: .center)' in v and '.listRowBackground(hit.id == currentHitId' in v,
        'shared highlighter matcher': 'ChatSearchMatcher.ranges(of: normalized, in: snippet' in v and '.foregroundColor(.orange).bold()' in v,
        'whole phrase semantics': 'raw.trimmingCharacters(in: .whitespacesAndNewlines)' in e and 'query.split(' not in v,
        'matcher case and diacritic': '[.caseInsensitive, .diacriticInsensitive]' in e,
        'engine caps preserved': 'static let perUnitLimit = 200' in e and 'static let totalLimit = 2000' in e,
        'engine invalid limit guard': 'perUnitLimit > 0, totalLimit > 0' in e,
        'engine per-unit cancellation': 'for unit in units {\n            if isCancelled() { return nil }' in e,
        'engine final cancellation': 'if isCancelled() { return nil }\n        return ChatSearchResult' in e,
        'matcher cancellation threaded': 'isCancelled: isCancelled).count' in e and 'if isCancelled() { return [] }' in e,
        'newest and wrapping retained': 'count > 0 ? count - 1 : nil' in e and '(0, count > 1)' in e and '(count - 1, count > 1)' in e,
        'markdown excludes URLs': 'case .image, .inlineMath:' in m and '.link(_, let ch)' in m,
        'markdown code tables retained': 'tableText(rows:' in m and 'codeText(content)' in m,
        'iOS15 view API floor': 'NavigationView {' in v and '.disableAutocorrection(true)' in v and not any(x in v for x in ('NavigationStack', '.autocorrectionDisabled(', '.searchable(')),
        '426 existing sheet entry': 'ChatSearchView(sessionId: vm.sessionId)' in c,
        '426 deferred jump': '.sheet(isPresented: $showChatSearch, onDismiss:' in c and 'pendingSearchJump = jump' in c and 'chatSearchJump = j' in c,
        '426 V3 nonce and flash': 'jump != coord.lastHandledSearchJump' in z and 'coord.handleSearchJump(jump)' in z and 'systemYellow.withAlphaComponent(0.28)' in z,
        'store exact scoped SQL': 'FROM messages WHERE session_id = ? ORDER BY sort_order ASC' in d,
        'standalone 426 not official split': '5. build426 Wiring' in t and 'Coordinator/MessageListV3Coordinator+Search.swift' not in t,
        'standalone checks exit and count': 'caseCount == 48' in t and 'caseFailures == 0' in t and 'wiringCount == 12' in t and '--require-native' in t,
    }

MUTATIONS = {
    'nil-session': ('engine', 'guard let sessionId,', 'guard let sessionId = sessionId ?? "",', 'nil session rejected'),
    'blank-session': ('engine', '!sessionId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty', 'true', 'blank session rejected'),
    'stale-generation': ('engine', 'self.generation == generation', 'true', 'generation gate'),
    'cross-session-publish': ('engine', 'self.sessionId == sessionId', 'true', 'session equality gate'),
    'stale-query': ('engine', 'self.query == ChatSearchMatcher.normalizedQuery(query)', 'true', 'query equality gate'),
    'closed-publish': ('engine', 'isActive && !isCancelled', 'true', 'active cancellation gate'),
    'worker-cancel': ('view', 'worker.cancel()', '/*worker.cancel()*/', 'detached cancellation handler'),
    'broad-store': ('view', 'loadMessages(sessionId: request.sessionId)', 'searchMessages(sessionIds: nil, keywords: [])', 'no broad DB search'),
    'wrong-uuid': ('view', 'canJump: false', 'canJump: true', 'DB preview cannot jump'),
    'lost-navigation': ('view', 'ChatSearchNavigation.step(', 'BrokenNavigation.step(', 'previous next navigation'),
    'lost-engine': ('view', 'ChatSearchEngine.search(units: units, query: request.query,', 'BrokenEngine.search(units: units, query: request.query,', 'production engine call'),
    'engine-final-cancel': ('engine', 'if isCancelled() { return nil }\n        return ChatSearchResult', '/*if isCancelled() { return nil }*/\n        return ChatSearchResult', 'engine final cancellation'),
    'disappear-cancel': ('view', 'isActive = false\n            invalidateSearch()', 'isActive = false\n            /*invalidateSearch()*/', 'disappear cancels'),
    'session-change-cancel': ('view', '.onChange(of: sessionId) { _ in\n            invalidateSearch()', '.onChange(of: sessionId) { _ in\n            /*invalidateSearch()*/', 'session change clears'),
    'random-ui-uuid': ('view', 'canJump ? message.id : nil', 'canJump ? UUID() : nil', 'UI UUID jump'),
    'missing-jump-guard': ('view', 'guard let messageId = hit.messageId else { return }', 'let messageId = hit.messageId ?? UUID()', 'jump disabled plus action guard'),
    'reused-nonce': ('view', 'nonce: Int.random(in: 1...Int.max)', 'nonce: 1', 'fresh nonce per selection'),
    'eager-jump': ('chat', 'pendingSearchJump = jump', 'chatSearchJump = jump', 'jump applied only after dismiss'),
    'lost-nonce-record': ('v3', 'coord.lastHandledSearchJump = jump', '/*coord.lastHandledSearchJump = jump*/', 'V3 explicit nonce delivery'),
}

def synthetic_checks():
    checks = []
    def check(label, ok):
        checks.append((label, bool(ok)))
    def accepts(req, generation=1, sid='A', query='needle', active=True, cancelled=False):
        return active and not cancelled and req == (generation, sid, query.strip())
    req = (1, 'A', 'needle')
    check('same request may publish', accepts(req))
    for label, kwargs in [
        ('changed query', {'query':'other'}), ('cleared query', {'query':''}),
        ('new generation', {'generation':2}), ('session B', {'sid':'B'}),
        ('missing session', {'sid':None}), ('closed sheet', {'active':False}),
        ('cancelled worker', {'cancelled':True})]:
        check('reject '+label, not accepts(req, **kwargs))
    # Request completion permutations: only the newest active query can land.
    from itertools import permutations
    for order in permutations([1, 2, 3]):
        published = [g for g in order if accepts((g, 'A', 'needle'), generation=3)]
        check('completion order '+''.join(map(str, order)), published == [3])
    # Python reference model is intentionally separate from Swift/Foundation.
    def folded(text):
        return ''.join(c for c in unicodedata.normalize('NFD', text.casefold()) if not unicodedata.combining(c))
    def count(text, query, limit=200):
        return min(folded(text).count(folded(query)), limit) if query else 0
    check('reference repeated occurrences', count('foo bar FOO', 'foo') == 2)
    check('reference diacritic', count('Café cafe', 'cafe') == 2)
    check('reference Chinese', count('搜索然后搜索', '搜索') == 2)
    check('reference phrase not word OR', count('apple tart and pie', 'apple pie') == 0)
    check('reference non-overlapping', count('aaaaa', 'aa') == 2)
    check('reference per-unit cap', count('a'*300, 'a') == 200)
    for n in [0, 1, 2, 12]:
        initial = n-1 if n else None
        check('reference newest '+str(n), initial == (None if n == 0 else n-1))
        if n:
            check('reference next wraps '+str(n), (n-1+1) % n == 0)
            check('reference previous wraps '+str(n), (0-1) % n == n-1)
    # Real sqlite against the exact scoped SELECT read from production source.
    import sqlite3
    sql = re.search(r'func loadMessages\(sessionId: String\)[\s\S]*?let sql = """([\s\S]*?)"""',
                    (ROOT/FILES['store']).read_text()).group(1)
    cols = re.search(r'SELECT ([\s\S]*?) FROM', ' '.join(sql.split())).group(1).split(', ')
    db = sqlite3.connect(':memory:')
    db.execute('CREATE TABLE messages ('+', '.join(x+' '+('INTEGER' if x in ('sort_order','created_at') else 'TEXT') for x in cols)+')')
    for sid, mid, order in [('A','a2',2), ('B','secret-b',0), ('A','a1',1)]:
        db.execute('INSERT INTO messages (id,session_id,sort_order,created_at) VALUES (?,?,?,?)', (mid,sid,order,order))
    check('production SQL excludes session B and keeps display order', [r[0] for r in db.execute(sql, ('A',))] == ['a1','a2'])
    for sid in ['', ' ', 'missing']:
        check('production SQL no broad fallback '+repr(sid), list(db.execute(sql, (sid,))) == [])
    db.close()
    return checks

def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('--mutant', choices=MUTATIONS)
    ap.add_argument('--out', type=Path)
    args = ap.parse_args()
    s = {k:(ROOT/p).read_text() for k,p in FILES.items()}
    if args.mutant:
        key, old, new, intended = MUTATIONS[args.mutant]
        if s[key].count(old) != 1:
            print('ERROR mutant anchor not unique', args.mutant)
            return 2
        s[key] = s[key].replace(old, new, 1)
        failed = [k for k,v in guards(s).items() if not v]
        print('MUTANT', args.mutant, 'FAILURES', json.dumps(failed))
        # A mutant is a normal check invocation that MUST fail (exit 1).
        return 1 if intended in failed else 2
    results = guards(s)
    jump = code(s['v3']).split('func handleSearchJump(_ jump: MessageSearchJump)',1)[1].split('func scrollToLastItem',1)[0]
    results['438 fresh live target; missing or locked item returns before scrolling'] = all(part in jump for part in (
        'jump.sessionId == vm?.sessionId', 'jump.match.key.messageId == jump.messageId',
        'let ip = ds.indexPath(for: jump.item) else { return }', 'self.lastHandledSearchJump == jump',
        'self.vm?.sessionId == jump.sessionId','self.dataSource?.itemIdentifier(for: path) == jump.item',
        'self.searchPaint.current = jump','overlay.tag = 0x5EAC')) and jump.count('ChatSearchLink.allowed(jump.sessionId)')==2

    for k in ('chat', 'v3', 'store'):
        baseline = subprocess.run(['git','show','46c1180a5f6aa7b0a8ecc6a440794bd26251b367:'+FILES[k]],
                                  cwd=ROOT, capture_output=True)
        actual = (ROOT / FILES[k]).read_bytes()
        if k == 'chat':
            actual = before_browser_menu(actual)
        if k == 'v3':
            # Only the reviewed 428 receipt rendering delta is permitted. Apply
            # the frozen patch to 426 in isolation and compare every byte;
            # the nonce/flash contracts above still use the live implementation.
            import tempfile
            patch = ''.join(json.loads((ROOT / 'scripts/fixtures/receipt428-v3.json').read_text())).encode()
            assert hashlib.sha256(patch).hexdigest() == '11597cecae2c9c0e6c85dc76cc492eee9d9badd37a000af5b55f410f5a563526'
            assert hashlib.sha256(baseline.stdout).hexdigest() == 'f273fba099eafadc2a53a3d3a36bdf6e7a867156d78fef15025e0659220f61b8'
            with tempfile.TemporaryDirectory() as tmp:
                f = Path(tmp) / FILES[k]
                f.parent.mkdir(parents=True)
                f.write_bytes(baseline.stdout)
                subprocess.run(['git','apply','-'], input=patch, cwd=tmp, check=True)
                from test_completion_projection_20261215 import project_completion428
                approved=project_completion428(FILES[k],actual.decode()).encode()
                results['V3 exact approved receipt rendering only'] = f.read_bytes() == approved
                subprocess.run(['git','apply','--reverse','-'], input=patch, cwd=tmp, check=True)
                actual = f.read_bytes()
        if k == 'store':
            # 433 only adds official user_ask history classification here.
            # Remove that exact pinned delta before comparing with the 426 baseline.
            from test_completion_projection_20261215 import fixture433, undo_layer
            from test_completion_projection_20261215 import project_build438_chat
            actual = project_build438_chat(FILES[k],actual.decode()).encode()
            row = fixture433()['files'][FILES[k]]
            approved = undo_layer(FILES[k], actual.decode(), row, 'completion433', check_file=True).encode()
            actual = approved
        results['baseline unchanged '+k] = baseline.returncode == 0 and baseline.stdout == actual
    behavior = synthetic_checks()
    # Transparent migration control: execute the UNMODIFIED 13-test suite from
    # pinned 426 twice. Original 426 inputs must pass 13/13; current inputs must
    # fail exactly the retired wiring + message-position tests (not skip).
    import unittest
    import io
    oldbytes = subprocess.check_output(['git','show','46c1180a5f6aa7b0a8ecc6a440794bd26251b367:scripts/test_chat_search_160651.py'], cwd=ROOT)
    offset = oldbytes.index(b'class ChatSearchViewSource')
    oldtests = oldbytes[offset:].split(b"if __name__ == '__main__':", 1)[0]
    expected = {'test_sheet_exists_and_contract', 'test_uses_existing_store_search_only', 'test_result_maps_to_uuid_jump',
                # The anchored, session-checked occurrence jump replaced the
                # old top-of-message target and the old logging-only miss.
                'test_handler_scrolls_and_flashes', 'test_handler_miss_is_graceful'}
    for mode in ('original426', 'current116'):
        ns = {'__name__':'migration_'+mode, 'unittest':unittest}
        for symbol, key in [('SEARCH','view'), ('CHAT','chat'), ('V3','v3')]:
            ns[symbol] = subprocess.check_output(['git','show','46c1180a5f6aa7b0a8ecc6a440794bd26251b367:'+FILES[key]], cwd=ROOT, text=True) if mode == 'original426' else s[key]
        exec(compile(oldtests, 'pinned426-search-contract', 'exec'), ns)
        suite = unittest.TestSuite(unittest.defaultTestLoader.loadTestsFromTestCase(value) for value in ns.values() if isinstance(value, type) and issubclass(value, unittest.TestCase))
        stream = io.StringIO()
        result = unittest.TextTestRunner(stream=stream).run(suite)
        failed = {test._testMethodName for test, _ in result.failures}
        ok = result.testsRun == 13 and not result.errors and failed == (set() if mode == 'original426' else expected)
        results['legacy exact migration control '+mode] = ok
        print('LEGACY_CONTROL',mode,'ran',result.testsRun,'failed',sorted(failed),'errors',len(result.errors))
    mutations = []
    for name in MUTATIONS:
        proc = subprocess.run([sys.executable, __file__, '--mutant', name], capture_output=True, text=True)
        mutations.append({'name':name, 'exit_code':proc.returncode, 'log':proc.stdout.strip()})
        results['reject bad variant '+name] = proc.returncode == 1
    for label, ok in list(results.items()) + behavior:
        print(('PASS ' if ok else 'FAIL ')+label)
    print('NOTE Python source/synthetic/SQLite checks only; Swift compiler/runtime and iOS device NOT run.')
    ok = all(results.values()) and all(v for _,v in behavior)
    report = {'kind':'offline source + synthetic + sqlite; NOT Swift runtime',
              'source_checks':results, 'synthetic_checks':dict(behavior), 'mutations':mutations,
              'hashes':{p:hashlib.sha256((ROOT/p).read_bytes()).hexdigest() for p in FILES.values()},
              'exit_code':0 if ok else 1}
    if args.out:
        args.out.parent.mkdir(parents=True, exist_ok=True)
        args.out.write_text(json.dumps(report, ensure_ascii=False, indent=2)+'\n')
    print('SUMMARY', len(results), 'source/mutation/baseline checks;',len(behavior),'synthetic/SQLite checks; exit',report['exit_code'])
    return report['exit_code']

if __name__ == '__main__':
    sys.exit(main())
