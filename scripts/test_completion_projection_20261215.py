#!/usr/bin/env python3
"""Exact fixed inverse for 432 + 428 approved features + original Codex-switch UI.
Old baseline assertions stay independent, while new actual wire/display guards
run on live production. No generated allowed hunks at validation time.
"""
from pathlib import Path
import hashlib, json

ROOT = Path(__file__).resolve().parents[1]
SHA = '4464d3bca9af19cb1eddc2da98b3a4d30ef781653d6ad8661a4a50d128f2f888'
SHA432 = 'b93f290545da1760eb2ce041bea971d8769ade267c7ab9e8c75848db44c92386'
PARENT432 = 'dbc488a66cea8bfca5b98a98b65c8224cd69e4f5'


def sha(value):
    return hashlib.sha256(value.encode('utf-8') if isinstance(value, str) else value).hexdigest()


def fixture():
    raw = (ROOT / 'scripts/fixtures/feature_completion428.projection.json').read_bytes()
    assert sha(raw) == SHA, 'unreviewed completion fixture'
    data = json.loads(raw)
    assert data['base'] == '93e7c6200f93e4b0685221ea7b0218eff19aab13'
    assert len(data['files']) == 4
    return data


def fixture432():
    raw = (ROOT / 'scripts/fixtures/completion432.projection.json').read_bytes()
    assert sha(raw) == SHA432, 'unreviewed completion432 fixture'
    data = json.loads(raw)
    assert data['parent'] == PARENT432 and data['prior_fixture_sha256'] == SHA
    assert len(data['files']) == 3
    return data


def undo_layer(path, text, row, label, *, check_file=True):
    for after, before in row['hunks']:
        assert after and before and after != before and text.count(after) == 1, 'Approved ' + label + ' hunk must be exact and unique: ' + path
        text = text.replace(after, before, 1)
    if check_file:
        assert sha(text) == row['prior_sha256'], 'unreviewed difference outside approved ' + label + ': ' + path
    return text


def project_completion428(path, text, *, check_file=True):
    row428 = fixture()['files'][path]
    if sha(text) == row428['prior_sha256']:
        return text
    if sha(text) != row428['current_sha256']:
        row432 = fixture432()['files'].get(path)
        assert row432 is not None and sha(text) == row432['current_sha256'], 'unreviewed completion432 input: ' + path
        text = undo_layer(path, text, row432, 'completion432', check_file=True)
    return undo_layer(path, text, row428, 'completion428', check_file=check_file)


if __name__ == '__main__':
    from test_turn_retry_entry_20261212 import declaration
    rejected = 0
    f428 = fixture()['files']
    f432 = fixture432()['files']
    for path, row in f428.items():
        live = (ROOT / path).read_bytes().decode('utf-8')
        if 'declaration' in row:
            live = declaration(live, row['declaration'])
        if path in f432:
            assert sha(live) == f432[path]['current_sha256'], path
            mid = undo_layer(path, live, f432[path], 'completion432', check_file=True)
            assert sha(mid) == row['current_sha256'], path
            for after, before in f432[path]['hunks']:
                for bad in [live.replace(after, after + '\n// extra unreviewed 432 change\n', 1), live.replace(after, after + after, 1)]:
                    try:
                        project_completion428(path, bad)
                    except AssertionError:
                        rejected += 1
                    else:
                        raise AssertionError('unauthorized 432 feature mutation accepted')
            base_live = mid
        else:
            assert sha(live) == row['current_sha256'], path
            base_live = live
        assert sha(project_completion428(path, live)) == row['prior_sha256'], path
        assert sha(project_completion428(path, base_live)) == row['prior_sha256'], path
        for after, before in row['hunks']:
            for bad in [base_live.replace(after, after + '\n// extra unreviewed change\n', 1), base_live.replace(after, after + after, 1)]:
                try:
                    undo_layer(path, bad, row, 'completion428', check_file=True)
                except AssertionError:
                    rejected += 1
                else:
                    raise AssertionError('unauthorized feature mutation accepted')
    print('COMPLETION_INVERSE_PASS files=4 rejected=' + str(rejected) + ' exact previous bytes; not UIKit or Keychain proof')
