#!/usr/bin/env python3
"""Exact production picker worker tests; native is mandatory on CI, never fake PASS."""
import argparse,hashlib,json,os,platform,shutil,subprocess,tempfile
from pathlib import Path
R=Path(__file__).resolve().parents[1];I=R/'src/ios'
S=(I/'Views/Providers/UnifiedModelPicker.swift').read_text()
BASE='8262dc6bbe33cce382c2f8269984d1678a1131d7'
def decl(s, marker):
 a=s.index(marker); b=s.index('{',a); depth=1;c=b+1
 while depth:
  if s[c]=='{':depth+=1
  if s[c]=='}':depth-=1
  c+=1
 return s[a:c]
def old(path, base=BASE):return subprocess.check_output(['git','show',base+':src/ios/'+path],cwd=R).decode()
# These four files received separately reviewed provider-display/Claude storage
# changes after this picker test was authored. Freeze against that actual
# committed candidate, not against the picker-only November baseline.
PROVIDER_BASE='c3acd008d7359e2636396b884d9e2d224c6e9718'
# The credential-membership epoch was already merged in the pushed 416 baseline.
# Keep this file pinned to that known-good commit; comparing it to the older
# picker-only baseline falsely rejects the existing production implementation.
MULTIKEY_BASE='c053b83f68602a760ba588e5d8a9975e1feb27da'

# The reviewed backup change added exactly two blocks. Zero-based half-open
# line ranges and hashes were pinned from 661a404, before the picker inverse.
if not __debug__:
 raise RuntimeError('The picker source checks require Python assertions')
MULTIKEY_PATH='Providers/ProviderMultiKeys.swift'
PARENT433='22e404f4cbbee76cffa3ba8b3df5aa87e2b8ab96'
BACKUP433='661a40471aa8b534a51dd108fe7735e5d79b5973'
BACKUP_BLOCKS=(
 (4,11,'b4a8c0fa24f3d9d340e72aeefceb9d25df435461cf29f099a5d164594f57e2de'),
 (1266,1741,'bd8e7e73fac9a61a782dc95403c4cc8ee6d57588e033d5a18104f163fddb4bf3'),
)

def project_trace439(source):
 # Invert only this complete reviewed 439 file, not any marker-shaped edit.
 # The exact old whole-file digest below also protects unrelated code.
 if hashlib.sha256(source.encode()).hexdigest() == '2eb717d3f058c9c73bc148aecc25b83ffeb9a9d9c057de81ff8fcad168125fdd':
  current_log='        Self.logger.info("key failure instance=\\(CompactLifecycleTrace.fingerprint(instanceId)) slot=\\(ProviderLeaseTrace.tag(instanceId, lease)) kind=\\(kind) cooldown=\\(kind == .credential || kind == .quota ? "5m" : "-")")'
  old_log='        Self.logger.info("key failure instance=\\(instanceId.prefix(8)) row=\\(lease.id) kind=\\(kind) cooldown=\\(kind == .credential || kind == .quota ? "5m" : "-")")'
  assert source.count(current_log)==1
  source=source.replace(current_log,old_log,1)
  begin='\n\n\n// BEGIN KEY_TRACE_439'
  end='// END KEY_TRACE_439\n'
  assert source.count(begin)==source.count(end)==1 and source.endswith(end)
  source=source.split(begin,1)[0]+'\n'
  assert hashlib.sha256(source.encode()).hexdigest()=='3d64526577aa84dfb6e3fbf3a1851b1a32c5fc7f2e4d41066ef5b13e43d2e379'
 return source

def project_backup433(source):
 source=project_trace439(source)
 lines=source.splitlines(keepends=True)
 for start,end,sha in reversed(BACKUP_BLOCKS):
  block=''.join(lines[start:end])
  assert hashlib.sha256(block.encode()).hexdigest()==sha,('unreviewed backup block',start)
  assert source.count(block)==1,('duplicated backup block',start)
  del lines[start:end]
 prior=''.join(lines)
 assert hashlib.sha256(prior.encode()).hexdigest()=='b7b64763cef49b6d56f078f40919485a8d47970295cb982d0e36f427c5d3bc47','change outside approved backup blocks'
 assert hashlib.sha256(source.encode()).hexdigest()=='3d64526577aa84dfb6e3fbf3a1851b1a32c5fc7f2e4d41066ef5b13e43d2e379','unreviewed 433 multi-key file'
 return prior

