#!/usr/bin/env python3
"""Both provider pages: scoped notifications, real snapshot and worker bodies.
Portable checks are SOURCE checks, never claimed as Swift/native/UI execution.
"""
from pathlib import Path
import argparse,hashlib,json,os,platform,re,shutil,subprocess,tempfile
ROOT=Path(__file__).resolve().parents[1];FIX=ROOT/'scripts/fixtures'
QN='src/ios/Providers/ProviderQuotaService.swift';LN='src/ios/Views/Providers/ProviderInstancesView.swift';DN='src/ios/Views/Providers/ProviderInstanceDetailView.swift'
Q=(ROOT/QN).read_text();L=(ROOT/LN).read_text();D=(ROOT/DN).read_text()
BASE=json.loads((FIX/'provider_pages_perf_baseline_20261201.json').read_text())
def part(s,a,b):return s.split(a,1)[1].split(b,1)[0]
def declaration(s,marker):
 start=s.index(marker);end=s.index('{',start)+1;depth=1
 while depth:
  if s[end]=='{':depth+=1
  if s[end]=='}':depth-=1
  end+=1
 return s[start:end]
def unprivate(s):return re.sub(r'\b(?:fileprivate|private)(?:\(set\))?\s+','',s)
def verify_service_scope(q):
 from test_completion_projection_20261215 import project_reviewed_display438
 q=project_reviewed_display438(QN,q)
 # Only undo the exact two changes in quota scale persistence. The existing
 # service digest below still covers all other code, including transport.
 current='''    @MainActor private static func storeScale(_ value: Double, root: String) {
        guard value.isFinite, value > 0 else { return }
        let defaults = UserDefaults.standard
        let key = scalePrefix + root
        // A cache refresh with identical metadata must not notify every observer.
        guard defaults.double(forKey: key) != value else { return }
        defaults.set(value, forKey: key)
    }'''
 prior='''    private static func storeScale(_ value: Double, root: String) {
        guard value > 0 else { return }
        UserDefaults.standard.set(value, forKey: scalePrefix + root)
    }'''
 call='            await Self.storeScale(fresh.quotaPerUnit, root: root)'
 assert q.count(current)==q.count(call)==1, 'Scale update is not main-actor isolated and deduplicated'
 q=q.replace(current,prior).replace(call,call.replace('await ',''))
 # Inverse only the allowed notification edits. ALL original transport, timing,
 # disk storage, pricing cache/parser/setters and credential code must match.
 restored=re.sub(r'// BEGIN PROVIDER_DISPLAY_CHANGES\n.*?// END PROVIDER_DISPLAY_CHANGES\n\n','',q,flags=re.S)
 for _ in range(2):
  start=restored.index('    static let displayDidChange =')
  m='    @MainActor private func queueDisplayChange('
  at=restored.index(m,start);func=declaration(restored[at:],m)
  end=at+len(func)+1
  restored=restored[:start]+restored[end:]
 restored=restored.replace('Task { @MainActor in self.queueDisplayChange(nil) }','Task { @MainActor in self.revision += 1 }')
 restored=restored.replace('Task { @MainActor in self.queueDisplayChange(instanceId) }','Task { @MainActor in self.revision += 1 }')
 restored=restored.replace('DispatchQueue.main.async { self.queueDisplayChange(instanceId) }','DispatchQueue.main.async { self.revision += 1 }')
 restored=restored.replace('await MainActor.run { self.queueDisplayChange(instance.id) }','await MainActor.run { self.revision += 1 }')
 assert hashlib.sha256(restored.encode()).hexdigest()==BASE['quota_service_original_sha256'],'Non-notification service behavior changed'

