#!/usr/bin/env python3
"""Exact fixed inverse for two approved features + original Codex-switch UI.
Old baseline assertions stay independent, while new actual wire/display guards
run on live production. No generated allowed hunks at validation time.
"""
from pathlib import Path
import hashlib,json
ROOT=Path(__file__).resolve().parents[1]
SHA='4464d3bca9af19cb1eddc2da98b3a4d30ef781653d6ad8661a4a50d128f2f888'
def sha(value):return hashlib.sha256(value.encode() if isinstance(value,str) else value).hexdigest()
def fixture():
 raw=(ROOT/'scripts/fixtures/feature_completion428.projection.json').read_bytes()
 assert sha(raw)==SHA,'unreviewed completion fixture'
 data=json.loads(raw);assert data['base']=='93e7c6200f93e4b0685221ea7b0218eff19aab13'
 assert len(data['files'])==4
 return data

def project_completion428(path,text,*,check_file=True):
 row=fixture()['files'][path]
 if sha(text)==row['prior_sha256']:return text
 for after,before in row['hunks']:
  assert after and before and after!=before and text.count(after)==1,'Approved completion hunk must be exact and unique: '+path
  text=text.replace(after,before,1)
 if check_file:assert sha(text)==row['prior_sha256'],'unreviewed difference outside approved feature: '+path
 return text

if __name__=='__main__':
 from test_turn_retry_entry_20261212 import declaration
 rejected=0
 for path,row in fixture()['files'].items():
  live=(ROOT/path).read_text()
  if 'declaration' in row:live=declaration(live,row['declaration'])
  assert sha(live)==row['current_sha256'],path
  assert sha(project_completion428(path,live))==row['prior_sha256'],path
  for after,before in row['hunks']:
   for bad in [live.replace(after,after+'\n// extra unreviewed change\n',1),live.replace(after,after+after,1)]:
    try:project_completion428(path,bad)
    except AssertionError:rejected+=1
    else:raise AssertionError('unauthorized feature mutation accepted')
 print('COMPLETION_INVERSE_PASS files=4 rejected='+str(rejected)+' exact previous bytes; not UIKit or Keychain proof')
