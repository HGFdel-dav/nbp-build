#!/usr/bin/env python3
"""Local source wiring + exact-production native fixture. No device/Keychain/API.
Native Foundation execution is NOT a UIKit/device pass. Missing Swift fails closed.
"""
from pathlib import Path
import argparse,hashlib,json,shutil,subprocess,tempfile,unittest
from test_turn_retry_entry_20261212 import declaration
ROOT=Path(__file__).resolve().parents[1];IOS=ROOT/'src/ios'
BASE='93e7c6200f93e4b0685221ea7b0218eff19aab13'
FILES={'policy':'Agent/Backup/BackupAPIKeyRestorePolicy.swift','restore':'Agent/Backup/BackupSecretsImporter.swift','import':'Agent/Backup/BackupImporter.swift','category':'Agent/Backup/BackupImporter+Categories.swift','view':'Views/Settings/BackupRestoreView.swift','tool':'Agent/MessageList/ToolDetailsDisplayPolicy.swift','caps':'Views/Chat/AssistantBlockView.swift','list':'Agent/MessageList/CollectionViewMessageListV3.swift','settings':'Views/ContentView.swift','profile':'Providers/ProviderConfigStore.swift'}
def sources():return {k:(IOS/p).read_text() for k,p in FILES.items()}
def checks(s):
 p,r,i,c,v,t,b,l,a=(s[k] for k in ['policy','restore','import','category','view','tool','caps','list','settings'])
 writer=declaration(s['profile'],'    static func restoreAPIKeyForBackup(')
 return {
 'definite_absence_before_insert':writer.count('SecItemCopyMatching(')==2 and 'guard local == errSecItemNotFound' in writer and 'default: return false' in writer,
 'keep_never_upserts':'guard replaceExisting,' in writer and writer.count('SecItemUpdate(')==1 and 'SecItemUpdate(' not in writer.split('status = SecItemAdd(',1)[-1],
 'per_restore_safe_default':'var apiKeyRestorePolicy: BackupAPIKeyRestorePolicy = .keepCurrent' in i and '@State private var apiKeyRestorePolicy: BackupAPIKeyRestorePolicy = .keepCurrent' in v,
 'confirmed_snapshot_before_task':'let policy = apiKeyRestorePolicy\n                isWorking = true\n                Task { await runImport(apiKeyPolicy: policy) }' in v,
 'ui_choice_reaches_options':'options.apiKeyRestorePolicy = selected.contains(.providers) ? apiKeyPolicy : .keepCurrent' in v,
 'options_reaches_category':'let apiKeyPolicy = options.apiKeyRestorePolicy' in c and 'importProviders(root: root, apiKeyPolicy: apiKeyPolicy)' in c,
 'category_reaches_writer':'BackupSecretsImporter.restore(from: root, apiKeyPolicy: apiKeyPolicy)' in c and 'outcome = apiKeyPolicy.restore(incoming: value,' in r,
 'write_requires_exact_readback':'return load() == value ? .restored : .failed' in p and 'if outcome == .restored { wrote = true }' in r,
 'ownership_and_invalid_data_before_key_effect':'if uniqueSecret, uniqueOwner, sameType, let value,' in r and 'outcome = apiKeyPolicy.restore(' in r and r.index('if uniqueSecret, uniqueOwner, sameType, let value,')<r.index('outcome = apiKeyPolicy.restore('),
 'counts_are_key_counts':'recordAPIKey(outcome)' in r and all('report.'+n+' = creds.'+n in c for n in ['apiKeysInBackup','apiKeysRestored','apiKeysKept','apiKeysFailed']),
 'zero_writes_visible':'LabeledContent("API keys restored", value: "\\(providers.apiKeysRestored)")' in v and 'if credsRestored > 0' not in v,
 'failure_not_claimed_success':'if providers.apiKeysFailed > 0' in v and 'not counted as restored' in v,
 'result_uses_captured_policy':'prov.apiKeyRestorePolicy == .useBackup' in v,
 'cancel_and_reselect_revoke_choice':v.count('apiKeyRestorePolicy = .keepCurrent')>=6 and 'guard let localCopyURL, !Task.isCancelled' in v,
 'independent_saved_display_setting':a.count('@AppStorage(ToolDetailsDisplayPolicy.settingsKey)')==1 and 'Toggle(AppLocalized("Show Tool Details"), isOn: $showToolDetails)' in a and 'Toggle(AppLocalized("Fold Consecutive Tool Calls"), isOn: $collapseConsecutiveToolCalls)' in a,
 'notification_reaches_consumer':'.onChange(of: showToolDetails)' in a and 'if self.toolDetailsDisplayEnabled != detailsEnabled' in l and 'self.invalidateToolDetailHeightCaches()' in l,
 'both_height_layers_invalidated':'cell?.clearCachedHeight()' in declaration(l,'        private func invalidateToolDetailHeightCaches(') and 'layout.invalidateHeight(at: i)' in declaration(l,'        private func invalidateToolDetailHeightCaches('),
 'visible_and_prefetch_real_geometry':l.count('ToolDetailsDisplayPolicy.rowHeight(')>=5 and 'ToolDetailsDisplayPolicy.cacheSuffix(isTool:' in l,
 'actual_inline_preview_and_old_tap':b.count('if showToolDetails {')==2 and b.count('ToolInlineDetailsView(block: block, toolSnapshots: toolSnapshots)')==2 and 'detailBlock = block' in b,
 'bounded_no_payload_parser':'raw.utf8.prefix(previewBytes)' in t and 'static let previewBytes = 512' in t and not any(x in t for x in ['JSONSerialization','NSLog','logger','URLSession','FileManager']),
 'official_fold_expands_to_real_details':all(q in l for q in ['struct ToolGroupRowView: View','if expandedToolGroups.contains(run.key)', 'run.memberIds.map { .assistantBlock(message.id, $0) }']) and 'ToolInlineDetailsView(' not in declaration(l,'struct ToolGroupRowView: View') and 'detailBlock = block' in b,
 'folded_geometry_and_cache':l.count('ToolGroupRowView.rowHeight') == 2 and 'static let rowHeight: CGFloat = 28' in l and 'case .toolCallGroup: continue' in declaration(l,'        private func invalidateToolDetailHeightCaches('),
 'safe_persistence_not_delete_then_add':'SecItemDelete' not in declaration(s['profile'],'    static func restoreAPIKeyForBackup(') and 'SecItemUpdate' in declaration(s['profile'],'    static func restoreAPIKeyForBackup(') and 'loadAPIKey(instanceId: instanceId) == key' in declaration(s['profile'],'    static func restoreAPIKeyForBackup('),
 'actual_checked_write_used':'ProviderKeychainHelper.restoreAPIKeyForBackup($0, instanceId: p.instanceId,' in r and 'replaceExisting: apiKeyPolicy == .useBackup' in r and 'throw NSError(domain: "BackupAPIKeyRestore", code: 1)' in r,
 'default_off_old_geometry':'static let defaultValue = false' in t and 'let base: Double = isHelperCard ? 58 : 36' in t,
 }
