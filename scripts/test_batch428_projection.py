#!/usr/bin/env python3
"""Fixed reviewed 428 merged inverse; NEVER computes allowed hunks at runtime.
Old independent 427/426/425/389 locks and C-only provenance remain unchanged.
No network, credentials or model/Swift execution. Native gates are separate.
"""
from pathlib import Path
import hashlib,json,subprocess
if not __debug__:
 raise RuntimeError('The exact projection checks require Python assertions')
ROOT=Path(__file__).resolve().parents[1]
BASE='93e7c6200f93e4b0685221ea7b0218eff19aab13'
SHA='8f172ddceb3ded71204e3f2790f95fa07017b86ca77701cdabea95049af24be0'
PATHS={'src/ios/Providers/OpenAI/OpenAIProvider.swift','src/ios/Providers/OpenAI/OpenAIAgentProvider.swift'}
def digest(t):return hashlib.sha256(t.encode()).hexdigest()
def fixture():
 raw=(ROOT/'scripts/fixtures/openminis428.integration.json').read_bytes().decode('utf-8')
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

def capacity_recovery_fixture():
 raw=(ROOT/'scripts/fixtures/capacity_recovery433_projection.json').read_bytes().decode('utf-8')
 assert digest(raw)=='e5837f0ac8c85ac31b47591e326776c35521cdbaa1ca21111d9daa44942a1ad3','unreviewed capacity-recovery projection fixture'
 data=json.loads(raw)
 assert set(data)=={'schema','path','parent_commit','candidate_commit','parent_sha256','candidate_sha256','before','after'}
 assert data['schema']==1 and data['path']=='src/ios/Providers/ProviderChatAPI.swift'
 assert data['parent_commit']=='f238d6398c089b7ce9d66a5c3fb9716fbeb7930c'
 assert data['candidate_commit']=='1685db0085ba96ec596e0b7cfb97d8b9bca71558'
 assert digest(data['before'])==data['parent_sha256'] and digest(data['after'])==data['candidate_sha256']
 def source(commit):
  return subprocess.check_output(['git','show',commit+':'+data['path']],cwd=ROOT).decode('utf-8')
 parent=source(data['parent_commit']);candidate=source(data['candidate_commit'])
 assert parent.count(data['before'])==candidate.count(data['after'])==1
 assert candidate.replace(data['after'],data['before'],1)==parent,'unreviewed change outside capacity declaration'
 parents=subprocess.check_output(['git','rev-list','--parents','-1',data['candidate_commit']],cwd=ROOT).decode().split()
 assert parents==[data['candidate_commit'],data['parent_commit']],'capacity projection commits are not direct parent/child'
 return data

def project_capacity_declaration(text):
 row=fixture()['capacity_declaration']
 if digest(text)==row['parent_sha256']:return text
 update=capacity_recovery_fixture()
 if digest(text)==update['candidate_sha256']:
  assert text==update['after'],'unreviewed capacity-recovery declaration'
  text=update['before']
 else:
  assert digest(text)==update['parent_sha256'] and text==update['before'],'unreviewed capacity-recovery declaration'
 assert digest(text)==row['candidate_sha256'] and text==row['after'],'capacity recovery must restore exact 428 declaration'
 assert digest(row['before'])==row['parent_sha256']
 return row['before']

def legacy_sources():
 result={}
 for path in sorted(PATHS):
  row=fixture()['files'][path];text=(ROOT/path).read_bytes().decode('utf-8')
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
  source=project_codex428(path,(ROOT/path).read_bytes().decode('utf-8'))
  for after,before in row['hunks']:
   hunks+=1
   for changed in (source.replace(after,after+'\n// unreviewed delta\n',1),source.replace(after,after.replace('\n','\n// altered merged layer\n',1),1)):
    try:project_merged428(path,changed)
    except AssertionError:mutants+=1
    else:raise AssertionError('merged428 mutant accepted')
   try:project_merged428(path,source.replace(after,after+after,1))
   except AssertionError:mutants+=1
   else:raise AssertionError('duplicated hunk accepted')
 row=data['capacity_declaration'];update=capacity_recovery_fixture()
 assert update['before']==row['after'] and update['parent_sha256']==row['candidate_sha256']
 assert project_capacity_declaration(update['before'])==row['before']
 assert project_capacity_declaration(update['after'])==row['before']
 live=(ROOT/update['path']).read_bytes().decode('utf-8')
 from test_error_preservation432_ordinary_projection_20261225 import project_unified_recovery438
 live=project_unified_recovery438(update['path'],live)
 assert live.count(update['after'])==1,'missing or repeated reviewed capacity declaration'
 for target in (update['before'],update['after']):
  for changed in (target+'\n// extra',target+' ',target.replace('context','context ',1),target+target,target.replace('\n','\r\n')):
   assert changed!=target,'capacity mutation was a no-op'
   try:project_capacity_declaration(changed)
   except AssertionError:mutants+=1
   else:raise AssertionError('unreviewed capacity declaration mutation accepted')
 print('MERGED428_EXACT_PROJECTION_PASS files=2 hunks='+str(hunks)+' mutants='+str(mutants)+' capacity_layers=2 old locks unchanged; not native proof')
if __name__=='__main__':main()