def checks(q=Q,l=L,d=D):
 row=declaration(l,'private struct InstanceRow: View')
 loader=part(d,'// BEGIN QUOTA_DETAIL_SNAPSHOT_LOADER','// END QUOTA_DETAIL_SNAPSHOT_LOADER')
 display=part(d,'// BEGIN PROVIDER_DETAIL_DISPLAY_LOADER','// END PROVIDER_DETAIL_DISPLAY_LOADER')
 page=d[d.index('struct ProviderInstanceDetailView:'):d.index('private struct RateOverrideSheet:')]
 pure=part(q,'// BEGIN PROVIDER_DISPLAY_CHANGES','// END PROVIDER_DISPLAY_CHANGES')
 out={
  'quota scoped publications':all(s in q for s in ['self.queueDisplayChange(instanceId)','self.queueDisplayChange(nil)']),
  'wildcard kept only for global reset':'self.queueDisplayChange(nil)' in declaration(q,'private func invalidateAll(') and 'self.queueDisplayChange(instanceId)' in declaration(q,'func invalidate(instanceId:'),
  'post-commit main queue relay':'DispatchQueue.main.async' in pure and pure.index('self.didPublish()')<pure.index('NotificationCenter.default.post'),
  'scoped versions independent':'max(globalVersion, versions[id] ?? 0)' in pure,
  'coalesced pending IDs':'private var pending = Set<String>()' in pure and 'guard !scheduled else { return }' in pure,
  'list no global subscription':'quotaService.$revision' not in row and 'ProviderQuotaService.displayDidChange' in row,
  'list filters other ID':'note.object == nil || note.object as? String == instance.id' in row,
  'threshold changes only':'.map { _ in ProviderQuotaService.lowThresholdUSD }' in row and '.removeDuplicates()' in row,
  'row version is per instance':'quotaService.displayRevision(for: instance.id)' in row and 'ProviderQuotaService.shared.displayRevision(for: scope.instanceId) == revision' in l,
  'list existing single bounded worker':'guard projectionTask == nil, let request = pending' in l and 'if display != value { display = value }' in l,
  'detail not global ObservedObject':not any(s in page for s in ['@ObservedObject private var quotaService','@ObservedObject private var pricingService','.onChange(of: quotaService.revision)']),
  'detail quota and pricing filters':page.count('note.object == nil || note.object as? String == instance.id')>=3 and 'ProviderQuotaService.displayDidChange' in page and 'ProviderPricingService.displayDidChange' in page,
  'detail same display does not publish':'if !snapshot.hasSameDisplay(as: value) { snapshot = value }' in loader,
  'latest receipts retained':'latestSnapshot = value' in loader and 'latestSnapshot.rows.first' in loader and 'quotaTokenTarget = quotaDetail.row(for: row.id)' in page,
  'cancel clears both snapshots':'publish(Snapshot())' in declaration(loader,'func cancel()'),
  'detail generation and scope retained':'scope == request.scope && generation == request.generation' in loader and 'guard projectionTask == nil, pending != nil' in loader,
  'model body no rank or store scan':'detailDisplay.snapshot.entries' in declaration(page,'private func modelListSection(') and 'store.entries(for: instance.id)' not in page,
  'model loading not reported empty':'if !detailDisplay.snapshot.ready' in page,
  'pricing reads off main':all(s not in page for s in ['pricingService.pricing(','pricingService.rateOverride(','pricingService.summary(']),
  'display worker does real sort':'Task.detached(priority: .userInitiated)' in display and 'ModelReleaseIndex.rank(' in display and 'ModelsDevAPI.releaseIndex()' in display,
  'single worker with pending latest':'guard task == nil, let request = pending' in display and 'configured = request; pending = request' in display,
  'same input coalesces':'old.entries == entries, old.pricingRevision == pricingRevision' in display,
  'late result rechecks all identities':all(s in display for s in ['!Task.isCancelled, self.generation == request.generation','self.configured?.instance == request.instance','ProviderConfigStore.shared.instance(for: request.instance.id) == request.instance','== request.entries','== request.pricingRevision']),
  'cancel retains physical slot':'task = nil' not in declaration(display,'func cancel()'),
  'pricing fetch remains guarded':'await ProviderDetailDisplayLoader.hasCachedPricing(for: instance.id)' in page and 'guard !Task.isCancelled, !cached,' in page and 'try? await pricingService.refresh(for: instance)' in page,
  'manual and automatic quota requests preserved':'quotaDetail.refresh(for: instance, multi: multiKeyOn)' in page and 'quotaService.refreshAllIfNeeded(instances: [instance])' in row,
  'global display rate invalidates':'.onChange(of: displayDefaultRate)' in page and 'projectDetailDisplay(instance, force: true)' in page,
 }
 assert all(out.values()),[k for k,v in out.items() if not v]
 return out

def native_source():
 snapshot=declaration(D,'    struct Snapshot {')
 publish=D[D.index('    @Published private(set) var snapshot = Snapshot()'):D.index('    @Published private(set) var refreshing = false')]
 text=(FIX/'provider_pages_perf_support_20261201.swift').read_text()
 text=text.replace('// PRODUCTION_QUOTA_TYPES',declaration(Q,'    struct QuotaInfo {')+'\n'+declaration(Q,'    struct KeyQuota:'))
 text=text.replace('// PRODUCTION_DISPLAY_RELAY',part(Q,'// BEGIN PROVIDER_DISPLAY_CHANGES','// END PROVIDER_DISPLAY_CHANGES'))
 text=text.replace('// PRODUCTION_SNAPSHOT',unprivate(snapshot),1).replace('// PRODUCTION_SNAPSHOT_PUBLISH',unprivate(publish))
 text=text.replace('// PRODUCTION_DETAIL_DISPLAY',unprivate(part(D,'// BEGIN PROVIDER_DETAIL_DISPLAY_LOADER','// END PROVIDER_DETAIL_DISPLAY_LOADER')))
 return text+(FIX/'provider_pages_perf_cases_20261201.swift').read_text()

