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

# Reviewed 438 source integration (6846ae23) -> its fixed direct parent.
# Only these complete approved inputs may use the pinned inverse intervals.
# Unknown edits are returned unchanged, so the ORIGINAL downstream full lock
# still rejects them. No runtime diff, blanket replacement or BASE change.
DISPLAY438 = {
    'src/ios/Providers/ProviderQuotaService.swift': (
        '87e8cbb628562df5d514166e92705e327384ec41d7a24881b47cc84c849958ab',
        '28a2312cd2fbacbc3c01a13bfd4819a3b7725396821e9398684e076379e924a9', (
            (177,178,177,177), (199,200,198,202), (201,202,203,204),
            (210,211,212,213), (224,225,226,227), (524,525,526,527),
            (790,792,792,793), (970,985,971,971), (992,993,978,978),
            (995,1015,980,986), (1016,1017,987,988), (1018,1019,989,989),
            (1026,1027,996,997), (1068,1090,1038,1038), (1165,1167,1113,1114),
        )),
    'src/ios/Views/Providers/SessionModelPicker.swift': (
        'a5d06b28579727e8b8495b9fc0596f906cce71eb88ecd5c79beaf04c2ac67408',
        '98df7c1a894752bf00b98811f070e2de12b273ef0bf2ac70546bcee2afec51ff', (
            (8,13,8,9), (25,28,21,22), (29,33,23,24), (36,37,27,27),
            (46,50,36,37), (73,74,60,60), (135,135,121,126),
            (136,145,127,129), (172,176,156,158), (181,186,163,163),
            (218,219,195,195), (221,223,197,197), (244,248,218,218),
            (278,282,248,248),
        )),
}


def project_reviewed_display438(path, text):
    row = DISPLAY438.get(path)
    if row is None or sha(text) != row[0]:
        return text
    raw = subprocess.check_output(
        ['git', 'show', '44d5c57c2cb3338a98d54ee8a0cedf802232c784:' + path], cwd=ROOT)
    assert sha(raw) == row[1], 'fixed pre-438 display source changed: ' + path
    prior = raw.decode('utf-8').splitlines(keepends=True)
    lines = text.splitlines(keepends=True)
    for a, b, c, d in reversed(row[2]):
        lines[a:b] = prior[c:d]
    result = ''.join(lines)
    assert sha(result) == row[1] and result.encode('utf-8') == raw, 'inexact 438 display inverse: ' + path
    return result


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
def invalid_variants(source, after, annotation):
    # Yield the existing two mutations separately instead of retaining both
    # full-size copies plus their originals. Preserve mutation order and bytes.
    if isinstance(source, bytes):
        after = after.encode('utf-8')
        annotation = annotation.encode('utf-8')
    yield source.replace(after, after + annotation, 1)
    yield source.replace(after, after + after, 1)


def undo_layer(path, text, row, label, *, check_file=True):
    for after, before in row['hunks']:
        if isinstance(text, bytes):
            after, before = after.encode('utf-8'), before.encode('utf-8')
        assert after and before and after != before and text.count(after) == 1, 'Approved ' + label + ' hunk must be exact and unique: ' + path
        text = text.replace(after, before, 1)
    if check_file:
        assert sha(text) == row['prior_sha256'], 'unreviewed difference outside approved ' + label + ': ' + path
    return text


