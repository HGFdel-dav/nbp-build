#!/usr/bin/env python3
"""Undo only the new API/capacity layer before applying older diagnostic locks.
This is a byte-preservation proof, not a Swift/runtime test.
"""
from pathlib import Path
import hashlib,json,subprocess
ROOT=Path(__file__).resolve().parents[1]
FIXTURE=ROOT/'scripts/fixtures/api_capacity_20261213.projection.json'
SHA='97010e6fd2ec3744af1843102a37b2e06af5bbb34d0e889171bb18a990ff3e1a'
PARENT='10d7a41830a6f1f8c49b99d0344e7c1d9eba40da'

def fixture():
    raw=FIXTURE.read_bytes()
    assert hashlib.sha256(raw).hexdigest()==SHA,'changed API/capacity projection fixture'
    data=json.loads(raw);assert data['parent']==PARENT
    assert set(data['files'])=={'src/ios/Providers/OpenAI/OpenAIProvider.swift','src/ios/Providers/OpenAI/OpenAIAgentProvider.swift'}
    return data['files']

def project_new_api_capacity(path,text,*,check_file=True):
    from test_capacity428_projection import project_capacity428
    text=project_capacity428(path,text,check_file=False)
    if path=='src/ios/Providers/OpenAI/OpenAIAgentProvider.swift':
        corrected='                        case .contentBlockStart(.toolUse):\n                            // Ephemeral acceptance only; a tool turn is not a persisted success.\n                            context.acceptWorkingFormat(format)'
        previous=corrected.replace('case .contentBlockStart(.toolUse):','case .toolUseStart:')
        assert text.count(corrected)==1 and previous not in text,'compiler event correction must be exact'
        text=text.replace(corrected,previous,1)
    row=fixture()[path]
    for after,before in row['hunks']:
        assert after and before and after!=before
        assert text.count(after)==1,'new API/capacity hunk not exact and unique: '+path
        text=text.replace(after,before,1)
    if check_file:assert hashlib.sha256(text.encode()).hexdigest()==row['parent_sha256'],'unapproved difference outside new API/capacity hunks'
    return text

def main():
    rejected=0
    for path,row in fixture().items():
        from test_capacity428_projection import project_capacity428
        source=project_capacity428(path,(ROOT/path).read_text())
        parent=subprocess.check_output(['git','show',PARENT+':'+path],cwd=ROOT).decode()
        assert project_new_api_capacity(path,source)==parent
        for after,before in row['hunks']:
            # Apply mutations to the compiler-corrected event while retaining
            # the original independently frozen projection and parent hashes.
            current=after.replace('case .toolUseStart:','case .contentBlockStart(.toolUse):') if 'OpenAIAgentProvider' in path else after
            assert source.count(current)==1
            changed=source.replace(current,current+'\n// unapproved new-layer change\n',1)
            try:project_new_api_capacity(path,changed)
            except AssertionError:rejected+=1
            else:raise AssertionError('unapproved source survived projection')
    print('API_CAPACITY_PROJECTION_PASS files=2 hunks=7 rejected='+str(rejected)+'; byte proof only')
    assert rejected==7
if __name__=='__main__':main()