def run(cmd,log,timeout=180):
 with log.open('w') as f:
  try:return subprocess.run(cmd,stdout=f,stderr=subprocess.STDOUT,timeout=timeout).returncode
  except subprocess.TimeoutExpired:return 124

def main():
 p=argparse.ArgumentParser(description=__doc__);p.add_argument('--evidence',type=Path);p.add_argument('--require-native',action='store_true');a=p.parse_args()
 out=a.evidence or Path(tempfile.mkdtemp(prefix='provider-pages-perf-'));out.mkdir(parents=True,exist_ok=True)
 c=checks();verify_service_scope(Q)
 # Preserve every old protected digest; only the exact reviewed 439 display
 # addition may be projected away. Run its mutation checks in this same gate.
 from test_provider_model_row439 import project_reviewed_model_row439, verify_projection
 model_row439 = verify_projection()
 for name,markers in BASE['protected'].items():
  source=(ROOT/name).read_text()
  for marker,expected in markers.items():
   actual=declaration(source,marker)
   actual=project_reviewed_model_row439(name,marker,actual)
   if name==DN and marker=='private func codexClientMaskSection(':
    from test_completion_projection_20261215 import project_completion428
    actual=project_completion428(name,actual)
   assert hashlib.sha256(actual.encode()).hexdigest()==expected,(name,marker)
 mutants=[]
 for label,bad in [('background-scale',Q.replace('@MainActor private static func storeScale','private static func storeScale')),('repeat-scale',Q.replace('guard defaults.double(forKey: key) != value','guard true')),('missing-await',Q.replace('await Self.storeScale','Self.storeScale')),('different-scale-key',Q.replace('"quota.qpu."','"invalid."'))]:
  assert bad!=Q,label
  try:verify_service_scope(bad)
  except AssertionError:mutants.append({'name':label,'static_rejected':True,'Swift_executed':False})
  else:raise AssertionError(label)
 for label,q,l,d in [
  ('global-row-version',Q,L.replace('ProviderQuotaService.shared.displayRevision(for: scope.instanceId) == revision','ProviderQuotaService.shared.revision == revision'),D),
  ('unfiltered-row',Q,L.replace('guard note.object == nil || note.object as? String == instance.id else { return }','// no scope filter'),D),
  ('equal-republish',Q,L,D.replace('if !snapshot.hasSameDisplay(as: value) { snapshot = value }','snapshot = value')),
  ('sync-pricing',Q,L,D.replace('siteRate: detailDisplay.snapshot.siteRate','siteRate: pricingService.pricing(for: instance.id)?.exchangeRate')),
  ('late-display',Q,L,D.replace('!Task.isCancelled, self.generation == request.generation','true'))]:
  rejected=False
  try:checks(q,l,d)
  except AssertionError:rejected=True
  assert rejected,label
  mutants.append({'name':label,'static_rejected':True,'Swift_executed':False})
 src=native_source();file=out/'provider-pages.swift';file.write_text(src)
 result={'source_checks':c,'service_inverse_exact':True,'protected_actions':sum(len(x) for x in BASE['protected'].values()),'model_row439_projection':model_row439,'static_mutants':mutants,'source_sha256':{n:hashlib.sha256((ROOT/n).read_bytes()).hexdigest() for n in [QN,LN,DN]},'native_runs':[],'native_status':'NOT_RUN','device':False,'network':False,'native_UI':False}
 required=a.require_native or os.environ.get('V64R_REQUIRE_SWIFT')=='1';cc=shutil.which('swiftc')
 if not cc or platform.system()!='Darwin':
  result['native_reason']='Apple Swift/Combine toolchain unavailable';result['exit']=2 if required else 0
 else:
  variants=[('production',src,True),('global-version',src.replace('max(globalVersion, versions[id] ?? 0)','sequence'),False),('all-display-equal',src.replace('enabled == other.enabled && usage == other.usage && displayRows == other.displayRows','true'),False)]
  for name,text,valid in variants:
   f=out/(name+'.swift');f.write_text(text);exe=out/name
   compiled=run([cc,'-swift-version','5','-parse-as-library',str(f),'-o',str(exe)],out/(name+'-compile.log'))
   executed=run([str(exe)],out/(name+'-run.log'),45) if compiled==0 else None
   result['native_runs'].append({'name':name,'compile_exit':compiled,'runtime_exit':executed})
   (out/'RESULT.json').write_text(json.dumps(result,indent=2))
   assert compiled==0 and (executed==0 if valid else executed not in (None,0,124)),(name,compiled,executed)
   if valid:assert 'PROVIDER_PAGES_NATIVE_PASS' in (out/(name+'-run.log')).read_text()
  result['native_status']='PASS (real production bodies, mocked catalog/store, not UI runtime)';result['exit']=0
 (out/'RESULT.json').write_text(json.dumps(result,ensure_ascii=False,indent=2));print(json.dumps(result,ensure_ascii=False));return result['exit']

if __name__=='__main__':raise SystemExit(main())