class Wiring(unittest.TestCase):
 def test_actual_chain(self):self.assertTrue(all(checks(sources()).values()),checks(sources()))
 def test_notify_only_and_fake_switch_are_rejected(self):
  original=sources()
  seams=[('view','options.apiKeyRestorePolicy = selected.contains(.providers) ? apiKeyPolicy : .keepCurrent','options.apiKeyRestorePolicy = .keepCurrent'),('category','apiKeyPolicy: apiKeyPolicy','apiKeyPolicy: .keepCurrent'),('restore','outcome = apiKeyPolicy.restore(','outcome = BackupAPIKeyRestorePolicy.keepCurrent.restore('),('policy','return load() == value ? .restored : .failed','return .restored'),('list','self.invalidateToolDetailHeightCaches()',''),('list','cell?.clearCachedHeight()',''),('list','layout.invalidateHeight(at: i)',''),('caps','if showToolDetails {','if false {'),('settings','.onChange(of: showToolDetails)','.onChange(of: collapseConsecutiveToolCalls)')]
  seams.extend([('profile','guard replaceExisting,','guard true,'),('restore','replaceExisting: apiKeyPolicy == .useBackup','replaceExisting: true'),('profile','guard local == errSecItemNotFound','guard true')])
  for key,old,new in seams:
   with self.subTest(seam=old):
    self.assertIn(old,original[key]);s=dict(original);s[key]=s[key].replace(old,new);self.assertFalse(all(checks(s).values()))
 def test_old_execution_menu_and_oauth_are_preserved(self):
  s=sources();old=subprocess.check_output(['git','show',BASE+':src/ios/Views/Chat/AssistantBlockView.swift'],cwd=ROOT,text=True)
  old_cap=declaration(old,'struct ToolCapsuleView: View');new_cap=declaration(s['caps'],'struct ToolCapsuleView: View')
  before=declaration(old_cap,'    var body: some View')
  after=declaration(new_cap,'    private var capsuleBody: some View').replace('    private var capsuleBody:','    var body:',1)
  self.assertEqual(before,after,'Stop/tap/Retry/copy/Undo capsule changed')
  prior=subprocess.check_output(['git','show',BASE+':src/ios/Agent/Backup/BackupSecretsImporter.swift'],cwd=ROOT,text=True)
  for source in [prior,s['restore']]:
   tail=source[source.index('            if let b64 = p.manualOAuthToken'):source.index('        logger.info("[Restore] credentials:')]
   if source is prior:expected=tail
   else:self.assertEqual(tail,expected,'OAuth/env/MCP restore changed')
 def test_catalog_and_main_source_membership(self):
  data=json.loads((IOS/'Localizable.xcstrings').read_text())['strings']
  for key in ['Show Tool Details','Tool Parameters','Tool Result','API Key Restore','Use Backup Keys','Keep Device Keys','API keys not restored']:
   self.assertTrue(data[key]['localizations']['zh-Hans']['stringUnit']['value'])
  project=(IOS/'Minis.xcodeproj/project.pbxproj').read_text()
  for name in ['ToolDetailsDisplayPolicy','BackupAPIKeyRestorePolicy']:
   self.assertEqual(project.count('/* '+name+'.swift in Sources */'),2,name)

