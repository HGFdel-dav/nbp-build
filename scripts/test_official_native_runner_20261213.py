#!/usr/bin/env python3
"""Fake compiler/fixture failure protocol tests; no real Swift execution claim."""
import ast
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def self_test():
    import test_official116_native_20261213 as gate
    failures = []
    def check(label, cond):
        print(('PASS ' if cond else 'FAIL ') + label)
        if not cond:
            failures.append(label)
    # Construct only protocol receipts, never copies of Swift implementations.
    outputs = {}
    for name, (_, _, vector, count, checks) in gate.SPECS.items():
        if vector:
            cases = json.loads((gate.ROOT / 'src/shared/envvars' / vector).read_text())['cases']
            text = '\n'.join('  ✅ ' + case['name'] for case in cases) + '\n'
            text += f'{checks} passed, 0 failed\n'
        else:
            text = ''.join(f'RESULT pass case-{i}\n' for i in range(48))
            text += ''.join(f'WIRING pass check-{i}\n' for i in range(12)) + 'NATIVE_WIRING 12 0\n'
        outputs[name] = text + f'NATIVE_RECEIPT {name} {count} {checks} 0\n'
        gate.validate(name, outputs[name])
        check('synthetic receipt protocol accepts complete ' + name, True)
        for label, bad in [
            ('missing receipt', text),
            ('false count', outputs[name].replace(f'{count} {checks} 0', f'{count-1} {checks} 0')),
            ('duplicate receipt', outputs[name] + outputs[name].splitlines()[-1] + '\n'),
            ('failure marker', outputs[name] + '❌ deliberate\n'),
            ('omitted case', '\n'.join(outputs[name].splitlines()[1:]) + '\n'),
        ]:
            rejected = False
            try:
                gate.validate(name, bad)
            except AssertionError:
                rejected = True
            check('reject ' + name + ' ' + label, rejected)
    # A fake swiftc writes an executable with a chosen canned receipt. This
    # tests subprocess propagation/count checks only, not compiler correctness.
    with tempfile.TemporaryDirectory(prefix='official116-fake-tools-') as tmp:
        tmp = Path(tmp)
        payloads = tmp / 'payloads'
        payloads.write_text(json.dumps(outputs))
        fake = tmp / 'swiftc'
        program = '''#!%s
import json, os, pathlib, sys
if '--version' in sys.argv:
    print('Swift version FAKE PROTOCOL ONLY'); sys.exit(0)
mode = %r
if mode == 'compile-error': sys.exit(17)
if mode == 'no-binary': sys.exit(0)
args = sys.argv[1:]
assert '-swift-version' in args and args[args.index('-swift-version')+1] in ('5','6')
assert any(x.endswith('EnvVarImport.swift') for x in args) or any(x.endswith('ChatSearchEngine.swift') for x in args)
assert any(x.endswith('main.swift') for x in args)
assert '-parse-as-library' in args
entry = pathlib.Path(next(x for x in args if x.endswith('main.swift'))).read_text()
assert entry.count('import Foundation') == 1
assert entry.startswith('import Foundation\\n@main enum FixtureMain {\\n    @MainActor static func main() {\\n')
assert entry.endswith('\\n    }\\n}\\n') and '@MainActor func check(' in entry
binary = pathlib.Path(args[args.index('-o')+1])
outputs = json.loads(pathlib.Path(%r).read_text())
output = outputs[binary.name]
if mode == 'wrong-count': output = output.replace('NATIVE_RECEIPT', 'BAD_RECEIPT')
if mode == 'missing-case': output = '\\n'.join(output.splitlines()[1:])+'\\n'
if mode == 'FAIL-line': output += '❌ deliberate\\n'
script = '#!'+sys.executable+'\\nprint('+repr(output)+',end="")\\nraise SystemExit('+('19' if mode == 'process-error' else '0')+')\\n'
binary.write_text(script); binary.chmod(0o700)
'''
        for mode in ('good', 'compile-error', 'no-binary', 'process-error', 'wrong-count', 'missing-case', 'FAIL-line'):
            fake.write_text(program % (sys.executable, mode, str(payloads)))
            fake.chmod(0o700)
            rejected = False
            try:
                rows = gate.run_suite(str(fake), ['5', '6'], tmp / ('logs-' + mode))
                if mode == 'good':
                    check('fake protocol full Swift5/6 matrix (not native)', len(rows) == 6)
            except (AssertionError, RuntimeError):
                rejected = True
            check('fake compiler mode ' + mode, rejected == (mode != 'good'))
        # Actual CLI missing-compiler branch: no subprocess can use real Swift.
        runner = Path(gate.__file__)
        result = tmp / 'notrun.json'
        env = dict(os.environ, PATH=str(tmp / 'empty-path'))
        p = subprocess.run([sys.executable, str(runner), '--require-native', '--result', str(result)], env=env, capture_output=True, text=True)
        check('missing compiler CLI exits nonzero NATIVE_NOTRUN', p.returncode == 2 and json.loads(result.read_text())['status'] == 'NATIVE_NOTRUN')
    # Validate preserved original old-lowrisk assert AST/scanners and the new
    # approved reader's refusal of old-field, old-locale and unknown-locale edits.
    low = gate.ROOT / 'scripts/test_appstore115_lowrisk_160651.py'
    tree = ast.parse(low.read_text())
    fn = next(x for x in tree.body if isinstance(x, ast.FunctionDef) and x.name == 'approved_locale_projection')
    ns = {'json': json}
    exec(compile(ast.Module(body=[fn], type_ignores=[]), str(low), 'exec'), ns)
    base = {'version':'1.0', 'strings':{'Enabled':{'comment':'old', 'localizations':{'en':{'x':'yes'}}}}}
    current = json.loads(json.dumps(base)); current['strings']['Enabled']['localizations']['ar'] = {'x':'new'}
    check('locale projection strips only new ar', json.loads(ns['approved_locale_projection'](json.dumps(current), json.dumps(base))) == base)
    variants = []
    for label in ('comment', 'old-en', 'unknown-de', 'remove-key', 'metadata'):
        bad = json.loads(json.dumps(current))
        if label == 'comment': bad['strings']['Enabled']['comment'] = 'edited'
        elif label == 'old-en': bad['strings']['Enabled']['localizations']['en']['x'] = 'edited'
        elif label == 'unknown-de': bad['strings']['Enabled']['localizations']['de'] = {'x':'bad'}
        elif label == 'remove-key': del bad['strings']['Enabled']
        else: bad['version'] = '2.0'
        rejected = False
        try: ns['approved_locale_projection'](json.dumps(bad), json.dumps(base))
        except AssertionError: rejected = True
        check('reject locale mutation ' + label, rejected)
    print('SELFTEST ONLY; no Swift compiler/runtime run. Failures:', len(failures))
    return 1 if failures else 0


if __name__ == '__main__':
    sys.exit(self_test())
