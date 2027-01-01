#!/usr/bin/env python3
"""Local source/negative checks: one compaction editor, two navigation routes.
No UserDefaults writes, model requests, phone access or Apple-runtime claim.
"""
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[1]
VIEW = 'src/ios/Views/ContentView.swift'


def region(source, start, end):
    if source.count(start) != 1:
        return ''
    tail = source.split(start, 1)[1]
    return tail.split(end, 1)[0] if end in tail else ''


def navigation_checks(source):
    appearance = region(source, 'private struct AppearanceSettingsView: View {',
                        'private struct InteractivePopGestureDisabler: UIViewRepresentable {')
    detail = region(source, 'private struct AutoContextCompactionSettingsView: View {',
                    '// MARK: - [T-session-photo-icon]')
    main = region(source, '                Section("Agent Runtime") {',
                  '                Section("Storage") {')
    link = ('NavigationLink(destination: AutoContextCompactionSettingsView()) {\n'
            '                    Text("Auto Context Compression Settings")\n'
            '                }')
    return {
        'appearance has one compatible navigation link': bool(appearance) and appearance.count(link) == 1,
        'appearance does not own another compression switch': bool(appearance) and
            not any(s in appearance for s in ('AutoCompactionPreferences', 'autoCompactOnThreshold',
                'Toggle("自动压缩"', 'Toggle("Auto Context Compression"')),
        'appearance navigation does not save or reset settings': link in appearance and
            all(s not in appearance[appearance.index(link):appearance.index(link)+len(link)]
                for s in ('set(', '.onAppear', '.task', 'Binding(', '.enabled =')),
        'original runtime entry still targets the same editor': bool(main) and
            main.count('AutoContextCompactionSettingsView()') == 1,
        'only one full editor implementation exists': source.count(
            'private struct AutoContextCompactionSettingsView: View {') == 1,
        'full editor retains the original opt-in binding and toggle': bool(detail) and
            '@AppStorage(AutoCompactionPreferences.enabledKey) private var enabled = false' in detail and
            detail.count('Toggle("Auto Context Compression", isOn: $enabled)') == 1,
        'provider limit remains a separate preference and binding': all(s in detail for s in (
            '@AppStorage(ProviderTurnLimitPreferences.enabledKey) private var turnLimitEnabled = false',
            'Toggle("自动处理供应商轮数限制", isOn: turnLimitBinding)',
            'preferences.enabled = value', 'turnLimitEnabled = preferences.enabled')),
        'budget input still saves only through original button': all(s in detail for s in (
            '@State private var budgetText = String(AutoCompactionPreferences().budgetTokens)',
            '.onChange(of: budgetText) { _ in saved = false }',
            'Button("Save Budget") {', 'guard let value = parsedBudget else { return }',
            'preferences.budgetTokens = value', '}.disabled(parsedBudget == nil)')),
        'preset and soft-window safeguards remain': all(s in detail for s in (
            'windowPresetBinding', 'preferences.budgetTokens = value == 0 ? AutoCompactionBudget.defaultTokens : value',
            'AutoCompactionBudget.parse(text)', 'Int(Double(value) * 0.85)',
            'This is a soft target, not a larger model window.')),
        'entering or leaving editor does not apply unsaved budget': bool(detail) and
            all(s not in detail for s in ('.onAppear', '.onDisappear', '.task {', '.task(',
                'onDismiss:', 'NotificationCenter', 'removeObject(', 'register(defaults:')),
    }


class NavigationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.source = (ROOT/VIEW).read_text()

    def test_real_source(self):
        checks = navigation_checks(self.source)
        self.assertTrue(all(checks.values()), [k for k,v in checks.items() if not v])

    def test_rejects_wrong_destinations_and_duplicate_editors(self):
        cases = {
            'wrong destination': self.source.replace(
                'NavigationLink(destination: AutoContextCompactionSettingsView())',
                'NavigationLink(destination: EmptyView())', 1),
            'duplicate toggle': self.source.replace('Text("Auto Context Compression Settings")',
                'Toggle("自动压缩", isOn: .constant(true))', 1),
            'lost main route': self.source.replace('                        AutoContextCompactionSettingsView()\n',
                '                        EmptyView()\n', 1),
            'new opt-in key': self.source.replace(
                '@AppStorage(AutoCompactionPreferences.enabledKey) private var enabled = false',
                '@AppStorage("another.switch") private var enabled = false', 1),
            'lost provider control': self.source.replace(
                'Toggle("自动处理供应商轮数限制", isOn: turnLimitBinding)',
                'Text("自动处理供应商轮数限制")', 1),
            'budget reset on entry': self.source.replace(
                '.navigationTitle("Auto Context Compression")',
                '.onAppear { budgetText = "256000" }.navigationTitle("Auto Context Compression")', 1),
            'budget reset on exit': self.source.replace(
                '.navigationTitle("Auto Context Compression")',
                '.onDisappear { budgetText = "256000" }.navigationTitle("Auto Context Compression")', 1),
            'unvalidated save': self.source.replace('guard let value = parsedBudget else { return }',
                'let value = 0', 1),
            'false default changed': self.source.replace(
                '@AppStorage(AutoCompactionPreferences.enabledKey) private var enabled = false',
                '@AppStorage(AutoCompactionPreferences.enabledKey) private var enabled = true', 1),
            'threshold changed': self.source.replace('Int(Double(value) * 0.85)',
                'Int(Double(value) * 0.95)', 1),
        }
        for name, wrong in cases.items():
            with self.subTest(name=name):
                self.assertNotEqual(wrong, self.source)
                self.assertFalse(all(navigation_checks(wrong).values()))


if __name__ == '__main__':
    unittest.main(verbosity=2)
