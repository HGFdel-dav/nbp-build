#!/usr/bin/env python3
"""Fixed reviewed 428 merged inverse; NEVER computes allowed hunks at runtime.
Old independent 427/426/425/389 locks and C-only provenance remain unchanged.
No network, credentials or model/Swift execution. Native gates are separate.
"""
from pathlib import Path
import hashlib,json,subprocess
ROOT=Path(__file__).resolve().parents[1]
BASE='93e7c6200f93e4b0685221ea7b0218eff19aab13'
SHA='8f172ddceb3ded71204e3f2790f95fa07017b86ca77701cdabea95049af24be0'
PATHS={'src/ios/Providers/OpenAI/OpenAIProvider.swift','src/ios/Providers/OpenAI/OpenAIAgentProvider.swift'}
def digest(t):return hashlib.sha256(t.encode()).hexdigest()
def fixture():
 raw=(ROOT/'scripts/fixtures/openminis428.integration.json').read_text()
 assert digest(raw)==SHA,'unreviewed merged428 fixture'
 data=json.loads(raw);assert data['parent']==BASE and set(data['files'])==PATHS
 assert set(data['reviewed_module_patches'])=={'capacity','format-codex','notice'}
 return data

def project_merged428(path,text,*,check_file=True):
 row=fixture()['files'][path]
 if digest(text)==row['parent_sha256']:return text
 from test_codex_projection_20261214 import project_codex428
 text=project_codex428(path,text,check_file=False)
 for after,before in row['hunks']:
  assert after and before and after!=before and text.count(after)==1,'Approved cumulative hunk must be exact and unique: '+path+' (428 merged)'
  text=text.replace(after,before,1)
 if check_file:assert digest(text)==row['parent_sha256'],'Unapproved production difference outside cumulative hunks: '+path+' (428 merged)'
 return text

def project_capacity_declaration(text):
 row=fixture()['capacity_declaration']
 if digest(text)==row['parent_sha256']:return text
 assert text==row['after'] and digest(text)==row['candidate_sha256'],'unreviewed capacity declaration'
 assert digest(row['before'])==row['parent_sha256']
 return row['before']

def legacy_sources():
 result={}
 for path in sorted(PATHS):
  row=fixture()['files'][path];text=(ROOT/path).read_text()
  from test_codex_projection_20261214 import project_codex428
  projected=project_codex428(path,text)
  assert digest(projected)==row['candidate_sha256'],'unreviewed current provider file'
  result[path]=project_merged428(path,projected)
  assert result[path].encode()==subprocess.check_output(['git','show',BASE+':'+path],cwd=ROOT)
 return result

def main():
 data=fixture();restored=legacy_sources();mutants=0;hunks=0
 for path,row in data['files'].items():
  from test_codex_projection_20261214 import project_codex428
  source=project_codex428(path,(ROOT/path).read_text())
  for after,before in row['hunks']:
   hunks+=1
   for changed in (source.replace(after,after+'\n// unreviewed delta\n',1),source.replace(after,after.replace('\n','\n// altered merged layer\n',1),1)):
    try:project_merged428(path,changed)
    except AssertionError:mutants+=1
    else:raise AssertionError('merged428 mutant accepted')
   try:project_merged428(path,source.replace(after,after+after,1))
   except AssertionError:mutants+=1
   else:raise AssertionError('duplicated hunk accepted')
 row=data['capacity_declaration'];assert project_capacity_declaration(row['after'])==row['before']
 for delta in ('\n// extra',' '):
  try:project_capacity_declaration(row['after']+delta)
  except AssertionError:mutants+=1
  else:raise AssertionError('unreviewed declaration accepted')
 print('MERGED428_EXACT_PROJECTION_PASS files=2 hunks='+str(hunks)+' mutants='+str(mutants)+' old locks unchanged; not native proof')
if __name__=='__main__':main()
