#!/usr/bin/env python3
"""Local source contracts for importing official EnvVar transfer safely."""
from pathlib import Path
import json, re, hashlib, subprocess, unittest, sys, copy
ROOT=Path(__file__).resolve().parents[1]
IOS=ROOT/'src/ios'
store=(IOS/'Shared/EnvVarStore.swift').read_text()
view=(IOS/'Views/Settings/EnvironmentVariablesView.swift').read_text()
preview=(IOS/'Views/Settings/EnvVarImportPreview.swift').read_text()
transfer=(IOS/'Views/Settings/EnvVarTransferViews.swift').read_text()
proj=(IOS/'Minis.xcodeproj/project.pbxproj').read_text()
parser=(IOS/'Shared/EnvVarImport.swift').read_text()
exporter=(IOS/'Shared/EnvVarExport.swift').read_text()
def check(name,ok):
 print(('PASS ' if ok else 'FAIL ')+name)
 if not ok: raise SystemExit(1)
check('official parser size limit is 1MiB', 'static let maxBytes = 1 << 20' in parser)
check('official parser caps 500 rows', 'static let maxEntries = 500' in parser)
check('official export supports template/base64/plain', 'case template, base64, plain' in exporter)
check('metadata only uses FileDocument at user-chosen destination', 'fileExporter' in transfer and 'FileDocument' in transfer and '.write(to:' not in transfer)
check('secret-bearing export requires confirmation', 'Export Usable Secrets?' in transfer and 'if mode.carriesValues { pending = destination }' in transfer)
check('clipboard is local with expiry', 'localOnly: true' in transfer and 'expirationDate' in transfer and 'lifetime: TimeInterval = 120' in transfer)
check('file import checks size before reading', 'values.fileSize' in view and 'EnvVarImport.maxBytes' in view)
check('clipboard and file import both preview before writes', 'startImport(text:' in view and '.sheet(item: $importPreview)' in view and 'EnvVarImportPreview' in view)
check('cancel dismisses without writes', 'Button(AppLocalized("Cancel")) { dismiss() }' in preview and 'store.importBatch' not in view.split('private func startImport',1)[0])
check('preview masks secrets until user reveals them', 'revealed.contains(id) ? value : EnvVarRedactor.mask(value)' in preview)
check('invalid raw name is not rendered until reveal', 'row.status == .invalidKey && !revealed.contains(row.id)' in preview)
check('save cancellation and closing drop document reference', '.onChange(of: showingSavePanel)' in transfer and 'if !presented { document = nil }' in transfer and '.onDisappear {\n            pending = nil\n            document = nil' in transfer)
check('all writes read back again before metadata', 'for item in rollback {\n                guard try Self.transferValue(forKey: item.key) == item.written' in store)
check('no unverified app-container promise', 'it is never written into the app' not in exporter and 'staging and cleanup have' in exporter)
def guards(s, v, t):
 return {
  'stale UUID and value rejected': 'matches == expectedEntryIDs[key]' in s and 'old == expectedExisting[key]' in s,
  'locked/error distinct from absence': 'status == errSecItemNotFound { continue }' in s and 'throw TransferError.keychain' in s,
  'value readback checked': 'guard try Self.transferValue(forKey: key) == row.value else' in s,
  'independent atomic metadata write': 'try persistImportedEntries(proposed)' in s and 'try data.write(to: fileURL, options: .atomic)' in s,
  'rollback checked without clobbering concurrent new value': 'else if current == item.written' in s and 'if restored { restored = try Self.transferValue' in s,
  'existing note and activation not changed': 'proposed[index].note =' not in s and 'disabledEntryIDs =' not in s[s.index('func importBatch('):s.index('    /// Update only',s.index('func importBatch('))],
  'import value policy preserves 426': 'Self.importStoredForm(row.value) == row.value' in s and 'EnvVarStore.importStoredForm(rows[i].value)' in v,
  'bounded file read': 'read(upToCount: EnvVarImport.maxBytes + 1)' in v,
  'export reader refuses missing/error': 'try store.transferSnapshot' in t and 'Nothing was exported.' in t and 'snapshot.values[entry.key] != nil' in t,
  'cross-file export type visible': 'struct EnvVarExportSheet: View' in t and 'private struct EnvVarExportSheet: View' not in t,
 }
for name,ok in guards(store,view,transfer).items(): check(name,ok)
for name,old,new,which in [
 ('stale UUID','matches == expectedEntryIDs[key]','true','s'),
 ('stale value','old == expectedExisting[key]','true','s'),
 ('write readback','guard try Self.transferValue(forKey: key) == row.value else','guard true else','s'),
 ('concurrent rollback','else if current == item.written','else if true','s'),
 ('file cap','read(upToCount: EnvVarImport.maxBytes + 1)','readToEnd()','v'),
 ('export error','snapshot.values[entry.key] != nil','true','t'),
 ('private type','struct EnvVarExportSheet: View','private struct EnvVarExportSheet: View','t'),
]:
 parts={'s':store,'v':view,'t':transfer}; assert old in parts[which]
 parts[which]=parts[which].replace(old,new)
 check('reject static bad variant '+name, not all(guards(**{'s':parts['s'],'v':parts['v'],'t':parts['t']}).values()))
