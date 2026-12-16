#!/usr/bin/env python3
"""Offline source contracts + byte-identical production Swift extracts.
No network/device/WebKit execution. Missing swiftc is NOTRUN/exit 77, never PASS.
--source-only deliberately checks source/extraction only, not native execution.
"""
import argparse
import hashlib
import json
import os
import re
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
from test_turn_retry_entry_20261212 import declaration

ROOT = Path(__file__).resolve().parents[1]
BROWSER = ROOT / 'src/ios/Agent/BrowserUse'
FIX = ROOT / 'scripts/fixtures/browser_finish_20261216'
OUT = Path(os.environ.get('BROWSER_FINISH_OUT') or tempfile.mkdtemp(prefix='browser-finish-20261216-'))
BASE = 'dbc488a66cea8bfca5b98a98b65c8224cd69e4f5'

def sha(text):
    return hashlib.sha256(text.encode()).hexdigest()

def texts():
    return {n: (BROWSER / ('Browser' + n + '.swift')).read_text()
            for n in ('SheetView', 'TabPool', 'UseManager')}

def contracts(t):
    s, p, m = (t[k] for k in ('SheetView', 'TabPool', 'UseManager'))
    manual = declaration(m, '    private static func manualAddress(')
    load = declaration(m, '    func loadURL(')
    submit = declaration(s, '.onSubmit {')
    family = declaration(p, '    static func visibleFamily(')
    close = declaration(p, '    func closeTab(')
    create = declaration(p, '    private func createTab(')
    registry = declaration(p, '    func requestSlot(')
    popup = declaration(p, '    private func openGeckoPopup(')
    presentation = declaration(s, '    private func updateHumanPresentation(')
    checks = {
        'scheme_only_at_start': '#"^[A-Za-z][A-Za-z0-9+.-]*:"#' in manual and 'contains("://")' not in manual,
        'numeric_host_port_not_scheme': 'hostPortPrefix' in manual and '[0-9]+(?:[/?#]|$)' in manual,
        'only_prefix_no_sso_rewrite': 'return text' in manual and 'return "https://" + text' in manual and
            all(x not in manual for x in ('URL(', 'URLComponents', 'removingPercentEncoding', 'base64', '.replacing')),
        'one_raw_normalization': load.count('Self.manualAddress(urlString)') == 1 and 'URL(string: raw)' in load,
        'gecko_and_webkit_share_raw': 'GeckoBrowserSession.allows(raw)' in load and 'useGecko().load(raw)' in load,
        'minis_keeps_local_engine_route': 'let scheme = URL(string: urlString)?.scheme?.lowercased()' in load and 'if scheme != "minis"' in load,
        'family_hidden_empty': 'guard presented, let start = nodes.first(where: { $0.id == selected }) else { return [] }' in family,
        'family_live_bidirectional_edges': 'node.parent == current.life || node.life == current.parent' in family,
        'family_cycle_termination': 'if kept.insert(node.life).inserted { pending.append(node) }' in family,
        'uuid_life_not_numeric_parent': 'typealias Node = (id: Int, life: UUID, parent: UUID?)' in p and 'let windowLife = UUID()' in p,
        'reading_separate_from_close': 'geckoOpenerLife ?? openerLife' in p and 'var windowNode: BrowserHumanWindowPolicy.Node { (id, windowLife, openerLife) }' in p,
        'gecko_popup_lifetime_wired': 'tab.geckoOpenerLife = source.windowLife' in popup and 'tab.openerLife =' not in popup,
        'gecko_popup_no_duplicate_load': 'manager.loadURL(' not in popup and 'useGecko().load(' not in popup,
        'human_reading_uses_reading_node': 'nodes: tabs.map { $0.readingNode }, presented: !humanPresentations.isEmpty' in p,
        'registry_both_idle_busy_protected': 'let protected = pool.humanReadingWindows' in registry and 'for tab in pool.tabs where !protected.contains(tab.windowLife)' in registry,
        'timer_protected': 'guard !tab.inUse, !protected.contains(tab.windowLife) else { return false }' in declaration(p, '    private func evictIdleTabs('),
        'memory_protected': 'guard !tab.inUse, !protected.contains(tab.windowLife) else { return false }' in declaration(p, '    func evictAllIdleForMemoryWarning('),
        'human_foreground_gate': 'browserAppeared && scenePhase == .active && !isAgentBusy' in presentation,
        'dismiss_releases_presentation': 'pool.setHumanPresentation(presentationID, visible: false)' in s,
        'close_terminal_before_remove': close.index('manager.closeBrowser()') < close.index('tabs.remove(at: idx)'),
        'close_uses_window_not_gecko_reading': 'let closedWindow = tabs[idx].windowNode' in close and 'let remaining = tabs.map { $0.windowNode }' in close,
        'manual_empty_before_create': submit.index('guard !trimmed.isEmpty else { return }') < submit.index('if manager == nil { pool.newHumanTab() }'),
        'manual_create_before_load': submit.index('pool.newHumanTab()') < submit.index('pool.touchActivity()') < submit.index('manager?.loadURL(trimmed)'),
        'manual_no_restore': 'restoreSavedURL' not in submit and 'ensureTabForUI' not in submit and 'forAutomation: false' in declaration(p, '    func newHumanTab('),
        'manual_create_blank_automation_restore_only': 'else if forAutomation {\n            restoreSavedURL' in create and 'savedURLs.removeValue(forKey: nextId)' in create,
        'cancel_done_does_not_submit': 'Button("Done") { dismiss() }' in s and 'Button { addressFocused = false }' in s,
        'initial_open_restore_preserved': 'pool.ensureTabForUI()' in s and 'restoreSavedURL(for: 0, manager: manager)' in p,
    }
    return checks


