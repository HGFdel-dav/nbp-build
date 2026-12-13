#!/usr/bin/env python3
"""Apple-only native gate; compiles REAL app paths plus the three original fixtures.
No Swift implementation is duplicated. Only Markdown node declarations (before
MarkdownContent/cmark) are sliced from production. Missing compiler => NOTRUN/2,
never a successful skip. --self-test uses fake tools, NOT a native Swift claim.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
IOS = ROOT / 'src/ios'
BASE = IOS / 'MinisTests/Standalone'
SPECS = {
    'dotenv': ('EnvVarImportTests.swift', ['Shared/EnvVarImport.swift'], 'dotenv-cases.json', 26, 38),
    'export': ('EnvVarExportTests.swift', ['Shared/EnvVarImport.swift', 'Shared/EnvVarExport.swift'], 'export-cases.json', 12, 42),
    'search': ('ChatSearchEngineTests.swift', ['Agent/Chat/ChatSearchEngine.swift', 'Agent/Chat/ChatSearchMarkdownText.swift'], None, 48, 48),
}


def fixture_text(name):
    path = BASE / SPECS[name][0]
    text = path.read_text()
    parts = text.split('let tests = #"""\n')
    if len(parts) != 2 or parts[1].count('\n"""#') != 1:
        raise AssertionError('fixture raw delimiter changed: ' + str(path))
    # Keep callers and the synchronous assertion counters on the same actor
    # in both language modes. Leave the actual fixture statements unchanged.
    body = parts[1].split('\n"""#', 1)[0].removeprefix('import Foundation\n')
    return ('import Foundation\n@main enum FixtureMain {\n'
            '    @MainActor static func main() {\n' + body + '\n    }\n}\n')


def validate(name, output):
    """Receipt numbers are backed by fixed vector counts and per-fixture counters."""
    _, _, vector, count, assertions = SPECS[name]
    if any(token in output for token in ('❌', 'RESULT FAIL')):
        raise AssertionError(name + ': explicit failed check')
    receipt = re.findall(r'^NATIVE_RECEIPT ' + name + r' (\d+) (\d+) (\d+)$', output, re.M)
    if receipt != [(str(count), str(assertions), '0')]:
        raise AssertionError(name + ': missing/duplicate/wrong receipt: ' + repr(receipt))
    if name == 'search':
        results = [line for line in output.splitlines() if line.startswith('RESULT')]
        if len(results) != 48 or not all(line.startswith('RESULT pass ') for line in results):
            raise AssertionError('search: did not run exactly 48 passing cases')
        if len(set(results)) != 48:
            raise AssertionError('search: duplicated behavioral results')
        if re.findall(r'^NATIVE_WIRING (\d+) (\d+)$', output, re.M) != [('12', '0')]:
            raise AssertionError('search: incomplete legacy wiring assertions')
        if len(re.findall(r'^WIRING pass ', output, re.M)) != 12 or 'WIRING FAIL ' in output:
            raise AssertionError('search: failed wiring assertions')
    else:
        expected = json.loads((ROOT / 'src/shared/envvars' / vector).read_text())['cases']
        if len(expected) != count:
            raise AssertionError(name + ': vector count changed')
        for case in expected:
            if len(re.findall(r'^  ✅ ' + re.escape(case['name']) + r'(?: \(fileError [^\n]*\))?$', output, re.M)) != 1:
                raise AssertionError(name + ': missing vector result: ' + case['name'])
        if re.findall(r'^(\d+) passed, (\d+) failed$', output, re.M) != [(str(assertions), '0')]:
            raise AssertionError(name + ': incomplete assertions')


def invoke(command, log, timeout):
    try:
        p = subprocess.run(command, capture_output=True, text=True, timeout=timeout)
    except (OSError, subprocess.TimeoutExpired) as error:
        log.write_text('PROCESS ERROR ' + type(error).__name__ + '\n')
        raise RuntimeError('process did not complete: ' + str(log)) from error
    log.write_text('COMMAND ' + json.dumps([str(x) for x in command]) + '\n' + p.stdout + p.stderr + '\nEXIT ' + str(p.returncode) + '\n')
    if p.returncode != 0:
        raise RuntimeError('process exit ' + str(p.returncode) + ': ' + str(log))
    return p.stdout + p.stderr