check('private-update credential revision hooks are preserved', 'notePrivateUpdateCredentialMutation(key)' in store)
check('old EnvVar add/update UI still exists', 'EnvVarFormSheet(mode: .add' in view and 'EnvVarFormSheet(\n                mode: .edit' in view)
check('PBX source names have expected six references (not duplicate counts)', all(proj.count(n)==6 for n in ('EnvVarImport.swift','EnvVarExport.swift','EnvVarImportPreview.swift','EnvVarTransferViews.swift')))
# This fixture is a direct copy of the official shared-vector cases.
for filename,key in [('dotenv-cases.json','cases'),('export-cases.json','cases')]:
 p=ROOT/'src/shared/envvars'/filename
 data=json.loads(p.read_text())
 check(f'official {filename} has 12+ conformance vectors',len(data[key])>=12)

# Compatibility after the explicitly approved test-reader addition: the complete
# original TestCase (every old assertion), body/sql scanners and BASELINE stay
# identical. Execute the OLD bytes too, against a proven locale-only projection.
oldtest=ROOT/'scripts/test_appstore115_lowrisk_160651.py'
oldbytes=subprocess.check_output(['git','show','46c1180a5f6aa7b0a8ecc6a440794bd26251b367:scripts/test_appstore115_lowrisk_160651.py'],cwd=ROOT)
import ast
oldtree=ast.parse(oldbytes); newtree=ast.parse(oldtest.read_bytes())
def definition(tree, name):
 return ast.dump(next(n for n in tree.body if getattr(n,'name',None)==name),include_attributes=False)
for name in ('LowRisk115Contracts','body','sql'):
 check('original lowrisk assertions/scanners unchanged '+name,definition(oldtree,name)==definition(newtree,name))
base=json.loads(subprocess.check_output(['git','show','46c1180a5f6aa7b0a8ecc6a440794bd26251b367:src/ios/Localizable.xcstrings'],cwd=ROOT))
# Reuse only the approved readers, never the new TestCase. Original code runs below.
readers={'ROOT':ROOT,'json':json,'subprocess':subprocess}
parts=[n for n in newtree.body if isinstance(n,ast.FunctionDef) and n.name in ('before_438_additions','before_438_form','body')]
assert len(parts)==3
exec(compile(ast.Module(parts,type_ignores=[]),str(oldtest),'exec'),readers)
# A new parse is already private; avoid a third full catalogue on constrained hosts.
projected=json.loads(readers['before_438_additions']((IOS/'Localizable.xcstrings').read_text()))
for key,obj in base['strings'].items():
 got=projected['strings'][key]
 extra=set(got.get('localizations',{}))-set(obj.get('localizations',{}))
 check_ok=extra<= {'ar','fa'}
 if not check_ok: raise AssertionError('unexpected locale mutation '+key)
 for loc in extra: del got['localizations'][loc]
 if got!=obj: raise AssertionError('preexisting translation changed '+key)
check('all preexisting translations preserved; only ar/fa additive',True)
ns={'__name__':'legacy_contract_import','__file__':str(oldtest)}
saved=sys.argv;sys.argv=[str(oldtest)]
try: exec(compile(oldbytes,str(oldtest),'exec'),ns)
finally: sys.argv=saved
real_source=ns['source']
def projected_source(path,ref=None):
 if path=='Localizable.xcstrings' and ref is None: return json.dumps(projected)
 return real_source(path,ref)
ns['source']=projected_source
ns['UI']=readers['before_438_form'](ns['UI'])
result=unittest.TextTestRunner(verbosity=2).run(unittest.defaultTestLoader.loadTestsFromTestCase(ns['LowRisk115Contracts']))
check('all 15 original assertions pass after pinned locale and deep-link form inverse',result.wasSuccessful())
for name,sha in [('dotenv-cases.json','e2f6f07b64a0401bb542e826e015a5418d709074e00220804f3b08a321b82298'),('export-cases.json','c8b818455889fd0bcc87d8f408e270bf2b2c760613df27882529914191c2ad77')]:
 check('official vector SHA256 '+name,hashlib.sha256((ROOT/'src/shared/envvars'/name).read_bytes()).hexdigest()==sha)
print('SOURCE + ORIGINAL PYTHON/SQL ONLY; Swift parser/export/store/Keychain/UI tests NOT RUN')
