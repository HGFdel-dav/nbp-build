#!/usr/bin/env python3
"""Exact fixed inverse for 433 + 432 + 428 approved features + original Codex-switch UI.
Old baseline assertions stay independent, while new actual wire/display guards
run on live production. No generated allowed hunks at validation time.
"""
from pathlib import Path
import hashlib, json, subprocess

ROOT = Path(__file__).resolve().parents[1]
SHA = '4464d3bca9af19cb1eddc2da98b3a4d30ef781653d6ad8661a4a50d128f2f888'
SHA432 = 'b93f290545da1760eb2ce041bea971d8769ade267c7ab9e8c75848db44c92386'
PARENT432 = 'dbc488a66cea8bfca5b98a98b65c8224cd69e4f5'
SHA433 = '8fc45d1431897cdf062f2c646f76e43193e665b551ccc7611e6e6e5fc75473b3'
PARENT433 = '22e404f4cbbee76cffa3ba8b3df5aa87e2b8ab96'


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


def fixture433():
    raw = (ROOT / 'scripts/fixtures/completion433.projection.json').read_bytes()
    assert sha(raw) == SHA433, 'unreviewed completion433 fixture'
    data = json.loads(raw)
    assert data['parent'] == PARENT433 and data['prior_fixture_sha256'] == SHA432
    assert len(data['files']) == 3
    row = data['files']['src/ios/Agent/MessageList/CollectionViewMessageListV3.swift']
    assert row['prior_sha256'] == fixture432()['files']['src/ios/Agent/MessageList/CollectionViewMessageListV3.swift']['current_sha256']
    row_strings = data['files']['src/ios/Localizable.xcstrings']
    assert row_strings['prior_sha256'] == fixture432()['files']['src/ios/Localizable.xcstrings']['current_sha256']
    row_store = data['files']['src/ios/Agent/Chat/ChatStore.swift']
    assert row_store['prior_sha256'] == 'cdaf517abaf6b95dde32881cff30e83478669e921d17625799842039ee67dd5e'
    return data
def undo_layer(path, text, row, label, *, check_file=True):
    for after, before in row['hunks']:
        assert after and before and after != before and text.count(after) == 1, 'Approved ' + label + ' hunk must be exact and unique: ' + path
        text = text.replace(after, before, 1)
    if check_file:
        assert sha(text) == row['prior_sha256'], 'unreviewed difference outside approved ' + label + ': ' + path
    return text


def project_build438_localizable(path, text):
    """Project the exact 438 translation catalogue back to the locked 437 blob."""
    if path != 'src/ios/Localizable.xcstrings' or sha(text) != '5ccef23c3b6039979a7fcdc977ca8248612dafa4bfaacff914988cdd77eee4c7':
        return text
    baseline = subprocess.check_output(
        ['git', 'show', '5acdcf801bcd2485042601dd50242898aa864f9a:' + path], cwd=ROOT)
    expected = fixture433()['files'][path]['current_sha256']
    assert sha(baseline) == expected, 'pinned 437 localization baseline changed'
    return baseline.decode('utf-8')


def project_completion428(path, text, *, check_file=True):
    text = project_build438_localizable(path, text)
    row428 = fixture()['files'].get(path)
    if row428 is None:
        row433 = fixture433()['files'].get(path)
        assert row433 is not None and sha(text) == row433['current_sha256'], 'unreviewed completion433 input: ' + path
        return undo_layer(path, text, row433, 'completion433', check_file=check_file)
    if sha(text) == row428['prior_sha256']:
        return text
    if sha(text) not in (row428['prior_sha256'], row428['current_sha256']):
        row433 = fixture433()['files'].get(path)
        if row433 is not None and sha(text) != row433['prior_sha256']:
            assert sha(text) == row433['current_sha256'], 'unreviewed completion433 input: ' + path
            text = undo_layer(path, text, row433, 'completion433', check_file=True)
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
    f433 = fixture433()['files']
    for path, row in f428.items():
        live = (ROOT / path).read_bytes().decode('utf-8')
        live = project_build438_localizable(path, live)
        if 'declaration' in row:
            live = declaration(live, row['declaration'])
        base_live = live
        if path in f433:
            assert sha(live) == f433[path]['current_sha256'], path
            for after, before in f433[path]['hunks']:
                for bad in [live.replace(after, after + '\n// extra unreviewed 433 change\n', 1), live.replace(after, after + after, 1)]:
                    try:
                        project_completion428(path, bad)
                    except AssertionError:
                        rejected += 1
                    else:
                        raise AssertionError('unauthorized 433 feature mutation accepted')
            base_live = undo_layer(path, live, f433[path], 'completion433', check_file=True)
            assert sha(base_live) == f433[path]['prior_sha256'], path
        if path in f432:
            assert sha(base_live) == f432[path]['current_sha256'], path
            for after, before in f432[path]['hunks']:
                for bad in [base_live.replace(after, after + '\n// extra unreviewed 432 change\n', 1), base_live.replace(after, after + after, 1)]:
                    try:
                        project_completion428(path, bad)
                    except AssertionError:
                        rejected += 1
                    else:
                        raise AssertionError('unauthorized 432 feature mutation accepted')
            base_live = undo_layer(path, base_live, f432[path], 'completion432', check_file=True)
            assert sha(base_live) == row['current_sha256'], path
        else:
            assert sha(base_live) == row['current_sha256'], path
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
    for path in set(f433) - set(f428):
        row = f433[path]
        live = (ROOT / path).read_bytes().decode('utf-8')
        assert sha(live) == row['current_sha256'], path
        base_live = undo_layer(path, live, row, 'completion433', check_file=True)
        assert sha(base_live) == row['prior_sha256'], path
        for after, before in row['hunks']:
            for bad in [live.replace(after, after + '\n// extra unreviewed 433 change\n', 1), live.replace(after, after + after, 1)]:
                try:
                    undo_layer(path, bad, row, 'completion433', check_file=True)
                except AssertionError:
                    rejected += 1
                else:
                    raise AssertionError('unauthorized 433 feature mutation accepted')
    print('COMPLETION_INVERSE_PASS files=5 rejected=' + str(rejected) + ' exact 433->432->428 bytes; not UIKit or Keychain proof')