def run_suite(compiler, versions, logs, fixtures=None):
    logs.mkdir(parents=True, exist_ok=True)
    version = invoke([compiler, '--version'], logs / 'toolchain.log', 30)
    if 'Swift version' not in version:
        raise AssertionError('unrecognized Swift compiler version')
    rows = []
    with tempfile.TemporaryDirectory(prefix='official116-native-') as tmp:
        tmp = Path(tmp)
        for version in versions:
            for name in (fixtures or list(SPECS)):
                _, production, vector, _, _ = SPECS[name]
                work = tmp / ('swift' + version + '-' + name)
                work.mkdir()
                main = work / 'main.swift'
                main.write_text(fixture_text(name))
                files = [str(IOS / path) for path in production]
                if name == 'search':
                    parser = (IOS / 'Agent/Markdown/MinisMarkdownParser.swift').read_text()
                    if parser.count('// MARK: - MarkdownContent') != 1:
                        raise AssertionError('Markdown node declaration boundary changed')
                    nodes = parser.split('// MARK: - MarkdownContent', 1)[0]
                    nodes = '\n'.join(x for x in nodes.splitlines() if not x.startswith('import cmark'))
                    nodefile = work / 'nodes.swift'
                    nodefile.write_text(nodes)
                    files.append(str(nodefile))
                binary = work / name
                label = 'swift' + version + '-' + name
                invoke([compiler, '-swift-version', version, '-parse-as-library'] + files + [str(main), '-o', str(binary)], logs / (label + '-compile.log'), 180)
                if not binary.is_file() or not os.access(binary, os.X_OK):
                    raise AssertionError('compiler exited zero without executable: ' + name)
                argv = [str(binary)]
                if vector:
                    argv.append(str(ROOT / 'src/shared/envvars' / vector))
                else:
                    argv.append(str(IOS))
                output = invoke(argv, logs / (label + '-run.log'), 90)
                validate(name, output)
                rows.append({'fixture': name, 'swift_version': version, 'status': 'PASS'})
    return rows


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('--require-native', action='store_true', help='required explicit Apple-native gate; missing tools are always nonzero')
    ap.add_argument('--swift-versions', nargs='+', choices=['5', '6'], default=['5', '6'])
    ap.add_argument('--logs', type=Path)
    ap.add_argument('--result', type=Path, help='durable JSON receipt (including NOTRUN/failure); logs default beside this file')
    ap.add_argument('--fixtures', nargs='+', choices=list(SPECS), default=list(SPECS), help='standalone delegator subset; CI must use the full default')
    ap.add_argument('--self-test', action='store_true', help='fake-tool protocol failure tests only; no real compiler invoked')
    args = ap.parse_args()
    if args.self_test:
        from test_official_native_runner_20261213 import self_test
        return self_test()
    def emit_result(result):
        if args.result:
            args.result.parent.mkdir(parents=True, exist_ok=True)
            args.result.write_text(json.dumps(result, indent=2) + '\n')
    if not args.require_native:
        emit_result({'status': 'ERROR', 'error': '--require-native required', 'exit_code': 2})
        print('ERROR: use --require-native (no implicit success/skip mode)')
        return 2
    compiler = shutil.which('swiftc')
    if platform.system() != 'Darwin' or not compiler:
        emit_result({'status': 'NATIVE_NOTRUN', 'reason': 'Apple host and swiftc required', 'exit_code': 2})
        print('NATIVE_NOTRUN: Apple host and swiftc required; no install or fallback')
        return 2
    def run(logs):
        result = {'status': 'FAIL', 'kind': 'REAL_APP_SOURCES_NATIVE_SWIFT', 'rows': []}
        try:
            result['rows'] = run_suite(compiler, list(dict.fromkeys(args.swift_versions)), logs, list(dict.fromkeys(args.fixtures)))
            result['status'] = 'PASS'
        except (AssertionError, RuntimeError, OSError, ValueError) as error:
            result['error'] = str(error)
        result['production_hashes'] = {p: hashlib.sha256((IOS / p).read_bytes()).hexdigest() for spec in SPECS.values() for p in spec[1]}
        (logs / 'RESULT.json').write_text(json.dumps(result, indent=2) + '\n')
        emit_result(result)
        print(json.dumps(result, indent=2))
        return 0 if result['status'] == 'PASS' else 1
    if args.logs or args.result:
        logs = args.logs or args.result.parent / (args.result.stem + '-logs')
        logs.mkdir(parents=True, exist_ok=True)
        return run(logs)
    with tempfile.TemporaryDirectory(prefix='official116-native-logs-') as tmp:
        return run(Path(tmp))


if __name__ == '__main__':
    sys.exit(main())