def check_backup433(source):
 reviewed=project_trace439(source)
 if reviewed!=source:
  trace=source.split('\n\n\n// BEGIN KEY_TRACE_439',1)[1]
  bad439=[source+' ',source.replace('\n','\r\n'),source+trace,
          source.replace('private static let salt = UUID().uuidString','private static let salt = "fixed"',1),
          source.replace('log.info("session=', 'log.info("changed_session=',1),
          source.replace('slot=\\(ProviderLeaseTrace.tag(instanceId, lease))','slot=\\(lease.id)',1),
          source.replace('guard kind != .network, kind.mayTryAnotherKey else { return }',
                         'guard kind != .network else { return }',1)]
  assert len(set(bad439))==7 and source not in bad439
  for mutant in bad439:
   try:project_backup433(mutant)
   except AssertionError:continue
   raise AssertionError('unreviewed 439 trace or business edit accepted')
  print('PASS anonymous trace 439 inverse: 7 changed/duplicated/unrelated mutants rejected')
 source=reviewed
 prior=project_backup433(source)
 lineage=subprocess.check_output(['git','rev-list','--parents','-1',BACKUP433],cwd=R).decode().split()
 assert lineage==[BACKUP433,PARENT433]
 assert source==old(MULTIKEY_PATH,BACKUP433) and prior==old(MULTIKEY_PATH,PARENT433)
 bad=[prior,source+' ',source.replace('\n','\r\n')]
 lines=source.splitlines(keepends=True)
 for start,end,_ in BACKUP_BLOCKS:
  block=''.join(lines[start:end])
  for alt in ('',block+block,block+' ',block[1:]+block[:1]):
   bad.append(source.replace(block,alt,1))
 assert len(set(bad))==11 and source not in bad
 for mutant in bad:
  try:project_backup433(mutant)
  except AssertionError:continue
  raise AssertionError('unapproved 433 multi-key change accepted')
 print('PASS backup 433 inverse: 2 fixed additions, 11 rejected mutations')
 return prior

# Reverse only these anchored, single-occurrence 428 edits. Never derive the
# allowed delta from the worktree: missing, moved or extra code must fail too.
def check_428(path, base, edits):
 current=(I/path).read_bytes().decode()
 if path=='Providers/ProviderQuotaService.swift':
  from test_completion_projection_20261215 import project_reviewed_display438
  current=project_reviewed_display438('src/ios/'+path,current)
 if path==MULTIKEY_PATH:current=check_backup433(current)
 for approved, original in edits:
  assert current.count(approved)==1,(path,approved)
  current=current.replace(approved,original,1)
 assert current==old(path,base),path

