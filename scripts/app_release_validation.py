#!/usr/bin/env python3
"""Local-only build preparation. NO GitHub API, release/tag/feed or recovery writes."""
from pathlib import Path
import json,os
import app_release as release
ROOT=Path(__file__).resolve().parents[1]
def prepare(root,env_file):
 root=Path(root);m=json.loads((root/'scripts/app-release-validation-only.json').read_text())
 c=release.config(root/'scripts/app-release.json')
 if set(m)!={'schema','mode','build','publication_allowed','reason'} or m['schema']!=1 or m['mode']!='build-verify-only' or m['publication_allowed'] is not False or type(m['build']) is not int or m['build']!=c['build']:
  raise RuntimeError('invalid validation-only build declaration')
 values={'APP_MODE':'build','APP_BUILD':str(c['build']),'APP_IPA':release.ipa_name(c),'APP_PUBLISH_ALLOWED':'0'}
 with Path(env_file).open('a') as f:
  for k,v in values.items():
   if '\n' in v or '\r' in v:raise RuntimeError('invalid build environment')
   f.write(k+'='+v+'\n')
 print('BUILD VALIDATION ONLY:',c['build'],'; no feed/tag/release writes; no installation')
 return values
if __name__=='__main__':prepare(ROOT,os.environ['GITHUB_ENV'])
