#!/usr/bin/env python3
"""Run the actual retry entry and ProviderTurnRun in offline Swift 5 and 6.

Only app-boundary dependencies are faked; Python never simulates retries or
recovery budgets. No HTTP, model, device, git, iOS build or CI calls.
Missing swiftc always reports NATIVE NOTRUN and exits 1, including without
--require-native. --emit-harness works before that check.
"""
import argparse
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
FALLBACK = ROOT / 'src/ios/Agent/Chat/AIChatViewModel+Fallback.swift'
ENGINE = ROOT / 'src/ios/Providers/ProviderTurnCompaction.swift'
FIXTURE = ROOT / 'scripts/fixtures/turn_retry_entry_20261212.swift'


def declaration(text, signature):
    """Extract a complete declaration unchanged, including nested closures.

    Current selected declarations use ordinary Swift strings. Skip comments,
    quoted strings and escaped quotes; reject missing/ambiguous declarations.
    """
    assert text.count(signature) == 1, 'ambiguous/missing declaration: ' + signature
    start = text.index(signature)
    opening = text.index('{', start)
    depth, comment_depth, index, state = 0, 0, opening, 'code'
    while index < len(text):
        char, pair = text[index], text[index:index + 2]
        if state == 'line':
            if char == '\n':
                state = 'code'
        elif state == 'comment':
            if pair == '/*':
                comment_depth += 1
                index += 1
            elif pair == '*/':
                comment_depth -= 1
                index += 1
                if not comment_depth:
                    state = 'code'
        elif state == 'string':
            if char == '\\':
                index += 1
            elif char == '"':
                state = 'code'
        elif pair == '//':
            state = 'line'
            index += 1
        elif pair == '/*':
            state, comment_depth = 'comment', 1
            index += 1
        elif char == '"':
            state = 'string'
        elif char == '{':
            depth += 1
        elif char == '}':
            depth -= 1
            if depth == 0:
                return text[start:index + 1]
        index += 1
    raise AssertionError('unterminated declaration: ' + signature)


def extract(fallback, engine):
    return {
        'OWNER': declaration(fallback, '    private func checkTurnOwner('),
        'RETRY_CHECK': declaration(fallback, '    private func checkTurnRetry('),
        'ENTRY': declaration(fallback, '    func streamWithAutoRetry('),
        'TASK_BUDGET': declaration(engine, 'final class ProviderTurnTaskBudget:'),
        'RUN': declaration(engine, 'final class ProviderTurnRun:'),
        'REQUEST': declaration(engine, 'final class ProviderTurnContinuationRequest:'),
        'REJECTION': declaration(engine, 'struct ProviderTurnLimitRejection:'),
    }


def harness(fallback, engine, fixture):
    fragments = extract(fallback, engine)
    source = fixture
    for name, value in fragments.items():
        marker = '/* ACTUAL_' + name + ' */'
        assert source.count(marker) == 1, 'missing/duplicate marker: ' + marker
        source = source.replace(marker, value)
    assert '/* ACTUAL_' not in source
    # Byte-identical fragments: no replacement of checks, sleeps, TaskLocal,
    # errors, beginStream or recovery state. These are extraction checks only.
    assert all(value in source for value in fragments.values())
    return source, fragments


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--require-native', action='store_true',
                        help='explicit native requirement (missing compiler always fails)')
    parser.add_argument('--emit-harness', type=Path)
    args = parser.parse_args()
    texts = {path: path.read_text() for path in (FALLBACK, ENGINE, FIXTURE)}
    source, fragments = harness(texts[FALLBACK], texts[ENGINE], texts[FIXTURE])
    print(json.dumps({
        'extraction_only': True,
        'source_sha256': {str(path.relative_to(ROOT)): hashlib.sha256(text.encode()).hexdigest()
                          for path, text in texts.items()},
        'unchanged_fragments': {name: {'lines': len(value.splitlines()),
                                      'sha256': hashlib.sha256(value.encode()).hexdigest()}
                                for name, value in fragments.items()},
        'runtime_proof': 'requires both native executions below',
    }, indent=2), flush=True)
    if args.emit_harness:
        args.emit_harness.parent.mkdir(parents=True, exist_ok=True)
        args.emit_harness.write_text(source)
    compiler = shutil.which('swiftc')
    if not compiler:
        print('NATIVE NOTRUN: swiftc unavailable; extraction is NOT runtime proof. exit=1', flush=True)
        return 1
    with tempfile.TemporaryDirectory(prefix='turn-retry-entry-') as directory:
        work = Path(directory)
        swift, executable = work / 'main.swift', work / 'retry-entry'
        swift.write_text(source)
        for mode in ('5', '6'):
            print('NATIVE BUILD: Swift ' + mode, flush=True)
            subprocess.run([compiler, '-swift-version', mode, '-parse-as-library',
                            str(swift), '-o', str(executable)], check=True, timeout=120)
            subprocess.run([str(executable)], check=True, timeout=60)
            print('NATIVE PASS: Swift ' + mode, flush=True)
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