def fragments(t):
    s, p, m = (t[k] for k in ('SheetView', 'TabPool', 'UseManager'))
    result = {'POLICY': declaration(p, 'enum BrowserHumanWindowPolicy {'),
              'TAB': declaration(p, '    struct Tab: Identifiable {'),
              'MANUAL': declaration(m, '    private static func manualAddress('),
              'SUBMIT': declaration(s, '.onSubmit {'),
              'READING': declaration(p, '    fileprivate var humanReadingWindows:')}
    for key, signature in {
        'NEW_HUMAN': '    func newHumanTab(',
        'CREATE': '    private func createTab(',
        'CLOSE': '    func closeTab(',
        'IDLE': '    private func evictIdleTabs(',
        'REGISTRY_IDLE': '    func evictTabForRegistry(',
        'REGISTRY_BUSY': '    func preemptTabForRegistry(',
        'MEMORY': '    func evictAllIdleForMemoryWarning(',
    }.items():
        result[key] = declaration(p, signature)
    return result

def mutation_checks(t):
    variants = [
        ('UseManager', '^[A-Za-z][A-Za-z0-9+.-]*:', '[A-Za-z][A-Za-z0-9+.-]*:'),
        ('TabPool', 'node.parent == current.life || node.life == current.parent', 'node.life == current.parent'),
        ('TabPool', 'nodes: tabs.map { $0.readingNode }', 'nodes: tabs.map { $0.windowNode }'),
        ('SheetView', 'if manager == nil { pool.newHumanTab() }', 'if manager == nil { pool.ensureTabForUI() }'),
    ]
    for key, old, new in variants:
        assert old in t[key], old
        bad = dict(t); bad[key] = t[key].replace(old, new)
        try:
            rejected = not all(contracts(bad).values())
        except (ValueError, AssertionError):
            rejected = True  # Missing mandatory declaration/token is also rejection.
        assert rejected, 'mutation escaped: ' + old
    return len(variants)


def emit(t):
    pieces = fragments(t)
    template = (FIX / 'Fixture.swift').read_text()
    for key, value in pieces.items():
        marker = '/* ACTUAL_' + key + ' */'
        assert template.count(marker) == 1, key
        template = template.replace(marker, value)
    assert '/* ACTUAL_' not in template
    assert all(value in template for value in pieces.values())
    OUT.mkdir(parents=True, exist_ok=True)
    path = OUT / 'BrowserFinishExtract.swift'
    path.write_text(template)
    return path, {key: sha(value) for key, value in pieces.items()}


