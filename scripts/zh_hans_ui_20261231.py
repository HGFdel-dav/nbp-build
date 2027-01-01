#!/usr/bin/env python3
"""Exact inverse for the approved local zh-Hans catalog-only overlay.
Unknown inputs stay unchanged so all historical byte locks still reject them.
"""
from pathlib import Path
import hashlib,json
ROOT=Path(__file__).resolve().parents[1]
PRIOR='44202065599e3115ea2a87d4efac6e2bae712e5823a93cc19a945e93f58b05cb'
CURRENT='1f855380aa64857d3bc721973a53b6a633cd714b0ad663344382242f938f822f'
DELTA='baf2cdeab66caafd54afd25fbdd670c9ac39221575a0ac14fb102fa11b5c2686'
def sha(b):return hashlib.sha256(b.encode() if isinstance(b,str) else b).hexdigest()
AVATAR439='9b780448c382570e4b6cdd2aa201ebb59151a9194e17915534c59f8e5fc11e8c'
AVATAR_BLOCK='ee0330957c06ee6f77e62b8d4f20c4038de0c6aa84bf41ef4252bf98e7bf6d31'

def before_avatar439(raw):
    """Remove only the five reviewed avatar entries, without reformatting JSON."""
    if sha(raw) != AVATAR439:
        return raw
    data = raw if isinstance(raw, bytes) else raw.encode('utf-8')
    first = data.index(b'    "Your Picture": {\n')
    following = data.index(b'    "Mark as Read": {\n', first)
    if sha(data[first:following]) != AVATAR_BLOCK:
        raise AssertionError('unexpected avatar catalog entries')
    prior = data[:first] + data[following:]
    if sha(prior) != CURRENT:
        raise AssertionError('unreviewed edit outside avatar catalog entries')
    return prior if isinstance(raw, bytes) else prior.decode('utf-8')

def before_zh_hans_ui(raw):
    raw = before_avatar439(raw)
    is_bytes=isinstance(raw,bytes)
    if sha(raw)!=CURRENT:return raw
    patch=(ROOT/'scripts/fixtures/zh_hans_ui_20261231.delta.json').read_bytes()
    assert sha(patch)==DELTA,'unreviewed zh-Hans patch'
    d=json.loads(patch)
    assert d['schema']==1 and d['path']=='src/ios/Localizable.xcstrings'
    assert d['prior_sha256']==PRIOR and d['approved_sha256']==CURRENT
    text=raw.decode() if is_bytes else raw
    for row in reversed(d['hunks']):
        assert row['after'] and text.count(row['after'])==1,'inexact zh-Hans inverse'
        text=text.replace(row['after'],row['before'],1)
    assert sha(text)==PRIOR,'zh-Hans changes crossed approved boundary'
    return text.encode() if is_bytes else text
