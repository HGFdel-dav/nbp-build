#!/usr/bin/env python3
"""Exact fixed inverse for 432 OpenAI changes on top of frozen 428 Codex layer.
Old 428/427/425/389 frozen locks stay byte-identical; live behavior guards run separately.
"""
from pathlib import Path
import hashlib, json

ROOT = Path(__file__).resolve().parents[1]
FIXTURE = ROOT / 'scripts/fixtures/batch432_openai.projection.json'
SHA = '68ae46ac3a177cdea3911826447f261c9b3b4401eee9e60d13861bb420bf5da3'
PARENT = 'dbc488a66cea8bfca5b98a98b65c8224cd69e4f5'
PRIOR_SHA = 'af1b72a182e78d8e0808c42baa2e0c8cae61d94183583ee861307abd75c373f4'
PATHS = {'src/ios/Providers/OpenAI/OpenAIProvider.swift', 'src/ios/Providers/OpenAI/OpenAIAgentProvider.swift'}


def sha(text):
    return hashlib.sha256(text.encode('utf-8') if isinstance(text, str) else text).hexdigest()


def fixture():
    raw = FIXTURE.read_bytes()
    assert sha(raw) == SHA, 'Unreviewed batch432_openai frozen fixture'
    data = json.loads(raw)
    assert data['parent'] == PARENT and data['prior_fixture_sha256'] == PRIOR_SHA
    assert set(data['files']) == PATHS
    return data


def project_batch432_openai(path, text):
    from test_error_preservation432_projection import PATHS as ERR_PATHS, project_error_preservation432
    row = fixture()['files'][path]
    if sha(text) == row['prior_sha256']:
        return text
    if path in ERR_PATHS and sha(text) != row['current_sha256']:
        text = project_error_preservation432(path, text)
    original = text
    for after, before in row['hunks']:
        if not after or not before or after == before or text.count(after) != 1:
            raise AssertionError('Approved cumulative hunk must be exact and unique: ' + path + ' (432)')
        text = text.replace(after, before, 1)
    if sha(original) != row['current_sha256'] or sha(text) != row['prior_sha256']:
        raise AssertionError('Approved cumulative hunk must be exact and unique: ' + path + ' (432 full candidate)')
    return text


def main():
    from test_codex_projection_20261214 import fixture as codex_fixture
    from test_error_preservation432_projection import PATHS as ERR_PATHS, main as verify_error_layer, project_error_preservation432
    verify_error_layer()
    codex = codex_fixture()
    rejected = 0
    total_hunks = 0
    for path, row in fixture()['files'].items():
        live = (ROOT / path).read_bytes().decode('utf-8')
        restored = project_batch432_openai(path, live)
        assert sha(restored) == codex['files'][path]['current_sha256'] == row['prior_sha256'], path
        assert project_batch432_openai(path, restored) == restored
        current = project_error_preservation432(path, live) if path in ERR_PATHS else live
        assert sha(current) == row['current_sha256'], path
        assert project_batch432_openai(path, current) == restored
        for sample in (live, current) if live != current else (current,):
            for bad in (sample + '\n// unapproved 432 change\n', sample.replace('\n', '\r\n')):
                try:
                    project_batch432_openai(path, bad)
                except AssertionError:
                    rejected += 1
                else:
                    raise AssertionError('unapproved 432 change accepted: ' + path)
        for after, before in row['hunks']:
            total_hunks += 1
            for alt in (after + after, after + '\n// mutated 432 hunk\n', before):
                mutated = current.replace(after, alt, 1)
                assert mutated != current, '432 hunk mutation was a no-op: ' + path
                if mutated == restored:
                    continue
                try:
                    project_batch432_openai(path, mutated)
                except AssertionError:
                    rejected += 1
                else:
                    raise AssertionError('mutated 432 hunk accepted: ' + path)
    print(f'BATCH432_OPENAI_INVERSE_PASS files=2 hunks={total_hunks} rejected={rejected} old locks unchanged; not runtime proof')


if __name__ == '__main__':
    main()