# Search, retry marker, launch and store maintenance changed the two complete
# chat sources after 433. Use only fixed line intervals and pinned 437 bytes.
# No diff is computed during a check; both full digests must still match.
CHAT438 = {
    'src/ios/Agent/Chat/ChatStore.swift': ('32c253ecda9267e2f3b03b4def9b5a743c4722c12ddc4655593b40bf40d94703', (
        (1481, 1487, 1481, 1481),
        (2104, 2104, 2098, 2155),
        (3302, 3318, 3353, 3359),
        (3801, 3802, 3842, 3881),
        (3836, 3852, 3915, 3919),
        (3854, 3859, 3921, 3924),
        (3863, 3900, 3928, 3961),
        (5001, 5006, 5062, 5073),
        (5008, 5009, 5075, 5076),
        (5019, 5023, 5086, 5086),
        (5036, 5039, 5099, 5102),
        (5052, 5055, 5115, 5116),
        (5058, 5060, 5119, 5120),
        (5061, 5062, 5121, 5122),
        (5068, 5068, 5128, 5131),
        (5074, 5075, 5137, 5138),
        (5080, 5081, 5143, 5144),
        (5124, 5132, 5187, 5187),
        (5133, 5134, 5188, 5189),
        (5140, 5146, 5195, 5195),
        (5148, 5154, 5197, 5197),
        (5156, 5169, 5199, 5199),
        (8754, 8795, 8784, 8784),
        (8821, 9237, 8810, 8810),
    )),
    'src/ios/Agent/MessageList/CollectionViewMessageListV3.swift': ('d170bcb6b8ff04724c4dd1b0afeba20eb4b3d39261909df652e2364952b94931', (
        (105, 106, 105, 105),
        (122, 127, 121, 121),
        (158, 162, 152, 152),
        (542, 557, 532, 532),
        (591, 602, 566, 567),
        (928, 948, 893, 893),
        (1023, 1029, 968, 969),
        (1030, 1043, 970, 972),
        (1629, 1631, 1558, 1558),
        (1668, 1669, 1595, 1595),
        (1893, 1894, 1819, 1819),
        (1900, 1901, 1825, 1825),
        (2242, 2250, 2166, 2166),
        (2384, 2385, 2300, 2300),
        (2406, 2407, 2321, 2321),
        (2859, 2860, 2773, 2774),
        (2861, 2862, 2775, 2776),
        (2863, 2866, 2777, 2778),
        (4715, 4718, 4627, 4627),
        (5731, 5767, 5640, 5640),
        (5768, 5797, 5641, 5660),
        (5798, 5798, 5661, 5663),
        (5799, 5804, 5664, 5667),
    )),
}


from swift438_compile_projection import before_compile_fix