def regex_reference(t):
    """Python re reference of literal patterns, explicitly NOT Swift execution."""
    fixture = (FIX / 'Fixture.swift').read_text()
    block = fixture.split('let cases: [(String, String)] = [', 1)[1].split('\n        ]', 1)[0]
    cases = []
    for line in block.splitlines():
        if line.strip():
            cases.append(json.loads('[' + line.strip().rstrip(',')[1:-1] + ']'))
    actual = declaration(t['UseManager'], '    private static func manualAddress(')
    scheme, hostport = re.findall(r'#"(.*?)"#', actual)
    old = (FIX / 'InitialManualAddress.swift').read_text()
    oldpattern, = re.findall(r'#"(.*?)"#', old)
    failures = []
    for entered, expected in cases:
        # Source literal reference only; no parser, URL load or request.
        result = entered if re.search(scheme, entered) and not re.search(hostport, entered) else 'https://' + entered
        assert result == expected, (entered, result, expected)
        previous = entered if '://' in entered and not re.search(oldpattern, entered) else 'https://' + entered
        if previous != expected:
            failures.append({'input': entered, 'initial': previous, 'expected': expected})
    assert failures, 'expected demonstrable initial boundary failures'
    return {'status': 'PASS_REFERENCE_ONLY_NOT_SWIFT', 'cases': len(cases), 'initial_failures': failures}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--source-only', action='store_true')
    args = parser.parse_args()
    t = texts(); checks = contracts(t)
    assert all(checks.values()), [key for key, ok in checks.items() if not ok]
    mutations = mutation_checks(t)
    path, pieces = emit(t)
    result = {'base': BASE, 'source_contracts': checks, 'source': 'PASS',
              'regex_reference_only_not_swift': regex_reference(t),
              'source_mutations_rejected': mutations, 'extraction': 'BYTE_IDENTICAL',
              'fragments_sha256': pieces, 'extract_sha256': sha(path.read_text()),
              'source_sha256': {k: sha(v) for k, v in t.items()},
              'boundaries': 'Synthetic manager/registry/persistence/UI; production policy, Tab, lifecycle methods and submit closure unchanged',
              'native': 'NOTRUN_SOURCE_ONLY', 'UIKit': 'NOTRUN', 'network_requests': 0}
    code = 0
    if not args.source_only:
        swift = shutil.which('swiftc')
        if not swift:
            result['native'] = 'NOTRUN_NO_SWIFTC'; code = 77
        else:
            matrix = []
            for version in ('5', '6'):
                for engine in ('WebKit', 'Gecko'):
                    name = version + '-' + engine
                    binary = OUT / ('native-' + name)
                    command = [swift, '-swift-version', version, '-parse-as-library']
                    if engine == 'Gecko': command += ['-D', 'MINIS_GECKO_BROWSER']
                    build = subprocess.run(command + [str(path), '-o', str(binary)],
                                           capture_output=True, text=True, timeout=180)
                    (OUT / (name + '-build.log')).write_text(build.stdout + build.stderr)
                    if build.returncode:
                        result['native'] = 'FAIL_BUILD_' + name; code = 1; break
                    run = subprocess.run([str(binary)], capture_output=True, text=True, timeout=45)
                    (OUT / (name + '-run.log')).write_text(run.stdout + run.stderr)
                    if run.returncode or 'BROWSER_FINISH_EXTRACT_PASS' not in run.stdout:
                        result['native'] = 'FAIL_RUN_' + name; code = 1; break
                    matrix.append(name)
                if code: break
            result['native_matrix'] = matrix
            if not code: result['native'] = 'PASS_PRODUCTION_EXTRACT_SYNTHETIC_BOUNDARIES'
    result['exit'] = code
    (OUT / ('source.json' if args.source_only else 'native.json')).write_text(json.dumps(result, indent=2) + '\n')
    print(json.dumps(result, indent=2))
    return code

if __name__ == '__main__':
    try:
        sys.exit(main())
    except (AssertionError, subprocess.SubprocessError) as error:
        print('BROWSER_FINISH FAIL: ' + str(error), file=sys.stderr)
        sys.exit(1)
