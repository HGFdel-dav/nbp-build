#!/usr/bin/env python3
"""Verify UserAsk English/zh-Hans coverage and exact official-catalog insertion."""
import hashlib,json,re,subprocess,sys
from pathlib import Path
ROOT=Path(__file__).resolve().parents[1]; IOS=ROOT/'src/ios'; CAT=IOS/'Localizable.xcstrings'
RECEIPT=ROOT/'scripts/userask-official-localizations-433.json'
FILES=['Agent/Chat/UserAskCore.swift','Agent/Chat/UserAskSettings.swift','Agent/Chat/UserAskStores.swift','Agent/Chat/UserAskCenter.swift','Agent/Chat/AIChatViewModel+UserAsk.swift','Views/Chat/UserAskCardView.swift','Views/Chat/UserAskCompat.swift','Views/Chat/UserAskBlockCardView.swift','Views/Settings/ToolsSettingsView.swift']
BASE_COMMIT='22e404f4cbbee76cffa3ba8b3df5aa87e2b8ab96'
PAT=re.compile(r'AppLocalized(?:Format)?\("((?:[^"\\]|\\.)*)"')
ROW=re.compile(rb'^\s*("(?:[^"\\]|\\.)*")\s*:')
def keys(text):
 out=set()
 for line in text.splitlines():
  for m in PAT.finditer(line.split('//',1)[0]):out.add(m.group(1).replace('\\"','"').replace('\\\\','\\'))
 return out
def main():
 raw=CAT.read_bytes(); catalog=json.loads(raw)['strings']; receipt=json.loads(RECEIPT.read_text())
 base=subprocess.check_output(['git','show',BASE_COMMIT+':src/ios/Localizable.xcstrings'],cwd=ROOT)
 # Later 438 localization layers are independently pinned by the completion
 # projection. Remove only those exact layers before checking the 433 UserAsk
 # insertion; do not compare the 433 baseline against the live merged catalog.
 from test_completion_projection_20261215 import project_build438_localizable
 projected=project_build438_localizable('src/ios/Localizable.xcstrings',raw)
 if isinstance(projected,str): projected=projected.encode('utf-8')
 approved=subprocess.check_output(['git','show','661a40471aa8b534a51dd108fe7735e5d79b5973:src/ios/Localizable.xcstrings'],cwd=ROOT)
 assert projected==approved,'approved later localization layers changed'
 check_raw=projected
 assert receipt['official_commit']=='57175b9857124d18e942a7040641f81a3be67a12'
 assert receipt['official_catalog_sha256']=='1e28855a1e3974a86aecad442b990f61b18b6b97579f353d01ded349a41c3444'
 assert hashlib.sha256(base).hexdigest()==receipt['host_base_sha256'],'host localization base changed'
 marker=b'  },\n  "version"'; bp=base.rfind(marker); cp=check_raw.rfind(marker); assert bp>=0 and cp>=0
 expected_prefix=base[:bp]
 assert expected_prefix.endswith(b'}\n')
 expected_prefix=expected_prefix[:-2]+b'},\n'
 assert check_raw.startswith(expected_prefix),'host catalog prefix changed beyond trailing comma'
 assert check_raw[cp:]==base[bp:],'host catalog suffix changed'
 added_lines=check_raw[len(expected_prefix):cp].splitlines(); added={}
 for line in added_lines:
  m=ROW.match(line)
  assert m is not None,line[:100]
  added[json.loads(m.group(1))]=line
 assert set(added)==set(receipt['added_entries']),'official insertion keys differ from receipt'
 assert len(added)==46,'expected exactly 46 appended official strings'
 for key,digest in receipt['added_entries'].items():
  value=catalog[key]; canon=json.dumps(value,ensure_ascii=False,sort_keys=True,separators=(',',':')).encode()
  assert hashlib.sha256(canon).hexdigest()==digest,(key,'official translation bytes changed')
 current=set(); previous=set()
 for rel in FILES:
  text=(IOS/rel).read_text(); current|=keys(text)
  try:old=subprocess.check_output(['git','show',BASE_COMMIT+':src/ios/'+rel],cwd=ROOT,stderr=subprocess.DEVNULL,text=True)
  except subprocess.CalledProcessError:old=''
  previous|=keys(old)
 new=current-previous; missing=sorted(k for k in new if k not in catalog or not {'en','zh-Hans'}.issubset(catalog[k].get('localizations',{})))
 if missing:print('USERASK433_LOCALIZATION_FAIL',json.dumps(missing,ensure_ascii=False));return 1
 print(f'USERASK433_LOCALIZATION_PASS new={len(new)} copied={len(added)}; all en+zh-Hans; existing entries preserved (final separator adjusted)')
 return 0
if __name__=='__main__':sys.exit(main())
