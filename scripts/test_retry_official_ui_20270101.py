#!/usr/bin/env python3
"""Exact local presentation delta and real Swift trace-logic tests.
No Apple SDK, SwiftUI render, provider/model request or device acceptance.
"""
from pathlib import Path
import hashlib,json,re,subprocess,tempfile,unittest
ROOT=Path(__file__).resolve().parents[1]
F=ROOT/'scripts/fixtures/retry_official_ui_20270101.delta.json'
F_SHA='5e2a7447fad913576f60af40484ca73ea93d11f522f0665da3447bf9a7dc2411'
sha=lambda b:hashlib.sha256(b).hexdigest()
W=Path('/var/minis/workspace/om438v/local-fix-build439-20261231/retry-local/main-checks')
W.mkdir(parents=True,exist_ok=True)
def exact_before(raw,f):
 if sha(raw)!=f['after_sha256']:return raw
 s=raw.decode();mark=f['marker'];assert s.count(mark)==1
 assert s[s.index(mark):]==f['after_tail']
 old=s[:s.index(mark)]+f['before_tail'];assert sha(old.encode())==f['before_sha256']
 return old.encode()
class RetryOfficialUI(unittest.TestCase):
 @classmethod
 def setUpClass(cls):
  cls.fixture_raw=F.read_bytes();assert sha(cls.fixture_raw)==F_SHA
  cls.f=json.loads(cls.fixture_raw);cls.raw=(ROOT/cls.f['path']).read_bytes();cls.tail=cls.f['after_tail']
 def test_exact_changed_tail_and_inverse(self):
  self.assertEqual(sha(self.raw),self.f['after_sha256'])
  self.assertEqual(sha(exact_before(self.raw,self.f)),self.f['before_sha256'])
  mark=self.f['marker'].encode();self.assertEqual(sha(self.raw[:self.raw.index(mark)]),self.f['prefix_sha256'])
 def test_unknown_edits_are_rejected_not_hidden(self):
  for bad in [self.raw+b'\n',b' '+self.raw,self.raw.replace(b'ForEach(trace.events)',b'ForEach(trace.events.reversed())',1),self.raw.replace(b'!lockStore.appIsLocked',b'true',1)]:
   self.assertNotEqual(bad,self.raw);self.assertEqual(exact_before(bad,self.f),bad)
 def test_model_retry_engine_unchanged(self):
  for rel,h in self.f['backend_sha256'].items():self.assertEqual(sha((ROOT/rel).read_bytes()),h)
 def test_original_order_and_ended_note_in_footer(self):
  self.assertIn('ForEach(trace.events) { event in',self.tail);self.assertNotIn('events.reversed()',self.tail)
  self.assertRegex(self.tail,r'\} footer: \{\s*if trace.ended \{\s*Text\(AppLocalized\("This generation has ended\.')
  self.assertNotIn('VStack(alignment: .leading, spacing: 6)',self.tail.split('private struct RetryDetailsRow: View {')[0])
 def test_official_row_style_and_truthful_wait(self):
  for s in ['VStack(alignment: .leading, spacing: 4)','HStack(spacing: 6)','font(.system(size: 12, weight: .semibold))','font(.system(size: 10, weight: .semibold))','font(.system(size: 11, design: .monospaced))','padding(.vertical, 2)','Text(attempt + wait).font(.caption).foregroundStyle(.secondary)']:
   self.assertIn(s,self.tail)
  self.assertIn('Planned wait: %lld s',self.tail);self.assertNotIn('Waited %lld s',self.tail)
  self.assertIn('Text(verbatim: event.reason)',self.tail)
 def test_ios15_and_private_current_run_guards_preserved(self):
  for s in ['NavigationView {','.navigationViewStyle(.stack)','@ObservedObject var trace: ChatRetryTrace','AIChatViewModel.activeSessionId == session','privacy.appIsLocked || privacy.showPrivacyScreen || privacy.isLocked(session)','privacy.isVisuallyLocked(session)','@ObservedObject var vm: AIChatViewModel']:
   self.assertIn(s,self.tail)
  for s in ['NavigationStack {','.presentationDetents(']:self.assertNotIn(s,self.tail)
  raw=self.raw.decode()
  for s in ['vm.retryTrace === trace, !trace.ended','isChatViewVisible, scenePhase == .active','retryDetails = RetryDetailsPresentation(session: sid, trace: trace)']:
   self.assertIn(s,raw)
 def test_badge_is_original_shape_and_click_is_still_wired(self):
  text=(ROOT/'src/ios/Agent/MessageList/CollectionViewMessageListV3.swift').read_text()
  for s in ['arrow.triangle.2.circlepath','font(.system(size: 11, weight: .bold))','Color.black.opacity(0.75)','padding(.horizontal, 7)','padding(.vertical, 2)','background(Color.yellow)','clipShape(Capsule())']:
   self.assertIn(s,self.f['badge'])
  self.assertIn(self.f['badge'],text)
  self.assertIn('vm.retryDetailsRequested.send(trace)',text)
  self.assertIn('vm.retryTrace === trace, vm.retryMarkerVisible',text)
 def test_chinese_keys_available(self):
  cat=json.loads((ROOT/'src/ios/Localizable.xcstrings').read_text())['strings']
  for k in ['Retry details','No retries so far in this run.','%lld retry event(s) in this run','This generation has ended. This is its last retry record.','Automatic retry','Reply interrupted','Switched model','Empty reply, asked again','Retrying','Recovered','Not recovered','Unfinished','Attempt %lld of %lld','Planned wait: %lld s','Model: %@','Switched to: %@']:
   self.assertTrue(cat[k]['localizations']['zh-Hans']['stringUnit']['value'],k)
 def test_real_swift_trace_lifecycle_and_three_guard_mutants(self):
  source=(ROOT/'src/ios/Agent/Chat/AIChatViewModel+Fallback.swift').read_text()
  a=source.index('struct RetryLogEvent: Identifiable, Equatable {');b=source.index('\nextension AIChatViewModel {',a)
  core=source[a:b]
  variants={
   'NoAppendFence':core.replace('final class ChatRetryTrace:','final class NoAppendFence:').replace('guard !ended else { return }','',1),
   'NoPriorResolve':core.replace('final class ChatRetryTrace:','final class NoPriorResolve:').replace('        resolve(.failed)\n        events.append(event)','        events.append(event)',1),
   'NoEndSeal':core.replace('final class ChatRetryTrace:','final class NoEndSeal:').replace('        ended = true','        // deliberately missing final seal',1)}
  for name,bad in variants.items():self.assertNotEqual(bad,core.replace('final class ChatRetryTrace:','final class '+name+':'))
  # Property wrapper replaces Combine observation only; actual trace functions
  # and their main-actor fence are extracted unchanged from production source.
  stubs='''import Foundation
protocol ObservableObject: AnyObject {}
@propertyWrapper struct Published<Value> { var wrappedValue: Value; init(wrappedValue: Value) { self.wrappedValue = wrappedValue } }
'''
  # Share the production RetryLogEvent type; variants contain only trace classes.
  classes='\n'.join(v[v.index('@MainActor final class '):] for v in variants.values())
  harness='''
@main struct Harness {
 @MainActor static func main() {
  var n=0
  func check(_ b: Bool) { precondition(b); n += 1 }
  let make = { RetryLogEvent(kind: .autoRetry, attempt: 1, maxAttempts: 5, delaySeconds: 3, reason: "local", model: "fixture") }
  let t=ChatRetryTrace();check(t.events.isEmpty);check(!t.ended)
  t.append(make());check(t.events.count==1);check(t.events[0].outcome == .pending)
  t.append(make());check(t.events.count==2);check(t.events[0].outcome == .failed)
  t.resolve(.succeeded);check(t.events[1].outcome == .succeeded)
  t.resolve(.failed);check(t.events[1].outcome == .succeeded)
  t.finish(cancelled:false);check(t.ended);check(t.events[1].outcome == .succeeded)
  t.append(make());check(t.events.count==2)
  t.resolve(.unfinished);check(t.events[1].outcome == .succeeded)
  let c=ChatRetryTrace();c.append(make());c.finish(cancelled:true)
  check(c.ended);check(c.events[0].outcome == .unfinished)
  let failed=ChatRetryTrace();failed.append(make());failed.finish(cancelled:false)
  check(failed.events[0].outcome == .failed)
  let empty=ChatRetryTrace();empty.finish(cancelled:true);check(empty.events.isEmpty);check(empty.ended)
  let retained=t;var active:ChatRetryTrace?=t;active=ChatRetryTrace()
  check(retained.events.count==2);check(active!.events.isEmpty);check(retained !== active!)
  let kinds:[RetryLogEvent.Kind]=[.autoRetry,.streamInterrupted,.modelSwitch,.emptyResponse]
  for k in kinds { let x=ChatRetryTrace();x.append(RetryLogEvent(kind:k,reason:"x",model:"fixture"));check(x.events[0].kind==k) }
  let a=NoAppendFence();a.append(make());a.finish(cancelled:true);a.append(make());check(a.events.count != 1)
  let b=NoPriorResolve();b.append(make());b.append(make());check(b.events[0].outcome != .failed)
  let d=NoEndSeal();d.append(make());d.finish(cancelled:false);check(!d.ended)
  print("NATIVE_TRACE_PASS assertions=\\(n) guard_mutants_detected=3")
 }
}
'''
  code=stubs+core+'\n'+classes+harness
  swift=W/'trace_harness.swift';swift.write_text(code)
  binary=W/'trace_harness'
  p=subprocess.run(['swiftc','-parse-as-library','-swift-version','5',str(swift),'-o',str(binary)],cwd='/tmp',capture_output=True,text=True,timeout=180)
  (W/'swift-build.log').write_text(p.stdout+p.stderr);self.assertEqual(p.returncode,0,p.stderr[-3500:])
  p=subprocess.run([str(binary)],cwd='/tmp',capture_output=True,text=True,timeout=45)
  (W/'swift-run.log').write_text(p.stdout+p.stderr);self.assertEqual(p.returncode,0,p.stdout+p.stderr)
  self.assertIn('NATIVE_TRACE_PASS',p.stdout);self.assertIn('guard_mutants_detected=3',p.stdout)
if __name__=='__main__':unittest.main(verbosity=2)