MULTIKEY_428=(
 ('    case credential, forbidden, identityRejected, quota, rateLimit, transient, gatewayTimeout, requestTooLarge, network, other\n'
  '    case clientAdmissionDenied\n',
  '    case credential, forbidden, identityRejected, quota, rateLimit, transient, gatewayTimeout, requestTooLarge, network, other\n'),
 ('        case .clientAdmissionDenied: return false\n        default: return true\n',
  '        default: return true\n'),
 ('        case .clientAdmissionDenied: return "站点不允许此客户端（client_not_allowed）"\n'
  '        case .quota: return AppLocalized("Insufficient balance or quota")\n',
  '        case .quota: return AppLocalized("Insufficient balance or quota")\n'),
 ('        guard depth < 16 else { return .other }\n'
  '        if error is ProviderClientAdmissionRejection { return .clientAdmissionDenied }\n'
  '        if error is ProviderChatAPINoReplayFailure || error is ProviderChatAPIError { return .other }\n',
  '        guard depth < 16 else { return .other }\n'),
 ('        if status == 403, ProviderClientAdmissionRejection.matches(status: 403, body: body) { return .clientAdmissionDenied }\n'
  '        if status == 408 { return .network }\n',
  '        if status == 408 { return .network }\n'),
 ('            case .forbidden, .clientAdmissionDenied: return nil\n',
  '            case .forbidden: return nil\n'),
 ('    private var credentialRevisions: [String: UUID] = [:]\n'
  '    // Auth UI refreshes (including check-in) are not primary key writes.\n'
  '    private var primaryKeyEpochs: [String: UUID] = [:]\n'
  '    private var primaryStamps: [String: String] = [:]\n'
  '    private var syncGeneration = UUID()\n'
  '    private var checkedGeneration: [String: UUID] = [:]\n'
  '    private var primarySyncScheduled = false\n\n'
  '    func primaryKeyEpoch(for instanceId: String) -> UUID {\n'
  '        lock.lock(); defer { lock.unlock() }\n'
  '        if let current = primaryKeyEpochs[instanceId] { return current }\n'
  '        let initial = UUID()\n'
  '        primaryKeyEpochs[instanceId] = initial\n'
  '        return initial\n'
  '    }\n\n'
  '    func invalidatePrimaryKey(for instanceId: String) {\n'
  '        lock.lock(); defer { lock.unlock() }\n'
  '        primaryStamps.removeValue(forKey: instanceId)\n'
  '        checkedGeneration.removeValue(forKey: instanceId)\n'
  '        primaryKeyEpochs[instanceId] = UUID()\n'
  '        credentialRevisions[instanceId] = UUID()\n'
  '    }\n'
  '    // The notification identifies no provider. Coalesce bursts and compare\n'
  '    // metadata only for previously checked instances, outside the memory lock.\n'
  '    func notePrimarySync() {\n'
  '        lock.lock()\n'
  '        syncGeneration = UUID()\n'
  '        let schedule = !primarySyncScheduled\n'
  '        primarySyncScheduled = true\n'
  '        lock.unlock()\n'
  '        guard schedule else { return }\n'
  '        DispatchQueue.global(qos: .utility).async { [self] in\n'
  '            lock.lock()\n'
  '            let ids = Array(primaryStamps.keys)\n'
  '            primarySyncScheduled = false\n'
  '            lock.unlock()\n'
  '            for id in ids { refreshPrimaryStamp(for: id) }\n'
  '        }\n'
  '    }\n\n'
  '    private func refreshPrimaryStamp(for instanceId: String) {\n'
  '        lock.lock()\n'
  '        let generation = syncGeneration\n'
  '        let epoch = primaryKeyEpochs[instanceId]\n'
  '        let needsRead = checkedGeneration[instanceId] != generation\n'
  '        lock.unlock()\n'
  '        guard needsRead, let stamp = ProviderKeychainHelper.primaryEditStamp(instanceId: instanceId) else { return }\n'
  '        lock.lock(); defer { lock.unlock() }\n'
  '        guard generation == syncGeneration, primaryKeyEpochs[instanceId] == epoch,\n'
  '              checkedGeneration[instanceId] != generation else { return }\n'
  '        if let old = primaryStamps[instanceId], old != stamp {\n'
  '            primaryKeyEpochs[instanceId] = UUID()\n'
  '            credentialRevisions[instanceId] = UUID()\n'
  '        }\n'
  '        primaryStamps[instanceId] = stamp\n'
  '        checkedGeneration[instanceId] = generation\n'
  '    }\n\n',
  '    private var credentialRevisions: [String: UUID] = [:]\n'),
 ('    private func currentCredentialSnapshot(for instanceId: String) -> CredentialSnapshot? {\n'
  '        refreshPrimaryStamp(for: instanceId)\n'
  '        let revision = credentialRevision(for: instanceId)\n'
  '        let keys = currentCredentialKeys(for: instanceId)\n'
  '        // An external edit may have arrived during the membership read.\n'
  '        refreshPrimaryStamp(for: instanceId)\n',
  '    private func currentCredentialSnapshot(for instanceId: String) -> CredentialSnapshot? {\n'
  '        let revision = credentialRevision(for: instanceId)\n'
  '        let keys = currentCredentialKeys(for: instanceId)\n'),
)
QUOTA_432=(
 ('    @MainActor private static func storeScale(_ value: Double, root: String) {\n'
  '        guard value.isFinite, value > 0 else { return }\n'
  '        let defaults = UserDefaults.standard\n'
  '        let key = scalePrefix + root\n'
  '        // A cache refresh with identical metadata must not notify every observer.\n'
  '        guard defaults.double(forKey: key) != value else { return }\n'
  '        defaults.set(value, forKey: key)\n'
  '    }\n',
  '    private static func storeScale(_ value: Double, root: String) {\n'
  '        guard value > 0 else { return }\n'
  '        UserDefaults.standard.set(value, forKey: scalePrefix + root)\n'
  '    }\n'),
 ('            await Self.storeScale(fresh.quotaPerUnit, root: root)\n',
  '            Self.storeScale(fresh.quotaPerUnit, root: root)\n'),
)
INSTANCE_428=(
 ('    var codexClientMask: Bool\n'
  '    /// Raw optional mode preserves unknown future values in backups/sync.\n'
  '    /// Missing stays legacy; selecting standard never changes the old switch.\n'
  '    var responsesCompatibilityMode: String?\n'
  '    var effectiveResponsesCompatibility: ProviderResponsesCompatibility {\n'
  '        ProviderResponsesCompatibility(rawValue: responsesCompatibilityMode ?? "legacy") ?? .legacy\n'
  '    }\n',
  '    var codexClientMask: Bool\n'),
 ('        claudeCodeClientMask: Bool = false,\n        responsesCompatibilityMode: String? = nil\n',
  '        claudeCodeClientMask: Bool = false\n'),
 ('        self.codexClientMask = codexClientMask\n        self.responsesCompatibilityMode = responsesCompatibilityMode\n',
  '        self.codexClientMask = codexClientMask\n'),
 ('        case codexClientMask, claudeCodeClientMask, responsesCompatibilityMode\n',
  '        case codexClientMask, claudeCodeClientMask\n'),
 ('        responsesCompatibilityMode = try c.decodeIfPresent(String.self, forKey: .responsesCompatibilityMode)\n'
  '        claudeCodeClientMask = (try? c.decodeIfPresent(Bool.self, forKey: .claudeCodeClientMask)) ?? false\n',
  '        claudeCodeClientMask = (try? c.decodeIfPresent(Bool.self, forKey: .claudeCodeClientMask)) ?? false\n'),
 ('        try c.encodeIfPresent(responsesCompatibilityMode, forKey: .responsesCompatibilityMode)\n'
  '        if claudeCodeClientMask { try c.encode(true, forKey: .claudeCodeClientMask) }\n',
  '        if claudeCodeClientMask { try c.encode(true, forKey: .claudeCodeClientMask) }\n'),
)

