#!/usr/bin/env python3
"""Exact fixed inverse of the authorized error-preservation delta on 20a25126.
Frozen 432/428/427/425/389 fixtures remain byte-identical. Not runtime proof.
"""
from pathlib import Path
import hashlib, json

ROOT = Path(__file__).resolve().parents[1]
FIXTURE = ROOT / 'scripts/fixtures/error_preservation432.projection.json'
SHA = '11cc5a2059cd82136346adeeede7f0e26e6b1ff6e6039f83cbbcbf1dce768c6f'
BASE = '20a25126d8ccea2140486d7c97193d0d1036add2'
PRIOR_SHA = '68ae46ac3a177cdea3911826447f261c9b3b4401eee9e60d13861bb420bf5da3'
PATHS = {
    'src/ios/Providers/ProviderChatAPI.swift',
    'src/ios/Providers/ProviderTurnCompaction.swift',
    'src/ios/Providers/OpenAI/OpenAIAgentProvider.swift',
    'src/ios/Providers/OpenAI/OpenAIProvider.swift',
    'src/ios/Agent/Chat/AIChatViewModel.swift',
}


def digest(value):
    return hashlib.sha256(value.encode('utf-8') if isinstance(value, str) else value).hexdigest()


def fixture():
    raw = FIXTURE.read_bytes()
    assert digest(raw) == SHA, 'Unreviewed error_preservation432 frozen fixture'
    data = json.loads(raw)
    assert data['parent'] == BASE and data['prior_fixture_sha256'] == PRIOR_SHA
    assert set(data['files']) == PATHS
    return data


def project_error_preservation432(path, text):
    row = fixture()['files'][path]
    if digest(text) == row['prior_sha256']:
        return text
    original = text
    for after, before in row['hunks']:
        if not after or not before or after == before or text.count(after) != 1:
            raise AssertionError('Approved cumulative hunk must be exact and unique: ' + path + ' (error432)')
        text = text.replace(after, before, 1)
    if digest(original) != row['current_sha256'] or digest(text) != row['prior_sha256']:
        raise AssertionError('Approved cumulative hunk must be exact and unique: ' + path + ' (error432 full candidate)')
    return text


def main():
    rejected = 0
    hunks = 0
    for path, row in fixture()['files'].items():
        current = (ROOT / path).read_bytes().decode('utf-8')
        restored = project_error_preservation432(path, current)
        assert digest(restored) == row['prior_sha256'], path
        assert project_error_preservation432(path, restored) == restored
        for bad in (current + '\n// unauthorized delta\n', current.replace('\n', '\r\n')):
            try:
                project_error_preservation432(path, bad)
            except AssertionError:
                rejected += 1
            else:
                raise AssertionError('unapproved error source accepted: ' + path)
        for after, before in row['hunks']:
            hunks += 1
            for alt in (after + after, after + '\n// mutated error hunk\n', before):
                changed = current.replace(after, alt, 1)
                if changed == restored:
                    continue
                try:
                    project_error_preservation432(path, changed)
                except AssertionError:
                    rejected += 1
                else:
                    raise AssertionError('mutated error hunk accepted: ' + path)
    print(f'ERROR_PRESERVATION_INVERSE_PASS files={len(PATHS)} hunks={hunks} rejected={rejected}; exact byte proof only')


if __name__ == '__main__':
    main()