def native_source(s):
 secret=(IOS/'Agent/Backup/BackupSecrets.swift').read_text()
 values={'ACTUAL_TOOL_POLICY':s['tool'].replace('UserDefaults.standard','FixtureSettings.defaults'),
 'ACTUAL_KEY_POLICY':s['policy'], 'ACTUAL_SECRETS_TYPE':declaration(secret,'struct BackupSecrets: Codable'),
 'ACTUAL_RESULT_TYPE':declaration(s['restore'],'    struct Result {'),
 'ACTUAL_RESTORE_METHOD':declaration(s['restore'],'    static func restore(from root:'),
 'ACTUAL_SUBSCRIPTION_METHOD':declaration(s['restore'],'    static func restoreSubscription('),
 'ACTUAL_DECODE_METHOD':declaration(s['restore'],'    private static func decode('),
 'ACTUAL_KEYCHAIN_UPSERT':declaration(s['profile'],'    static func restoreAPIKeyForBackup(')}
 text=(ROOT/'scripts/fixtures/backup_tool_details_20261214.swift').read_text()
 for name,value in values.items():
  marker='/* '+name+' */';assert text.count(marker)==1,name;text=text.replace(marker,value)
 assert '/* ACTUAL_' not in text
 return text,{n:hashlib.sha256(v.encode()).hexdigest() for n,v in values.items()}
