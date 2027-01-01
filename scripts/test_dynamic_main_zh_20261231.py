#!/usr/bin/env python3
"""Narrow source contracts for 29 dynamic-main zh fixes.

Byte-exact projection is baseline-bound and fails closed on unrelated changes.
This is not Apple SDK type-checking, an App build, or UI/device verification.
"""
from collections import Counter
from pathlib import Path
import hashlib
import json
import re
import unittest

ROOT = Path(__file__).resolve().parents[1]
FIXTURE = ROOT / 'scripts/fixtures/dynamic_main_zh_20261231.delta.json'
F = json.loads(FIXTURE.read_text())
EXPECTED_FILES = {
    'src/ios/Views/ContentView.swift': 8,
    'src/ios/Views/Chat/AIChatView.swift': 9,
    'src/ios/Views/Providers/UnifiedModelPicker.swift': 9,
    'src/ios/Views/Settings/BackupSettingsView.swift': 3,
}


def sha(data):
    return hashlib.sha256(data).hexdigest()


def projected_before(data, entry):
    """Only project the exact recorded after image; never mask unknown edits."""
    if sha(data) != entry['after_sha256']:
        return data
    text = data.decode('utf-8')
    for r in reversed(entry['replacements']):
        if text.count(r['new_string']) != 1:
            raise ValueError('non-unique inverse replacement: ' + r['id'])
        text = text.replace(r['new_string'], r['old_string'], 1)
    result = text.encode('utf-8')
    if sha(result) != entry['before_sha256']:
        raise ValueError('inverse hash mismatch: ' + entry['file'])
    return result


def signature(text):
    tokens = re.findall(r'%(?:(\d+)\$)?(lld|@)', text.replace('%%', ''))
    return sorted((int(pos) if pos else i, kind)
                  for i, (pos, kind) in enumerate(tokens, 1))


def split_args(text):
    args, start, depth = [], 0, 0
    for i, ch in enumerate(text):
        if ch in '([{':
            depth += 1
        elif ch in ')]}':
            depth -= 1
        elif ch == ',' and depth == 0:
            args.append(text[start:i].strip())
            start = i + 1
    args.append(text[start:].strip())
    return args


def format_call(text):
    match = re.search(r'AppLocalizedFormat\(\s*("(?:\\.|[^"\\])*")\s*,', text)
    if match is None:
        raise ValueError('missing static format call')
    key = json.loads(match[1])
    depth, i = 1, match.end()
    start = i
    while depth:
        if text[i] == '(':
            depth += 1
        elif text[i] == ')':
            depth -= 1
        i += 1
    return key, split_args(text[start:i - 1])


def original_values(text):
    match = re.search(r'AppLocalized\("((?:\\.|[^"\\])*)"', text)
    if match is None:
        raise ValueError('missing old localization call')
    value, args, i = match[1], [], 0
    while i < len(value):
        if value[i:i + 2] != '\\(':
            i += 1
            continue
        i += 2
        start, depth = i, 1
        while depth:
            if value[i] == '(':
                depth += 1
            elif value[i] == ')':
                depth -= 1
            i += 1
        args.append(value[start:i - 1])
    return args


def comments_and_strings_removed(text):
    """Small scanner for these replacements, not a general Swift parser."""
    return re.sub(r'/\*.*?\*/|//[^\n]*|"(?:\\.|[^"\\])*"', '', text,
                  flags=re.S)


class DynamicMainChineseTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.entries = {e['file']: e for e in F['files']}
        cls.raw = {name: (ROOT / name).read_bytes() for name in cls.entries}
        # Only the separately pinned retry view tail was added after localization.
        # Verify the whole current file, marker, prefix and exact restored bytes.
        data = (ROOT / 'scripts/fixtures/retry_official_ui_20270101.delta.json').read_bytes()
        assert sha(data) == '5e2a7447fad913576f60af40484ca73ea93d11f522f0665da3447bf9a7dc2411'
        retry = json.loads(data)
        name = 'src/ios/Views/Chat/AIChatView.swift'
        assert retry['path'] == name and sha(cls.raw[name]) == retry['after_sha256']
        prefix, marker, tail = cls.raw[name].partition(retry['marker'].encode())
        assert marker and sha(prefix) == retry['prefix_sha256'] and marker + tail == retry['after_tail'].encode()
        cls.raw[name] = prefix + retry['before_tail'].encode()
        assert sha(cls.raw[name]) == retry['before_sha256'] == cls.entries[name]['after_sha256']
        cls.old = {name: projected_before(data, cls.entries[name])
                   for name, data in cls.raw.items()}
        cls.current = {name: data.decode('utf-8') for name, data in cls.raw.items()}
        cls.before = {name: data.decode('utf-8') for name, data in cls.old.items()}
        cls.rows = [r for e in F['files'] for r in e['replacements']]
        cls.catalog = json.loads((ROOT / 'src/ios/Localizable.xcstrings').read_text())['strings']

    def test_exact_scope_and_all_29_recorded_substitutions(self):
        self.assertEqual(set(self.entries), set(EXPECTED_FILES))
        self.assertEqual(set(F['scope']), set(EXPECTED_FILES))
        self.assertEqual(len(self.rows), 29)
        self.assertEqual(len({r['id'] for r in self.rows}), 29)
        for name, entry in self.entries.items():
            with self.subTest(file=name):
                self.assertEqual(len(entry['replacements']), EXPECTED_FILES[name])
                self.assertEqual(sha(self.raw[name]), entry['after_sha256'])
                before = self.before[name]
                for r in entry['replacements']:
                    self.assertEqual(r['file'], name)
                    self.assertEqual(before.count(r['old_string']), 1, r['id'])
                    before = before.replace(r['old_string'], r['new_string'], 1)
                    self.assertEqual(self.current[name].count(r['new_string']), 1, r['id'])
                    self.assertNotIn(r['old_string'], self.current[name], r['id'])
                self.assertEqual(before.encode(), self.raw[name])

    def test_byte_exact_inverse_and_no_other_business_source_changes(self):
        for name, entry in self.entries.items():
            with self.subTest(file=name):
                self.assertEqual(sha(self.old[name]), entry['before_sha256'])
                self.assertNotEqual(self.old[name], self.raw[name])
                self.assertEqual(projected_before(self.old[name], entry), self.old[name])

    def test_projection_does_not_hide_unapproved_source_or_fixture_mutations(self):
        for name, entry in self.entries.items():
            source = self.raw[name]
            variants = [source + b'\n', b' ' + source, source.replace(b'\n', b'\r\n'),
                        source.replace(b'AppLocalizedFormat', b'AppLocalized', 1)]
            for wrong in variants:
                with self.subTest(file=name, mutation=sha(wrong)[:8]):
                    self.assertNotEqual(wrong, source)
                    self.assertEqual(projected_before(wrong, entry), wrong)
                    self.assertNotEqual(sha(wrong), entry['after_sha256'])
            bad = dict(entry, before_sha256='0' * 64)
            with self.assertRaises(ValueError):
                projected_before(source, bad)

    def test_existing_helper_real_signature_and_current_language_bundle(self):
        helper = (ROOT / 'src/ios/Shared/AppLocalization.swift').read_bytes()
        self.assertEqual(sha(helper), F['helper_sha256'])
        text = helper.decode()
        self.assertIn('func AppLocalized(_ key: String, comment: StaticString? = nil) -> String {', text)
        self.assertIn('func AppLocalizedFormat(_ key: String, _ args: CVarArg...) -> String {', text)
        self.assertIn('String(format: NSLocalizedString(key, bundle: AppBundle.current, comment: ""),\n           arguments: args)', text)
        self.assertIn('Bundle.main.languageBundle ?? Bundle.main', text)
        for r in self.rows:
            if 'AppLocalizedFormat(' in r['new_string']:
                self.assertNotIn('comment:', r['new_string'])
                self.assertNotIn('String(localized:', r['new_string'])

    def test_all_28_format_signatures_argument_types_order_and_single_evaluation(self):
        count = 0
        for r in self.rows:
            if 'AppLocalizedFormat(' not in r['new_string']:
                continue
            count += 1
            with self.subTest(id=r['id']):
                key, args = format_call(r['new_string'])
                self.assertEqual(r['keys'], [key])
                sig = signature(key)
                old_args = original_values(r['old_string'])
                self.assertEqual(len(args), len(sig))
                self.assertEqual(len(args), len(old_args))
                for arg, old, (_, kind) in zip(args, old_args, sig):
                    self.assertEqual(arg, 'Int64(' + old + ')' if kind == 'lld' else old)
                    self.assertEqual(args.count(arg), old_args.count(old))
                self.assertNotIn('\\(', key)
        self.assertEqual(count, 28)

    def test_25_relevant_catalog_keys_have_translated_chinese_and_matching_signatures(self):
        keys = {k for r in self.rows for k in r['keys']}
        self.assertEqual(len(keys), 25)
        for key in keys:
            with self.subTest(key=key):
                unit = self.catalog[key]['localizations']['zh-Hans']['stringUnit']
                self.assertEqual(unit['state'], 'translated')
                self.assertRegex(unit['value'], r'[\u3400-\u9fff]')
                self.assertEqual(signature(key), signature(unit['value']))
        self.assertEqual(self.catalog['FB']['localizations']['zh-Hans']['stringUnit']['value'], '回退')
        self.assertEqual(self.catalog['LB']['localizations']['zh-Hans']['stringUnit']['value'], '均衡')

    def test_numeric_and_text_argument_source_type_evidence(self):
        content = self.current['src/ios/Views/ContentView.swift']
        chat = self.current['src/ios/Views/Chat/AIChatView.swift']
        picker = self.current['src/ios/Views/Providers/UnifiedModelPicker.swift']
        backup = self.current['src/ios/Views/Settings/BackupSettingsView.swift']
        for source in ['exportProgress: (done: Int, total: Int)?',
                       'let sessionCount = ids.count', 'var totalMarked = 0',
                       'let seconds = Int(now.timeIntervalSince(date))',
                       'let mins = seconds / 60', 'let hrs = seconds / 3600']:
            self.assertIn(source, content)
        self.assertIn('missingMinisFileName: String?', chat)
        self.assertIn('let onImport: (String) -> String?', chat)
        self.assertIn('let modelName = display.displayName(for: vm.sessionId)', chat)
        store = (ROOT / 'src/ios/Agent/Chat/ChatStore.swift').read_text()
        self.assertIn('func forceSyncSession(_ sessionId: String) -> Int', store)
        self.assertIn('case applied(pulledFromCloud: Int, localDeleted: Int)', store)
        self.assertIn('case failed(String)', store)
        auth = (ROOT / 'src/ios/Agent/Session/SessionLockStore.swift').read_text()
        self.assertIn('static var biometryDisplayName: String', auth)
        display = (ROOT / 'src/ios/Views/Providers/SessionModelPicker.swift').read_text()
        self.assertIn('func displayName(for sessionId: String?) -> String', display)
        group = (ROOT / 'src/ios/Providers/ModelGroup.swift').read_text()
        self.assertIn('var name: String', group)
        for source in ['let available = availableMemberEntryIds(group).count',
                       'let total = group.memberEntryIds.count', 'item.entries.count']:
            self.assertIn(source, picker)
        for source in ['let sent = ByteCountFormatter.string(fromByteCount: d.bytesSent, countStyle: .file)',
                       'let total = ByteCountFormatter.string(fromByteCount: d.totalBytes, countStyle: .file)',
                       'let elapsed = BackupTransferStatus.durationText(d.elapsed)',
                       'let rate = BackupTransferStatus.rateText(d.bytesPerSecond)']:
            self.assertIn(source, backup)
        transfer = (ROOT / 'src/ios/Agent/Backup/BackupTransferStatus.swift').read_text()
        self.assertIn('static func durationText(_ seconds: TimeInterval) -> String', transfer)
        self.assertIn('static func rateText(_ bytesPerSecond: Double) -> String', transfer)

    def test_return_context_delimiters_and_voiceover_comments_unchanged(self):
        def span(text, name):
            start = text.index(name + '(')
            i, depth, quoted = start + len(name) + 1, 1, False
            while depth:
                ch = text[i]
                if ch == '\\' and quoted:
                    i += 2
                    continue
                if ch == '"':
                    quoted = not quoted
                elif not quoted:
                    if ch == '(':
                        depth += 1
                    elif ch == ')':
                        depth -= 1
                i += 1
            return start, i
        comments = []
        for r in self.rows:
            if 'AppLocalizedFormat(' not in r['new_string']:
                continue
            old, new = r['old_string'], r['new_string']
            a, b = span(old, 'AppLocalized')
            c, d = span(new, 'AppLocalizedFormat')
            old_shell = old[:a] + '__LOCALIZED_STRING__' + old[b:]
            new_shell = new[:c] + '__LOCALIZED_STRING__' + new[d:]
            new_shell = re.sub(r' /\* VoiceOver value: .*? \*/', '', new_shell)
            self.assertEqual(old_shell, new_shell, r['id'])
            for comment in re.findall(r'comment: "([^"]+)"', old):
                comments.append(comment)
                self.assertIn('/* ' + comment + ' */', new)
        self.assertEqual(len(comments), 4)
        self.assertEqual(len(set(comments)), 4)

    def test_adjacent_business_guards_cancel_cleanup_and_all_existing_logic_are_preserved(self):
        guards = {
            'src/ios/Views/ContentView.swift': [
                'if let p = exportProgress, p.total > 0 {',
                'if cachedLockLabelKey == key, let cached = cachedLockLabel {',
                'defer { lockLabelLock.unlock() }',
                'let ok = await BiometricAuth.authenticate(reason: reason)',
                'if ok { SessionLockStore.shared.unlockPermanently(sid) }',
                'if singleSession == nil {', 'selectedIds.removeAll()',
                'case .cloudEmpty:', 'refreshSessionList()',
                'try? await Task.sleep(nanoseconds: 4_000_000_000)',
                'if seconds < 60 {', '} else if seconds < 3600 {',
                'return AppLocalized("Yesterday")'],
            'src/ios/Views/Chat/AIChatView.swift': [
                'Button(AppLocalized("OK"), role: .cancel) { missingMinisFileName = nil }',
                'guard let sid = vm.sessionId, !isForcePulling else { return }',
                'reason: "forcePull-tick1"', 'reason: "forcePull-tick2"',
                'case .cloudEmpty:', 'isForcePulling = false',
                '.accessibilityElement(children: .ignore)',
                '.accessibilityAddTraits(.isButton)',
                'if let label = onImport(item.json) {',
                'onAttach(item)', 'onCancel: {',
                'try? FileManager.default.removeItem(at: item.fileURL)',
                '.interactiveDismissDisabled(item.staged != nil)'],
            'src/ios/Views/Providers/UnifiedModelPicker.swift': [
                'if group.memberEntryIds.isEmpty {', 'if available == total {',
                '} else if available == 0 {', 'sessionCredentials?.scope != scope',
                'UIPasteboard.general.string = "group:\\(group.id)"',
                'UIPasteboard.general.string = "entry:\\(entry.compositeKey)"',
                'guard !disabled else { return }', 'guard !disabled, !unlisted else { return }',
                'config.onSelect?(entry)', 'dismissIfNeeded()',
                'if isCollapsed && item.entries.count > 1 {',
                '.font(.system(size: 9, weight: .medium, design: .rounded))',
                '.clipShape(Capsule())'],
            'src/ios/Views/Settings/BackupSettingsView.swift': [
                'if d.finishedAt != nil {', 'if let remaining = d.remaining {',
                'private func transferDetail(_ d: BackupTransferStatus.Destination) -> String {',
                'guard !runController.isRunning, r.status == .failed,'],
        }
        for name, markers in guards.items():
            for marker in markers:
                with self.subTest(file=name, marker=marker):
                    self.assertIn(marker, self.before[name])
                    self.assertEqual(self.before[name].count(marker), self.current[name].count(marker))
        for name in self.entries:
            self.assertEqual(self.old[name], projected_before(self.raw[name], self.entries[name]))

    def test_approved_compaction_navigation_is_preserved_and_not_projected_away(self):
        name = 'src/ios/Views/ContentView.swift'
        for marker in ['// [T-compact-settings-single-entry]',
                       'NavigationLink(destination: AutoContextCompactionSettingsView()) {',
                       'Text("Auto Context Compression Settings")',
                       'Text("Configure automatic context compression, the token budget, and provider turn limits in one place.")']:
            self.assertIn(marker, self.before[name])
            self.assertEqual(self.before[name].count(marker), self.current[name].count(marker))
        self.assertNotIn('@AppStorage(AutoCompactionPreferences.enabledKey) private var autoCompactOnThreshold', self.before[name])

    def test_no_same_kind_interpolation_left_and_badge_selection_is_unchanged(self):
        for name, text in self.current.items():
            calls = re.findall(r'AppLocalized\s*\(\s*"((?:\\.|[^"\\])*)"', text)
            self.assertEqual([call for call in calls if '\\(' in call], [], name)
        picker = self.current['src/ios/Views/Providers/UnifiedModelPicker.swift']
        self.assertIn('Text(strategy == .fallback ? AppLocalized("FB") : AppLocalized("LB"))', picker)
        self.assertIn('Image(systemName: strategy == .fallback ? "arrow.down.circle" : "arrow.triangle.branch")', picker)
        # No branches, tasks, preference writes or availability checks are added
        # by any proposal; only the localized String-producing call changes.
        for r in self.rows:
            if 'AppLocalizedFormat(' in r['new_string']:
                self.assertEqual(Counter(re.findall(r'\b(?:if|else|return|Task|await)\b', comments_and_strings_removed(r['old_string']))),
                                 Counter(re.findall(r'\b(?:if|else|return|Task|await)\b', comments_and_strings_removed(r['new_string']))))


if __name__ == '__main__':
    unittest.main(verbosity=2)
