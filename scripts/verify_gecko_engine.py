#!/usr/bin/env python3
"""Reject stale/unbound Gecko binaries before link or product staging."""
from pathlib import Path
import hashlib,json,sys
if not __debug__:raise SystemExit('REFUSED: assertion checks disabled')
root=Path(__file__).resolve().parents[1]/'deps/GeckoBrowser/Engine'
r=json.loads((root/'PROVENANCE.json').read_text())
assert r['firefox']=='9c70d5d48c866afc2e581d6b7ff6de98a1371d99'
assert r['reynard']=='337bc70141cbe52f2a6d57ff50f051f12041a53e'
assert r['SDK']=='26.0' and r['embedding']=='MinisGeckoUIKitMain-v1' and r['build_executed']
a=r['source_receipt']['adaptations']
assert a['configured_sdk_floor_port']=='none'
assert a['transport']=='real context-owner and receiver handoff; no decoder hook'
assert a['sandbox_policy']=='explicit legacy-extension-v1; restricted not applied; actual boundary unverified'
assert a.get('adapter_inputs')=={n:hashlib.sha256((root.parent/'Transport/Engine'/n).read_bytes()).hexdigest() for n in ['adapt_gecko_transport.py','NSExtensionUtils.mm']},'engine built from another adapter'
for name,want in r['files'].items():
 p=root/name
 assert not p.is_symlink() and root.resolve() in p.resolve().parents
 h=hashlib.sha256()
 with p.open('rb') as f:
  for b in iter(lambda:f.read(65536),b''):h.update(b)
 assert h.hexdigest()==want,name
for name in ['dist/bin/XUL','dist/bin/application.ini','dist/bin/omni.ja','dist/include/GeckoView/GeckoViewSwiftSupport.h','dist/include/GeckoView/IOSBootstrap.h','default-theme/manifest.json']:
 assert (root/name).is_file(),name
print(json.dumps({'status':'GECKO_ENGINE_INPUT_BOUND','files':len(r['files']),'device_validated':False}))