def project_build438_chat(path, text):
    if path not in CHAT438:
        return text
    live_sha, edits = CHAT438[path]
    text = before_compile_fix(path, text)
    if sha(text) != live_sha:
        return text  # Old, intermediate or invalid input: original gates decide.
    baseline = subprocess.check_output(
        ['git', 'show', '5acdcf801bcd2485042601dd50242898aa864f9a:' + path], cwd=ROOT)
    expected = fixture433()['files'][path]['current_sha256']
    assert sha(baseline) == expected, path
    old = baseline.decode().splitlines(True)
    if path == 'src/ios/Agent/MessageList/CollectionViewMessageListV3.swift':
        assert text.count('        .accessibilityHint(Text(AppLocalized("Retry details")))') == 1
        text = text.replace('        .accessibilityHint(Text(AppLocalized("Retry details")))', '        .accessibilityHint(Text("查看本轮重试记录"))', 1)
        assert sha(text) == '4396eee493bafa084e94fea94ba76bd203d00223a359a68f084855fa312640b2', 'unexpected change outside the retry hint'
    actual = text.splitlines(True)
    if path == 'src/ios/Agent/Chat/ChatStore.swift':  # Undo batch 18, 17, 15/16, 14 before batch 13 intervals.
        for start, end, original in [(6214, 6216, ['                calibrationModelId: usage.calibrationModelId\n']), (482, 483, [])]:
            actual[start:end] = original
        assert sha(''.join(actual)) == 'ae4bcdbb5d70c3e701567e01387116769b291db0839a80f115945c86561ceaba', path
        del actual[2974:2994]
        assert sha(''.join(actual)) == '7fdd5b3a415fdd95b9b23642cdede667e3b8058b5dfa4f5c1b744e347859db0a', path
        del actual[3024:3082]
        del actual[2908:2930]
        del actual[584:590]
        assert sha(''.join(actual)) == 'e2555331f108a31c7aae39b765a87b92e717fa6c580a0e3538faca6a40fb4f31', path
        actual[8709:8710] = []
        actual[8691:8693] = ['                                  parent_session_id, parent_tool_use_id)\n', '            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)\n']
        actual[8678:8680] = ['                sqlite3_bind_text(up, 11, (session.id as NSString).utf8String, -1, nil)\n']
        actual[8662:8663] = ['                                    parent_session_id = ?, parent_tool_use_id = ?\n']
        actual[7604:7605] = ['                    let fSql = "UPDATE sessions SET folder_id = ? WHERE id = ? AND folder_id IS NULL"\n']
        actual[7550:7551] = ['                    ? "UPDATE sessions SET title = ?, category = ?, updated_at = ?, memory_enabled = ?, model_binding = ?, pinned_at = ?, folder_id = ? WHERE id = ?"\n']
        actual[7503:7510] = []
        actual[7462:7463] = []
        actual[7411:7449] = []
        actual[3059:3060] = ['        if sqlite3_prepare_v2(db, "UPDATE sessions SET folder_id = NULL WHERE folder_id = ?", -1, &stmt, nil) == SQLITE_OK {\n']
        actual[2937:2938] = ['            sqlite3_step(stmt)\n', '            changed = sqlite3_changes(db) > 0\n']
        actual[2931:2932] = ['        let sql = "UPDATE sessions SET folder_id = ? WHERE id = ? AND folder_id IS NULL"\n']
        actual[2900:2917] = []
        actual[2885:2886] = ['        let sql = "UPDATE sessions SET folder_id = ? WHERE id = ?"\n']
        actual[2841:2842] = ['        let clearSql = "UPDATE sessions SET folder_id = NULL WHERE folder_id = ?"\n']
        actual[2499:2500] = []
        actual[2475:2476] = ['        let sql = "SELECT id, title, model_id, created_at, updated_at, category, source, pinned_at, folder_id, parent_session_id, parent_tool_use_id FROM sessions WHERE id = ?"\n']
        actual[1836:1838] = ['            row.parentSessionId = parentSessionId\n']
        actual[1740:1741] = ['                   s.preview_text, s.preview_sort_order\n']
        actual[845:846] = []
        actual[136:137] = []
        actual[85:87] = []
        actual[39:69] = []
        assert sha(''.join(actual)) == '087ff0b5a01039efdef7428a0d2ee76f3b34d002d2f3fd46c9d79152ed5d8d99', path
    left, right = len(actual), len(old)
    for i, j, k, l in reversed(edits):
        assert 0 <= i <= j <= left and 0 <= k <= l <= right, path
        assert actual[i:j] != old[k:l], path
        actual[i:j] = old[k:l]
        left, right = i, k
    assert actual == old, path
    return ''.join(actual)


SIDEBAR438_SHA = '663b4a7e3a4593549e81d2bf3f8560e18f033cae529c725cd2e84176443b8a00'


SEARCH438_SHA = '01166abb435e98587922e6b283ee4b1af98bf6a880c3af85ddc878c3157509d6'


AUTO_GROUP438_SHA = '320e482442362ca3887626f671e555a06be2a8f5e61512a531e8da683dbe0484'


RETRY_DETAILS438_SHA = '44202065599e3115ea2a87d4efac6e2bae712e5823a93cc19a945e93f58b05cb'


def before_retry_details438(raw):
    from zh_hans_ui_20261231 import before_zh_hans_ui
    raw = before_zh_hans_ui(raw)
    assert sha(raw) == RETRY_DETAILS438_SHA, 'changed retry catalogue'
    start = raw.index(b'    "%lld retry event(s) in this run"')
    assert sha(raw[start:start+60431]) == '7210521baa755b97c2be6c4e6734263e322704d4d01d3e560201ef28f3d5eaa2', 'changed retry messages'
    before_auto_group438(raw[:start] + raw[start+60431:])