def contracts():
 baseline=old('Views/Providers/UnifiedModelPicker.swift')
 stable=['private func entryRow(', 'private func groupRow(', 'private var toolbarContent:',
 'private func loadSections()', 'private func candidateEntries(', 'private func buildSections(',
 'private func seedCollapse()', 'private func toggleAllEntries(', 'private func toggleSelection(',
 'private func orderedByLastUsedProvider(', 'private func rememberProvider(', 'private func isDanglingMember(',
 'private func removeDanglingMember(', 'private func unavailableMemberRow(']
 from test_picker_quota_20261219 import project_picker_quota
 projected=project_picker_quota(S)
 for name in stable:
  # The existing picker projection masks toolbar; check that declaration raw.
  actual=S if name=='private var toolbarContent:' else projected
  assert decl(actual,name)==decl(baseline,name),name
 from test_completion_projection_20261215 import project_reviewed_display438
 host=(I/'Views/Providers/SessionModelPicker.swift').read_text()
 host=project_reviewed_display438('src/ios/Views/Providers/SessionModelPicker.swift',host)
 assert host.count('            useSessionDisplaySnapshots: true,\n')==1
 assert host.replace('            useSessionDisplaySnapshots: true,\n','')==old('Views/Providers/SessionModelPicker.swift')
 for p in ['Views/Providers/ProviderInstancesView.swift','Providers/ProviderConfigStore.swift']:
  actual=(I/p).read_text()
  if p=='Providers/ProviderConfigStore.swift':
   from test_completion_projection_20261215 import project_completion428
   actual=project_completion428('src/ios/'+p,actual)
  assert actual==old(p, PROVIDER_BASE),p
 check_428('Providers/ProviderQuotaService.swift',PROVIDER_BASE,QUOTA_432)
 check_428('Providers/ProviderMultiKeys.swift',MULTIKEY_BASE,MULTIKEY_428)
 check_428('Providers/ProviderInstance.swift',PROVIDER_BASE,INSTANCE_428)
 assert '@ObservedObject private var quotaService' not in S
 for name in ['SessionPickerQuotaBadge(scope: sessionQuotaScope(inst), inHeader: false)',
 'SessionPickerQuotaBadge(scope: sessionQuotaScope(item.instance), inHeader: true)',
 'ProviderQuotaRowProjectionLoader()', '.onDisappear { visible = false; loader.cancel() }',
 'if !config.useSessionDisplaySnapshots { legacyQuotaRevision = revision }',
 'scope.accepts(current: current, cancelled: Task.isCancelled)',
 'scope.generation == ProviderRowCredentialCache.shared.generation',
 'if snapshot != sessionCredentials { sessionCredentials = snapshot }']:
  assert name in S,name
 member=decl(S,'private func memberUnavailableReason(')
 assert member.index('if let scope = sessionCredentialScope') < member.index('if !instance.hasAnyCredential')
 assert 'guard sessionCredentials?.scope == scope' in member
 worker=decl(S,'private actor SessionPickerCredentialWorker')
 assert 'computeHasAnyCredential()' in worker and 'hasAnyCredential ' not in worker
 assert worker.count('Task.checkCancellation()')==3
 assert 'result[instance.id] == nil' in worker
 assert '.task(id: sessionCredentialScope)' in S
 assert S.count('quotaService.refreshAllIfNeeded(instances: store.instances)')==1
 print('PASS source contracts: 14 protected functions, session-only switch, management/storage unchanged')
