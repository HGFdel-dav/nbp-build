#!/usr/bin/env python3
"""Production C execution gates + source wiring; NOT UIKit/WDA runtime proof."""
from pathlib import Path
import tempfile,subprocess,json,re
ROOT=Path(__file__).resolve().parents[1]
CORE=ROOT/'src/ios/MiniSightCore' if (ROOT/'src/ios/MiniSightCore').is_dir() else ROOT
if not (CORE/'MiniSightAI.m').is_file():
 CORE=ROOT.parent if (ROOT.parent/'MiniSightAI.m').is_file() else CORE
policy=(CORE/'MiniSightExecutionPolicy.h').read_text();guard=(CORE/'MSPhoneActionGuard.h').read_text()
ai=(CORE/'MiniSightAI.m').read_text();panel=(CORE/'MiniSightChatPanel.m').read_text()
assert ai.count('body[@"parallel_tool_calls"] = @NO;')==1
for text in ['#import "MSPhoneActionGuard.h"','MSPhoneActionGate(current && [current phoneCurrent:g], fresh, secret, needsConfirm, approved)',
 'if (![self phoneCurrent:g] || self.phoneWritePending) return;', 'if (consumed || !owner || ![owner phoneCurrent:g]) return;',
 'consumed = YES;', 'phoneValidateSnapshot:expectedSnapshot', 'self.phoneIDs.count >= 16', '[self.phoneIDs containsObject:cid]',
 'self.phoneNeedsObservation', '尚未观察操作后的真实界面', 'id sid = obj[@"sessionId"];', 'obj[@"value"][@"sessionId"]']:
 assert text in ai,text
for text in ['pairLocalPort:@"8100" sessionID:nil','self.ai.toolApproval=nil;', '高风险操作确认', 'generation==p.requestGeneration',
 '[window makeKeyAndVisible];','[window resignKeyWindow];','[self dismissOperationApproval];']:
 assert text in panel,text
assert '[previous makeKeyWindow]' not in panel and 'operationPreviousKeyWindow' not in panel
assert '允许打开应用？' not in panel
secret=(CORE/'MSNativePhonePolicy.h').read_text();assert 'p.secretDetected' in ai
assert 'XCUIElementTypeSecureTextField' in secret and '_secretDetected = YES;' in secret
case=r'''
#include <assert.h>
#include <stdio.h>
int main(void){unsigned cases=0;
 assert(MSExecSupportedTool("launch_app"));assert(MSExecSupportedTool("play_music"));assert(MSExecSupportedTool("choose_music"));
 assert(!MSExecSupportedTool(NULL));assert(!MSExecSupportedTool(""));assert(!MSExecSupportedTool("send_message"));assert(!MSExecSupportedTool("delete"));
 for(unsigned b=0;b<32;b++){
  int cur=!!(b&1),fresh=!!(b&2),secret=!!(b&4),risk=!!(b&8),allow=!!(b&16);
  MSPhoneActionDecision expected=(!cur||!fresh||secret)?MSPhoneActionStop:((risk&&!allow)?MSPhoneActionConfirm:MSPhoneActionExecute);
  assert(MSPhoneActionGate(cur,fresh,secret,risk,allow)==expected);cases++;
 }
 MSExecPolicy p={0};MSExecBegin(&p,11);assert(!MSExecMayDispatch(&p,10,1,1,1));assert(!p.dispatched);
 assert(!MSExecMayDispatch(&p,11,0,1,1));assert(!p.dispatched);
 assert(!MSExecMayDispatch(&p,11,1,0,1));assert(!p.dispatched);
 assert(!MSExecMayDispatch(&p,11,1,1,2));assert(!p.dispatched);
 assert(MSExecMayDispatch(&p,11,1,1,1));assert(!MSExecMayDispatch(&p,11,1,1,1));
 MSExecBegin(&p,12);assert(!MSExecMayDispatch(&p,11,1,1,1));assert(MSExecMayDispatch(&p,12,1,1,1));
 assert(MSExecLaunchGrounded("去抖音看看","抖音"));assert(!MSExecLaunchGrounded("不要打开抖音","抖音"));
 assert(!MSExecLaunchGrounded("翻译打开抖音这句话","抖音"));assert(!MSExecLaunchGrounded("打开QQ","抖音"));
 printf("PASS %u full action gate states + 12 execution/intent assertions; no WDA/UI\n",cases);return 0;}
'''
variants=[('production',policy,guard,True),
 ('repeat',policy.replace(' || p->dispatched)',' )'),guard,False),
 ('secret',policy,guard.replace(' || secret)', ' || ((void)secret, 0))'),False),
 ('approval',policy,guard.replace('highRisk && !approved','highRisk && ((void)approved, 0)'),False)]
rows=[]
with tempfile.TemporaryDirectory(prefix='ms-execution-') as tmp:
 for name,p,g,ok in variants:
  f=Path(tmp)/(name+'.c');exe=Path(tmp)/name;f.write_text(p+'\n'+g+'\n'+case)
  compile=subprocess.run(['cc','-std=c11','-O0','-Wall','-Wextra','-Werror',str(f),'-o',str(exe)],capture_output=True,text=True,timeout=45)
  assert compile.returncode==0,name+' must compile: '+compile.stderr
  run=subprocess.run([str(exe)],capture_output=True,text=True,timeout=15)
  assert (run.returncode==0)==ok,(name,run.stdout,run.stderr)
  if not ok:assert 'Assertion' in run.stderr or 'assertion' in run.stderr
  rows.append({'name':name,'compile_exit':0,'runtime_exit':run.returncode});print(name,'compile=0 runtime='+str(run.returncode),flush=True)
print(json.dumps({'status':'PASS','scope':'production C gates and lexical wiring only','rows':rows}))
