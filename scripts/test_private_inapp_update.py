#!/usr/bin/env python3
"""SOURCE checks on Linux; exact shipping-helper Swift5/6+HTTP fixtures and full
AboutView UIKit typecheck required on macOS. No network/accounts/install/CI dispatch.
"""
from pathlib import Path
import argparse,platform,shutil,subprocess,tempfile,json,re,sys
p=argparse.ArgumentParser();p.add_argument('--require-native',action='store_true');p.add_argument('--app',type=Path);p.add_argument('--result',type=Path)
a=p.parse_args();ROOT=(a.app or Path(__file__).resolve().parents[1]).resolve();S=ROOT/'src/ios/Views/Settings/AboutView.swift';HERE=Path(__file__).with_name('private_update_fixtures');s=S.read_text();rows=[]
def part(first,last):
 assert s.count(first)==1 and s.count(last)==1,(first,last)
 return s.split(first,1)[1].split(last,1)[0]
def run(cmd,expected=0):
 r=subprocess.run(list(map(str,cmd)),capture_output=True,text=True,timeout=180)
 rows.append({'command':list(map(str,cmd)),'exit':r.returncode,'output':r.stdout+r.stderr})
 assert r.returncode==expected,r.stdout+r.stderr
 return r.stdout
checks={
 'consent explicit UI':all(t in s for t in ['允许私有应用更新？','enableAfterExplicitConsent(to: chosen)','proposedUpdateCredential','撤销授权']),
 'one exact stored credential':s.count('value(forKey: Self.tokenKey)')==1 and 'ProcessInfo.processInfo.environment' not in s,
 'private verified repository':all(t in s for t in ['acceptValidation(userData: user, repositoryData: repo','repo.permissions.pull','repo.private','1_392_495_730']),
 'bounded HTTP':all(t in s for t in ['data.count <= limit - body.count','h.expectedContentLength <= Int64(limit)','withTaskCancellationHandler']),
 'API and foreground redirect refusal':s.count('completionHandler(nil)')>=2 and 'credential.token' in s and 'background sessions' in s,
 'no bearer persisted':all(t in s for t in ['authorizationBinding: credential.binding','sourceURL: record.sourceURL','sourceURL: url.absoluteString']) and 'sourceURL: signedURL' not in s,
 'download transient credential-free':all(t in s for t in ['signedAssetRequest(signedURL)','launchPrivateTransfer(record, foreground: true)','launchPrivateTransfer(record, foreground: false)']),
 'cancel/restore gate':all(t in s for t in ['preparationTask?.cancel()','self.restorationID == restoreID','record.authorizationBinding == credential.binding','matching.suspend()']),
 'save readback':all(t in s for t in ['saved.entryID == consent.entryID','saved.fingerprint == consent.fingerprint','if let _ = try readConsent()']),
 'original integrity/install':all(t in s for t in ['var hasher = SHA256()','hasher.finalize()','guard (attributes[.size] as? NSNumber)?.int64Value == record.manifest.size','handToTrollStore(file: file','confirmUpdateInstall','tasks.first { $0.taskDescription == saved.transferID }']),
 'bounded IPA and no-credential background':all(t in s for t in ['size <= 1024 * 1024 * 1024','received <= manifest.size','cdn.expectedContentLength == manifest.size','request.httpShouldHandleCookies = false']),
 'restore task owned and both outcomes current':all(t in s for t in ['restoreVerificationTask?.cancel(); restoreVerificationTask = nil','private func finishRestore(', 'guard !Task.isCancelled, self.restorationID == restoreID']),
 'credential revision and UI notification':all(t in s for t in ['consent.credentialRevision == revision','now.credentialRevision == expected.credentialRevision','com.openminis.private-update-credential.changed','com.openminis.private-update-authorization.changed']),
 'auth errors do not log signed URLs':'error?.localizedDescription' not in s and 'error=%@' not in s,
}
env=(ROOT/'src/ios/Shared/EnvVarStore.swift').read_text()
for anchor in ['nonisolated private static func saveValue(', 'nonisolated private static func deleteValue(', 'func setEnabled(id:']:
 start=env.index(anchor);end=env.index('\n    }',start)
 assert 'notePrivateUpdateCredentialMutation(key)' in env[start:end],anchor
assert 'guard key == "GITHUB_TOKEN" else { return }' in env
assert all(checks.values()),[k for k,v in checks.items() if not v]
for f in ['PolicyFixtures.swift','EnvVarStoreFixture.swift','TransportFixture.swift']:assert (HERE/f).is_file(),f
result={'source_checks':checks,'swift_native':'NOTRUN','whole_updater_typecheck':'NOTRUN','live_github':False,'keychain_runtime':False,'phone_install':False,'commands':rows}
if platform.system()!='Darwin' or not shutil.which('xcrun'):
 result['status']='BLOCKED_NO_APPLE_TOOLCHAIN' if a.require_native else 'SOURCE_ONLY_NATIVE_NOTRUN';rc=2 if a.require_native else 0
else:
 try:
  with tempfile.TemporaryDirectory(prefix='private-update-native-') as d:
   d=Path(d);auth=part('// BEGIN PRIVATE UPDATE AUTHORIZATION','// END PRIVATE UPDATE AUTHORIZATION')
   network=part('// BEGIN PRIVATE UPDATE NETWORK','// END PRIVATE UPDATE NETWORK')
   manifest='struct UpdateManifest:'+s.split('struct UpdateManifest:',1)[1].split('@MainActor\nfinal class UpdateChecker',1)[0]
   errors='struct UpdateError:'+s.split('struct UpdateError:',1)[1].split('// Checks and download retries share',1)[0]
   policy=(HERE/'PolicyFixtures.swift').read_text().replace('@main\n','').replace('static func main() throws','static func policy() throws')
   host=d/'Host.swift';host.write_text('import Foundation\nimport Security\nimport CryptoKit\n'+manifest+errors+auth+network+'\n'+policy+'\n'+(HERE/'TransportFixture.swift').read_text())
   stub=HERE/'EnvVarStoreFixture.swift'
   for v in ['5','6']:
    exe=d/('host'+v)
    run(['xcrun','swiftc','-swift-version',v,'-strict-concurrency=complete','-warnings-as-errors','-D','PRIVATE_UPDATE_TEST','-parse-as-library',host,stub,'-o',exe])
    text=run([exe]);assert 'PRIVATE_UPDATE_NATIVE_PASS' in text
   result['swift_native']='PASS_ACTUAL_HELPER_HTTP_FIXTURES_SWIFT5_SWIFT6'
   sdk=subprocess.check_output(['xcrun','--sdk','iphonesimulator','--show-sdk-path'],text=True).strip()
   arch='arm64' if platform.machine()=='arm64' else 'x86_64'
   ui=d/'ViewFixture.swift';ui.write_text('import SwiftUI\nstruct EnvironmentVariablesView: View { var body: some View { EmptyView() } }\n')
   for v in ['5','6']:run(['xcrun','swiftc','-typecheck','-swift-version',v,'-sdk',sdk,'-target',arch+'-apple-ios15.5-simulator',S,stub,ui])
   result['whole_updater_typecheck']='PASS_UIKIT_COMPLETE_SOURCE_COMPILE_ONLY'
  result['status']='PASS_NATIVE_FIXTURES_AND_UI_COMPILE_NOT_PHONE';rc=0
 except Exception as e:result['status']='FAIL';result['error']=str(e);rc=1
if a.result:a.result.write_text(json.dumps(result,ensure_ascii=False,indent=2)+'\n')
print(json.dumps(result,ensure_ascii=False,indent=2));sys.exit(rc)
