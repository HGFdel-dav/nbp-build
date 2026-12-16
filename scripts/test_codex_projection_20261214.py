#!/usr/bin/env python3
"""Fixed Codex-switch inverse layer; retain independent prior/427/389 locks.
No fixture generation here. New wire/actor/runtime guards run separately.
"""
from pathlib import Path
import hashlib,json,subprocess
ROOT=Path(__file__).resolve().parents[1]
BASE='93e7c6200f93e4b0685221ea7b0218eff19aab13'
SHA='af1b72a182e78d8e0808c42baa2e0c8cae61d94183583ee861307abd75c373f4'
OLD_SHA='8f172ddceb3ded71204e3f2790f95fa07017b86ca77701cdabea95049af24be0'
def digest(text):return hashlib.sha256(text.encode() if isinstance(text,str) else text).hexdigest()
def fixture():
 raw=(ROOT/'scripts/fixtures/codex_switch428.projection.json').read_bytes()
 assert digest(raw)==SHA,'Unreviewed Codex-switch frozen fixture'
 data=json.loads(raw);assert data['parent']==BASE and data['prior_fixture_sha256']==OLD_SHA
 assert set(data['files'])=={'src/ios/Providers/OpenAI/OpenAIProvider.swift','src/ios/Providers/OpenAI/OpenAIAgentProvider.swift'}
 # Leave the frozen wire fixture unchanged. Overlay exactly one parse-only
 # repair on its current side; the inverse and all older hashes stay pinned.
 row=data['files']['src/ios/Providers/OpenAI/OpenAIProvider.swift']
 assert row['current_sha256']=='81ba4b2bfc70f3a8883ce96f71e321c2d2ae0333f759ee6b724b9a1686b52d6f'
 previous=r'''                logger.warning("[ResponsesCompatibilityDiag] \(ProviderResponsesCompatibility.diagnostic(mode: responsesCompatibilityMode,
                    applied: compatibilityApplied || codexRequest != nil, ua: compatibilityUASource, scope: codexRequest?.scope ?? standardResponsesScope(),
                    status: response?.statusCode, body: responseBody))")'''
 repaired=r'''                let compatibilityLine = ProviderResponsesCompatibility.diagnostic(
                    mode: responsesCompatibilityMode, applied: compatibilityApplied || codexRequest != nil,
                    ua: compatibilityUASource, scope: codexRequest?.scope ?? standardResponsesScope(),
                    status: response?.statusCode, body: responseBody)
                logger.warning("[ResponsesCompatibilityDiag] \(compatibilityLine)")'''
 hunk,=[h for h in row['hunks'] if previous in h[0]]
 assert hunk[0].count(previous)==1
 hunk[0]=hunk[0].replace(previous,repaired,1)
 row['current_sha256']='ed22a209974eb52e3fba955920b2b790dd7ad229d78f6e29230592da7f08a923'
 return data

def prior_candidate(path, source):
 from test_batch432_openai_projection import PATHS, project_batch432_openai
 if path in PATHS:
  return project_batch432_openai(path, source)
 return source

def project_codex428(path,text,*,check_file=True):
 row=fixture()['files'][path]
 if digest(text)==row['prior_sha256']:return text
 if digest(text)!=row['current_sha256']:
  text=prior_candidate(path,text)
 return undo_codex428(path,text,row,check_file=check_file)

def undo_codex428(path,text,row,*,check_file=True):
 for after,before in row['hunks']:
  assert after and before and after!=before and text.count(after)==1, 'Approved cumulative hunk must be exact and unique: '+path+' (Codex switch)'
  text=text.replace(after,before,1)
 if check_file:assert digest(text)==row['prior_sha256'], 'Unapproved production difference outside cumulative hunks: '+path+' (Codex switch)'
 return text

def main():
 prior=json.loads((ROOT/'scripts/fixtures/openminis428.integration.json').read_text());rejected=0;count=0
 assert digest((ROOT/'scripts/fixtures/openminis428.integration.json').read_bytes())==OLD_SHA
 for path,row in fixture()['files'].items():
  current=(ROOT/path).read_bytes().decode('utf-8')
  source=prior_candidate(path,current);assert digest(source)==row['current_sha256'],path
  restored=project_codex428(path,current)
  assert digest(restored)==prior['files'][path]['candidate_sha256']
  assert project_codex428(path,source)==restored
  assert project_codex428(path,restored)==restored
  for input_side in (current,source,restored):
   try:project_codex428(path,input_side+'\n// unapproved whole-file change\n')
   except AssertionError:rejected+=1
   else:raise AssertionError('public entry accepted unapproved input')
  for after,before in row['hunks']:
   count+=1
   for changed in [source.replace(after,after+'\n// unapproved Codex wire change\n',1),source.replace(after,after+after,1)]:
    try:undo_codex428(path,changed,row)
    except AssertionError:rejected+=1
    else:raise AssertionError('unapproved/duplicate Codex hunk accepted')
 print('CODEX_EXACT_INVERSE_PASS files=2 hunks='+str(count)+' rejected='+str(rejected)+' old fixtures preserved; not runtime proof')
if __name__=='__main__':main()