def before_auto_group438(raw):
    # Only the origin hint is new. Check the old catalogue byte-for-byte.
    assert sha(raw) == AUTO_GROUP438_SHA, 'changed auto-group catalogue'
    start = raw.index(b'    "Added by Auto-Grouping"')
    assert sha(raw[start:start+3996]) == '0d5451b476d97027a02963fea167d50fd2ae3b1b65300e0cb958e50897fefb05'
    before_search438(raw[:start] + raw[start+3996:])


def before_search438(raw):
    # Exact inverse of the three group/search labels. Validate the previous
    # catalogue in full; keep the older 438 and 437 inverse checks intact.
    assert sha(raw) == SEARCH438_SHA, 'changed live search catalogue'
    start = raw.index(b'    "%lld matches hidden"')
    assert sha(raw[start:start+11005]) == 'e225e354f9890e771410e0c1439577ded2b4ab9653dde63e50fba18e41013c57'
    before_sidebar438(raw[:start] + raw[start+11005:])


def before_sidebar438(raw):
    # Only the two official mark-as-read/unread translations. Pin both ends
    # of the exact inverse; reject dropped translations and unrelated edits.
    assert sha(raw) == SIDEBAR438_SHA, 'changed live catalogue'
    start = raw.index(b'    "Mark as Read"')
    block = raw[start:start+7419]
    assert sha(block) == 'feebeb79b8550637b29f9656b6fb3ed30ac3bcc31b5a05b4bc03b854a34d35c1'
    assert sha(raw[:start] + raw[start+7419:]) == '2197563dbac268067b6ca5351dc83a9fe4396cc40c692a738420ad08b8b31c74'


def project_build438_localizable(path, text):
    """Project the exact 438 translation catalogue back to the locked 437 blob."""
    if path == 'src/ios/Localizable.xcstrings':
        from zh_hans_ui_20261231 import before_zh_hans_ui
        text = before_zh_hans_ui(text)
    if path == 'src/ios/Localizable.xcstrings' and sha(text) == RETRY_DETAILS438_SHA:
        before_retry_details438(text if isinstance(text, bytes) else text.encode('utf-8'))
    elif path == 'src/ios/Localizable.xcstrings' and sha(text) == AUTO_GROUP438_SHA:
        before_auto_group438(text if isinstance(text, bytes) else text.encode('utf-8'))
    elif path == 'src/ios/Localizable.xcstrings' and sha(text) == SEARCH438_SHA:
        before_search438(text if isinstance(text, bytes) else text.encode('utf-8'))
    elif path == 'src/ios/Localizable.xcstrings' and sha(text) == SIDEBAR438_SHA:
        before_sidebar438(text if isinstance(text, bytes) else text.encode('utf-8'))
    elif path != 'src/ios/Localizable.xcstrings' or sha(text) not in (
        '5ccef23c3b6039979a7fcdc977ca8248612dafa4bfaacff914988cdd77eee4c7',
        '2197563dbac268067b6ca5351dc83a9fe4396cc40c692a738420ad08b8b31c74',
    ):
        return text
    baseline = subprocess.check_output(
        ['git', 'show', '5acdcf801bcd2485042601dd50242898aa864f9a:' + path], cwd=ROOT)
    expected = fixture433()['files'][path]['current_sha256']
    assert sha(baseline) == expected, 'pinned 437 localization baseline changed'
    return baseline if isinstance(text, bytes) else baseline.decode('utf-8')


def project_completion428(path, text, *, check_file=True):
    text = project_build438_chat(path, project_build438_localizable(path, text))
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


