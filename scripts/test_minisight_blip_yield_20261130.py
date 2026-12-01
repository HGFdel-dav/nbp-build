#!/usr/bin/env python3
"""Real C policy with fake session/player; no AVAudioSession or device proof."""
from pathlib import Path
import subprocess,tempfile,json
R=Path(__file__).resolve().parents[1];C=R/'src/ios/MiniSightCore' if (R/'src/ios/MiniSightCore').is_dir() else R
source=(C/'MiniSightBlip.m').read_text();h=(C/'MiniSightBlipPolicy.h').read_text()
for token in ['if (!enabled || !NSThread.isMainThread) return;', 'session.isOtherAudioPlaying || session.secondaryAudioShouldBeSilencedHint', 'options:0 error:&error', 'return ok && error == nil;', '[gPlayer stop];']:
 assert token in source,token
assert 'setActive:' not in source and 'gSessionReady' not in source
assert source.index('MSBlipHasOtherAudio(context)') < source.index('setCategory:')
f=(R/'scripts/fixtures/minisight_blip_yield_20261130/policy.c').read_text()
f=f.replace('#include "MiniSightBlipPolicy.h"',h)
rows=[]
mutants=[('production',f,True),('ignore-other',f.replace('if(o->hasOtherAudio(o->context))','if((o->hasOtherAudio(o->context), false))'),False),('ignore-session',f.replace('if(s==MSBlipUnsafe)', 'if((s==MSBlipUnsafe) && false)').replace('if(s!=MSBlipAmbient)', 'if((s!=MSBlipAmbient) && false)').replace('if(o->sessionState(o->context)!=MSBlipAmbient)', 'if((o->sessionState(o->context)!=MSBlipAmbient) && false)'),False),('skip-final-recheck',f.replace('r=MSBlipCheck(o); if(r!=MSBlipPlayed) return r;\n return o->play', 'return o->play'),False)]
with tempfile.TemporaryDirectory(prefix='ms-blip-yield-') as td:
 for name,s,good in mutants:
  p=Path(td)/name;src=p.with_suffix('.c');src.write_text(s)
  c=subprocess.run(['cc','-std=c11','-O0','-Wall','-Wextra','-Werror',str(src),'-o',str(p)],capture_output=True,text=True,timeout=45)
  assert c.returncode==0,(name,c.stderr)
  t=subprocess.run([str(p)],capture_output=True,text=True,timeout=15)
  assert (t.returncode==0)==good,(name,t.returncode,t.stderr)
  rows.append({'name':name,'compile_exit':0,'runtime_exit':t.returncode});print(rows[-1])
print(json.dumps({'status':'PASS','scope':'C policy + source wiring, not device audio','rows':rows}))