def run_native(text,out):
 swift=shutil.which('swiftc')
 if not swift:return {'status':'NOTRUN','reason':'swiftc unavailable; source checks are not UIKit/device proof'}
 result={'status':'FAIL','runs':[]};source=out/'Native.swift';exe=out/'native-run';source.write_text(text)
 for version in ['5','6']:
  c=subprocess.run([swift,'-swift-version',version,'-parse-as-library',str(source),'-o',str(exe)],capture_output=True,text=True,timeout=180)
  (out/('swift'+version+'-compile.log')).write_text(c.stdout+c.stderr)
  assert c.returncode==0,'native compile failed; inspect persisted log'
  r=subprocess.run([str(exe)],capture_output=True,text=True,timeout=90)
  (out/('swift'+version+'-run.log')).write_text(r.stdout+r.stderr)
  assert r.returncode==0 and 'BACKUP_TOOL_DETAILS_NATIVE_PASS restore_cases=29' in r.stdout,'native case failure'
  variants={'skip_readback':text.replace('return load() == value ? .restored : .failed','return .restored'),
    'ignore_keep_guard':text.replace('guard replaceExisting,','guard true,'),
    'implicit_overwrite':text.replace('if self == .keepCurrent || local == incoming','if local == incoming'),
    'ignore_use_backup':text.replace('if self == .keepCurrent || local == incoming','if true || local == incoming'),
    'ignore_display_flag':text.replace('(FixtureSettings.defaults.object(forKey: settingsKey) as? Bool) ?? defaultValue','defaultValue'),
    'details_old_height':text.replace('(enabled ?? isEnabled) ? base + previewSpacing + previewHeight : base','base')}
  for label,changed in variants.items():
   assert changed!=text,label
   bad=out/('bad-'+label+'.swift');bad.write_text(changed)
   c=subprocess.run([swift,'-swift-version',version,'-parse-as-library',str(bad),'-o',str(exe)],capture_output=True,text=True,timeout=180)
   (out/(version+'-'+label+'-compile.log')).write_text(c.stdout+c.stderr)
   assert c.returncode==0,'mutant did not compile: '+label
   r=subprocess.run([str(exe)],capture_output=True,text=True,timeout=90)
   (out/(version+'-'+label+'-run.log')).write_text(r.stdout+r.stderr)
   assert r.returncode!=0,'unsafe native variant survived: '+label
  result['runs'].append({'swift':version,'restore_cases':29,'native_mutants_rejected':len(variants)})
 result['status']='PASS_FOUNDATION_SYNTHETIC_STORAGE_ONLY';return result
if __name__=='__main__':
 p=argparse.ArgumentParser();p.add_argument('--offline',action='store_true');p.add_argument('--require-native',action='store_true');p.add_argument('--result',type=Path);a=p.parse_args()
 if a.offline and a.require_native:raise SystemExit('Choose offline OR required native')
 out=a.result.parent if a.result else ROOT.parent/'checks/new';out.mkdir(parents=True,exist_ok=True)
 s=sources();suite=unittest.defaultTestLoader.loadTestsFromTestCase(Wiring);r=unittest.TextTestRunner(verbosity=2).run(suite)
 text,pieces=native_source(s);(out/'Native.swift').write_text(text)
 result={'source_checks':checks(s),'source_suite':r.wasSuccessful(),'native':{'status':'NOTRUN_OFFLINE_MODE'},
 'declarations_sha256':pieces,'UIKit':'NOTRUN','device_Keychain':'NOTRUN','real_backup_restore':False,'network':False}
 rc=0 if r.wasSuccessful() else 1
 if rc==0 and a.require_native:
  try:result['native']=run_native(text,out)
  except Exception as error:result['native']={'status':'FAIL','reason':str(error)};rc=1
  if result['native']['status']=='NOTRUN':rc=2
 result['exit_code']=rc
 if a.result:a.result.write_text(json.dumps(result,ensure_ascii=False,indent=2)+'\n')
 print('LOCAL_SOURCE_SUITE',r.wasSuccessful(),'contracts',len(result['source_checks']),'native',result['native']['status'],'exit',rc)
 raise SystemExit(rc)