def check_reviewed_display438_inverse():
    rejected = 0
    for path, (approved, prior, spans) in DISPLAY438.items():
        source = (ROOT / path).read_text()
        assert sha(source) == approved and spans, 'unreviewed live display source: ' + path
        restored = project_reviewed_display438(path, source)
        assert sha(restored) == prior
        lines = source.splitlines(keepends=True)
        a, b, _, _ = next(span for span in spans if span[0] < span[1])
        block = ''.join(lines[a:b])
        variants = [source + '\n// unknown display drift\n',
                    '// unknown display drift\n' + source,
                    source.replace('\n', '\r\n'),
                    ''.join(lines[:a]) + lines[a].rstrip('\n') + ' // drift\n' + ''.join(lines[a+1:]),
                    ''.join(lines[:a] + lines[b:]),
                    ''.join(lines[:b]) + block + ''.join(lines[b:]),
                    ''.join(lines[:a] + lines[b:]) + block]
        for wrong in variants:
            assert wrong != source and sha(wrong) != approved
            assert project_reviewed_display438(path, wrong) == wrong, 'unknown change swallowed: ' + path
            rejected += 1
        assert project_reviewed_display438('unknown/path.swift', source) == source
        assert project_reviewed_display438(path, restored) == restored
    print('DISPLAY438 inverse: fixed two-end full locks; unknown inputs preserved:', rejected)


if __name__ == '__main__':
    check_reviewed_display438_inverse()
    from test_turn_retry_entry_20261212 import declaration
    rejected = 0
    f428 = fixture()['files']
    f432 = fixture432()['files']
    f433 = fixture433()['files']
    # The live tree may not silently roll back to an accepted historical input.
    for path, (pinned, edits) in CHAT438.items():
        source = (ROOT / path).read_bytes().decode('utf-8')
        assert sha(before_compile_fix(path, source, require_live=True)) == pinned and edits, path
        assert sha(project_completion428(path, source)) == (f428.get(path) or f433[path])['prior_sha256'], path
        for wrong in (source[1:], source + '// extra', source[:40] + source):
            try:
                project_completion428(path, wrong)
            except AssertionError:
                rejected += 1
            else:
                raise AssertionError('unauthorized 438 change accepted: ' + path)
    before_retry_details438((ROOT / 'src/ios/Localizable.xcstrings').read_bytes())
    for path, row in f428.items():
        live = (ROOT / path).read_bytes()
        if path != 'src/ios/Localizable.xcstrings':
            live = live.decode('utf-8')
        live = project_build438_chat(path, project_build438_localizable(path, live))
        if 'declaration' in row:
            live = declaration(live, row['declaration'])
        base_live = live
        if path in f433:
            assert sha(live) == f433[path]['current_sha256'], path
            for after, before in f433[path]['hunks']:
                for bad in invalid_variants(live, after, '\n// extra unreviewed 433 change\n'):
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
                for bad in invalid_variants(base_live, after, '\n// extra unreviewed 432 change\n'):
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
            for bad in invalid_variants(base_live, after, '\n// extra unreviewed change\n'):
                try:
                    undo_layer(path, bad, row, 'completion428', check_file=True)
                except AssertionError:
                    rejected += 1
                else:
                    raise AssertionError('unauthorized feature mutation accepted')
    for path in set(f433) - set(f428):
        row = f433[path]
        live = project_build438_chat(path, (ROOT / path).read_bytes().decode('utf-8'))
        assert sha(live) == row['current_sha256'], path
        base_live = undo_layer(path, live, row, 'completion433', check_file=True)
        assert sha(base_live) == row['prior_sha256'], path
        for after, before in row['hunks']:
            for bad in invalid_variants(live, after, '\n// extra unreviewed 433 change\n'):
                try:
                    undo_layer(path, bad, row, 'completion433', check_file=True)
                except AssertionError:
                    rejected += 1
                else:
                    raise AssertionError('unauthorized 433 feature mutation accepted')
    assert rejected == 90, ('unexpected number of rejected mutations', rejected)
    print('COMPLETION_INVERSE_PASS files=5 rejected=' + str(rejected) + ' exact 433->432->428 bytes; not UIKit or Keychain proof')
