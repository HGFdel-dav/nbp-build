#!/usr/bin/env python3
"""Independent exact capacity428 inverse layer; old 427/426/425/389 locks unchanged."""
from pathlib import Path
import hashlib,json,subprocess
ROOT=Path(__file__).resolve().parents[1]
SHA='67dfdf67d708f771c51fd3ed799b09f8242b6e461957983fe5c12ccb461d93b9'
BASE='93e7c6200f93e4b0685221ea7b0218eff19aab13'
def fixture():
 raw=(ROOT/'scripts/fixtures/capacity428.projection.json').read_bytes()
 assert hashlib.sha256(raw).hexdigest()==SHA,'changed capacity428 frozen fixture'
 data=json.loads(raw);assert data['parent']==BASE
 assert set(data['files'])=={'src/ios/Providers/OpenAI/OpenAIProvider.swift','src/ios/Providers/OpenAI/OpenAIAgentProvider.swift'}
 return data['files']
def project_capacity428(path,text,*,check_file=True):
 from test_batch428_projection import project_merged428
 return project_merged428(path,text,check_file=check_file)
def main():
 rejected=0
 from test_batch428_projection import fixture as merged_fixture
 for path,row in merged_fixture()['files'].items():
  from test_codex_projection_20261214 import project_codex428
  text=project_codex428(path,(ROOT/path).read_text());assert hashlib.sha256(text.encode()).hexdigest()==row['candidate_sha256']
  parent=subprocess.check_output(['git','show',BASE+':'+path],cwd=ROOT).decode()
  assert project_capacity428(path,text)==parent
  for after,before in row['hunks']:
   for mutated in [text.replace(after,after+'\n// unauthorized delta\n',1),text.replace(after,after.replace('\n','\n// changed capacity layer\n',1),1)]:
    try:project_capacity428(path,mutated)
    except AssertionError:rejected+=1
    else:raise AssertionError('mutant survived exact428 projection')
 print('CAPACITY428_PROJECTION_PASS files=2 hunks=2 mutants='+str(rejected)+'; exact byte proof only')
if __name__=='__main__':main()
