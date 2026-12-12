#!/usr/bin/env python3
"""Turn-limit settings source wiring and actual Foundation-only Swift fixture.

Python never models UserDefaults behavior. --require-native (or
V64R_REQUIRE_SWIFT=1) fails when swiftc is absent. Only random isolated suites
are used; no app config, device access, provider traffic, CI or paid requests.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
PROVIDER = ROOT / 'src/ios/Providers/ProviderTurnCompaction.swift'
CONTENT = ROOT / 'src/ios/Views/ContentView.swift'
KEY = 'provider.turn-limit.autoContinue.enabled.v1'
LABEL = '自动处理供应商轮数限制'
FOOTER = ('识别并记住已确认的轮数上限，在接近上限前自动整理历史并续接；成功后保留一条记录。'
          '不会对所有模型统一按100轮处理。普通容量压缩仍按原设置显示。')


def extract_struct(text, signature):
    # These settings blocks contain no quoted/comment braces. Reject ambiguity.
    assert text.count(signature) == 1, 'ambiguous or missing: ' + signature
    start = text.index(signature)
    opening = text.index('{', start)
    depth = 0
    for index in range(opening, len(text)):
        if text[index] == '{':
            depth += 1
        elif text[index] == '}':
            depth -= 1
            if depth == 0:
                return text[start:index + 1]
    raise AssertionError('unterminated: ' + signature)


def source_checks(engine, settings, preference):
    binding = settings.split('    private var turnLimitBinding: Binding<Bool> {', 1)[-1]
    binding = binding.split('    @State private var budgetText', 1)[0]
    new_section = settings.split('Toggle("' + LABEL + '",', 1)[-1].split('\n            Section {', 1)[0]
    write = 'preferences.enabled = value'
    readback = 'turnLimitEnabled = preferences.enabled'
    return {
        'fixed independent v1 key': 'static let enabledKey = "' + KEY + '"' in preference,
        'injectable defaults and immutable stored reference': all(x in preference for x in (
            'private let defaults: UserDefaults', 'init(defaults: UserDefaults = .standard)',
            'self.defaults = defaults')),
        'default false through absent UserDefaults bool': 'get { defaults.bool(forKey: Self.enabledKey) }' in preference,
        'nonmutating setter persists only this key': 'nonmutating set { defaults.set(newValue, forKey: Self.enabledKey) }' in preference,
        'preference inserted before existing error type': engine.index(preference) < engine.index('struct ProviderTurnLimitRejection:'),
        'settings AppStorage starts off on its own key': '@AppStorage(ProviderTurnLimitPreferences.enabledKey) private var turnLimitEnabled = false' in settings,
        'toggle bound to persistence and readback': ('Toggle("' + LABEL + '", isOn: turnLimitBinding)' in settings
            and 'get: { turnLimitEnabled }' in binding and 'let preferences = ProviderTurnLimitPreferences()' in binding
            and write in binding and readback in binding and binding.index(write) < binding.index(readback)),
        'separate section and required exact explanation': all(x in new_section for x in (
            'header: { Text("供应商轮数限制") } footer:', 'Text("' + FOOTER + '")')),
        'no capacity/turn interlock': ('AutoCompactionPreferences' not in binding
            and not re.search(r'\.disabled\([^\n]*(?:turnLimit|\benabled\b)', settings)
            and '.onChange(of: turnLimitEnabled)' not in settings),
        'old toggle and old binding retained': all(x in settings for x in (
            '@AppStorage(AutoCompactionPreferences.enabledKey) private var enabled = false',
            'Toggle("Auto Context Compression", isOn: $enabled)',
            'Picker("上限", selection: windowPresetBinding)',
            'TextField("Token Budget", text: $budgetText)',
            'preferences.budgetTokens = value == 0 ? AutoCompactionBudget.defaultTokens : value',
            '.onChange(of: budgetText) { _ in saved = false }',
            'Button("Save Budget")', '}.disabled(parsedBudget == nil)',
            'String(Int(Double(value) * 0.85))')),
        'no writes when merely constructing preference': 'defaults.set(' not in preference.split('var enabled:', 1)[0],
    }


def fixture(preference):
    return 'import Foundation\n\n' + preference + '\n\n' + NATIVE_FIXTURE


NATIVE_FIXTURE = r'''
@main
struct TurnLimitPreferencesFixture {
    static func require(_ condition: @autoclosure () -> Bool, _ name: String) {
        precondition(condition(), name)
        print("PASS: " + name)
    }

    static func main() {
        let prefix = "OpenMinis.TurnLimitPreferencesFixture." + UUID().uuidString
        let suiteA = prefix + ".a"
        let suiteB = prefix + ".b"
        guard let a = UserDefaults(suiteName: suiteA),
              let b = UserDefaults(suiteName: suiteB) else {
            fatalError("isolated UserDefaults unavailable")
        }
        defer {
            a.removePersistentDomain(forName: suiteA)
            b.removePersistentDomain(forName: suiteB)
        }
        let key = ProviderTurnLimitPreferences.enabledKey
        // Never instantiate production preferences with .standard in this fixture.
        let prefsA = ProviderTurnLimitPreferences(defaults: a)
        let prefsB = ProviderTurnLimitPreferences(defaults: b)
        let before = a.persistentDomain(forName: suiteA) ?? [:]
        require(a.object(forKey: key) == nil, "isolated suite starts unset")
        require(!prefsA.enabled, "absent setting defaults off")
        let after = a.persistentDomain(forName: suiteA) ?? [:]
        require(NSDictionary(dictionary: before).isEqual(to: after), "construction and read never persist default")

        a.set("capacity-sentinel", forKey: "fixture.unrelated.capacity")
        // A let value must compile with both Swift 5 and Swift 6: nonmutating API.
        prefsA.enabled = true
        require(prefsA.enabled, "same preference reads back enabled")
        require(a.bool(forKey: key), "raw UserDefaults reads back enabled")
        require(ProviderTurnLimitPreferences(defaults: a).enabled, "recreated preference reads enabled")
        guard let reopened = UserDefaults(suiteName: suiteA) else {
            fatalError("cannot reopen isolated suite")
        }
        require(ProviderTurnLimitPreferences(defaults: reopened).enabled, "reopened store reads enabled")
        require(!prefsB.enabled && b.object(forKey: key) == nil, "injected suites stay independent")
        require(a.string(forKey: "fixture.unrelated.capacity") == "capacity-sentinel", "unrelated value preserved")

        prefsA.enabled = false
        require(!prefsA.enabled, "same preference reads back disabled")
        require(!ProviderTurnLimitPreferences(defaults: reopened).enabled, "reopened store reads disabled")
        require(a.object(forKey: key) != nil, "disabled value is saved explicitly")
        let stored = a.persistentDomain(forName: suiteA) ?? [:]
        require(Set(stored.keys) == Set([key, "fixture.unrelated.capacity"]), "writes touch only the dedicated key")
        prefsB.enabled = true
        require(!prefsA.enabled && prefsB.enabled, "second injected suite toggles independently")
        print("NATIVE PASS: actual production ProviderTurnLimitPreferences")
    }
}
'''


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--require-native', action='store_true')
    parser.add_argument('--emit-harness', type=Path)
    parser.add_argument('--report-json', type=Path)
    args = parser.parse_args()
    engine = PROVIDER.read_text()
    preference = extract_struct(engine, 'struct ProviderTurnLimitPreferences {')
    settings = extract_struct(CONTENT.read_text(), 'private struct AutoContextCompactionSettingsView: View {')
    checks = source_checks(engine, settings, preference)
    source = fixture(preference)
    report = {
        'source_contracts': checks,
        'fixture_sha256': hashlib.sha256(source.encode()).hexdigest(),
        'production_preference_sha256': hashlib.sha256(preference.encode()).hexdigest(),
        'native': {'status': 'NOTRUN', 'modes': []},
    }
    if args.emit_harness:
        args.emit_harness.parent.mkdir(parents=True, exist_ok=True)
        args.emit_harness.write_text(source)
    result = 0
    if not all(checks.values()):
        result = 1
        report['native']['reason'] = 'source contract failed'
    else:
        compiler = shutil.which('swiftc')
        if not compiler:
            report['native']['reason'] = 'swiftc unavailable; source checks are not runtime proof'
            result = 1 if args.require_native or os.environ.get('V64R_REQUIRE_SWIFT') == '1' else 0
        else:
            with tempfile.TemporaryDirectory(prefix='minis-turn-limit-preferences-') as directory:
                work = Path(directory)
                (work / 'main.swift').write_text(source)
                for mode in ('5', '6'):
                    mode_report = {'swift_version': mode}
                    report['native']['modes'].append(mode_report)
                    build = subprocess.run([
                        compiler, '-swift-version', mode, '-parse-as-library',
                        str(work / 'main.swift'), '-o', str(work / 'fixture'),
                    ], capture_output=True, text=True, timeout=120)
                    mode_report.update({'compile_exit': build.returncode,
                                        'compile_stdout': build.stdout, 'compile_stderr': build.stderr})
                    if build.returncode:
                        result = 1
                        break
                    run = subprocess.run([str(work / 'fixture')], capture_output=True, text=True, timeout=60)
                    mode_report.update({'run_exit': run.returncode, 'run_stdout': run.stdout,
                                        'run_stderr': run.stderr})
                    if run.returncode:
                        result = 1
                        break
                report['native']['status'] = 'PASS' if result == 0 else 'FAIL'
    report['exit_code'] = result
    encoded = json.dumps(report, ensure_ascii=False, indent=2)
    print(encoded)
    if args.report_json:
        args.report_json.parent.mkdir(parents=True, exist_ok=True)
        args.report_json.write_text(encoded + '\n')
    return result


if __name__ == '__main__':
    raise SystemExit(main())