def native_source():
 worker=S.split('// BEGIN SESSION_PICKER_CREDENTIAL_WORKER',1)[1].split('// END SESSION_PICKER_CREDENTIAL_WORKER',1)[0]
 return '''import Foundation
struct ProviderInstance: Sendable { let id: String; let usable: Bool; func computeHasAnyCredential() -> Bool { usable } }
''' + worker + '''
@main struct Run {
 static func main() async throws {
  let worker=SessionPickerCredentialWorker()
  let values=try await worker.read([.init(id:"a",usable:true),.init(id:"b",usable:false),.init(id:"a",usable:false)])
  precondition(values==["a":true,"b":false])
  let one=SessionPickerCredentialScope(sessionId:"s",authRevision:1,configRevision:2,snapshotRevision:3,generation:4)
  precondition(one.accepts(current:one,cancelled:false))
  precondition(!one.accepts(current:one,cancelled:true))
  let variants=[SessionPickerCredentialScope(sessionId:"x",authRevision:1,configRevision:2,snapshotRevision:3,generation:4),
   SessionPickerCredentialScope(sessionId:"s",authRevision:2,configRevision:2,snapshotRevision:3,generation:4),
   SessionPickerCredentialScope(sessionId:"s",authRevision:1,configRevision:3,snapshotRevision:3,generation:4),
   SessionPickerCredentialScope(sessionId:"s",authRevision:1,configRevision:2,snapshotRevision:4,generation:4),
   SessionPickerCredentialScope(sessionId:"s",authRevision:1,configRevision:2,snapshotRevision:3,generation:5)]
  for variant in variants { precondition(!one.accepts(current:variant,cancelled:false)) }
  let t=Task { () throws -> Bool in
   try await Task.sleep(nanoseconds:10_000_000_000)
   _=try await worker.read([.init(id:"a",usable:true)])
   return true
  }; t.cancel()
  do { _=try await t.value; preconditionFailure("cancellation ignored") } catch is CancellationError {}
  print("PASS native production picker worker and scope invalidation; synthetic providers only")
 }
}
'''
def ui_typecheck(directory):
 if platform.system() != 'Darwin' or not shutil.which('xcrun'):
  raise RuntimeError('iOS SwiftUI native typecheck required; Xcode missing')
 # Extract the actual reused loader and new badge, with synthetic dependencies.
 provider=(I/'Views/Providers/ProviderInstancesView.swift').read_text()
 stub=(R/'scripts/fixtures/provider_quota_row_projection.swift').read_text().split('// PRODUCTION_LOADER',1)[0]
 badge=decl(S,'@MainActor private struct SessionPickerQuotaBadge: View')
 legacy=decl(S,'    private var legacyQuotaChanges:')
 loader=decl(provider,'@MainActor final class ProviderQuotaRowProjectionLoader:')
 worker=S.split('// BEGIN SESSION_PICKER_CREDENTIAL_WORKER',1)[1].split('// END SESSION_PICKER_CREDENTIAL_WORKER',1)[0]
 stub=stub.replace('struct ProviderInstance {','struct ProviderInstance: Sendable {\n    func computeHasAnyCredential() -> Bool { true }')
 fixture=Path(directory)/'PickerUI.swift'
 fixture.write_text('import SwiftUI\n'+stub+'\n'+worker+'\n'+loader+'\n'+badge+'''
@MainActor struct PickerCallSite: View {
 struct Config { let useSessionDisplaySnapshots: Bool }
 let config = Config(useSessionDisplaySnapshots: true)
 let quotaService = ProviderQuotaService.shared
 let scope: ProviderQuotaRowProjectionLoader.Scope
 @State private var legacyQuotaRevision = 0
 var body: some View {
  SessionPickerQuotaBadge(scope: scope, inHeader: true)
   .onReceive(legacyQuotaChanges) { revision in
    if !config.useSessionDisplaySnapshots { legacyQuotaRevision = revision }
   }
 }
''' + legacy + '\n}\n')
 sdk=subprocess.check_output(['xcrun','--sdk','iphoneos','--show-sdk-path'],text=True).strip()
 subprocess.run(['xcrun','--sdk','iphoneos','swiftc','-swift-version','5','-typecheck','-sdk',sdk,'-target','arm64-apple-ios15.5',str(fixture)],check=True,timeout=120)
 print('PASS iOS15.5 actual badge + reused loader typecheck, no rendered UI claim')

def main():
 p=argparse.ArgumentParser();p.add_argument('--require-native',action='store_true');a=p.parse_args()
 contracts()
 from test_picker_quota_20261219 import source_checks, run_native
 source_checks()
 if not shutil.which('swiftc'):
  print('NATIVE NOTRUN: swiftc unavailable (picker worker, quota events and iOS SwiftUI)')
  return 1 if a.require_native or os.getenv('V64R_REQUIRE_SWIFT')=='1' or platform.system()=='Darwin' else 0
 with tempfile.TemporaryDirectory() as d:
  s=Path(d)/'main.swift';s.write_text(native_source());b=Path(d)/'worker'
  for mode in ['5','6']:
   subprocess.run(['swiftc','-swift-version',mode,'-parse-as-library',str(s),'-o',str(b)],check=True,timeout=120)
   subprocess.run([str(b)],check=True,timeout=30)
  run_native(d, require_native=True)
  ui_typecheck(d)
 return 0
if __name__=='__main__':raise SystemExit(main())
