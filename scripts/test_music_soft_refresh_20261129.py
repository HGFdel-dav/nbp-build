"""Execute current production metadata-hint/tick control flow as C. Only
Foundation calls/time/provider/line lookup are dependency seams; no second policy.
Native ObjC fixture remains required separately and is NOT executed on Linux.
"""
from pathlib import Path
import re,tempfile,subprocess,json,hashlib
ROOT=Path(__file__).resolve().parents[1]
CORE=ROOT/'src/ios/MiniSightCore' if (ROOT/'src/ios/MiniSightCore').is_dir() else ROOT
SRC=CORE/'MiniSightMusicMonitor.m'
s=SRC.read_text()
def definition(sig):
 start=s.index(sig+' {');a=s.index('{',start);i=a+1;depth=1
 while depth:
  depth+=(s[i]=='{')-(s[i]=='}');i+=1
 return s[a+1:i-1]
lease=s[s.index('static bool MSMusicMetadataLease('):s.index('static bool MSMusicCandidateAlive(')]
candidate=s[s.index('static bool MSMusicCandidateAlive('):s.index('// Music input owns')]
policy=s[s.index('static inline bool MSMusicMetadataSourceOK('):s.index('static bool MSMusicPIDMatches(')]
hint=definition('- (void)handleMetadataChange');tick=definition('- (void)tick')
def common(t):
 t=re.sub(r'//[^\n]*','',t)
 for a,b in [('NSTimeInterval','double'),('BOOL','bool'),('YES','true'),('NO','false')]:t=re.sub(r'\b'+a+r'\b',b,t)
 t=t.replace('[self refreshPresentation]','eligible').replace('MSMusicNow()','clockNow')
 t=t.replace('NSString *reason = nil, *direct = MSMusicResolvePlayer(&reason);','const char *direct=directName;')
 t=t.replace('direct.length && [direct isEqualToString:_source]','direct && sameDirect')
 t=t.replace('[self handleMediaChange];','hardChange();')
 t=t.replace('[self identityEvidence:@"metadata_revalidate"];','')
 t=t.replace('[self beginCandidate:@"metadata_lease_expired"];','beginCandidate();')
 t=t.replace('[self discardCandidate:@"candidate_expired"];','discardCandidate();')
 t=t.replace('[self discardCandidate:@"media_callback_timeout"];','discardCandidate();')
 t=t.replace('[self pollAt:now]','poll(now)').replace('NSString *line = nil;','const char *line=NULL;')
 t=t.replace('[_timeline lineAtTime:position]','lookup(position)').replace('_track.duration','duration')
 t=t.replace('[self publishLine:nil playing:false force:false]','publish(NULL,false)')
 t=t.replace('[self publishLine:line playing:playing force:false]','publish(line,playing)')
 # Strip only fixed diagnostic call, preserving following actual state mutations.
 t=re.sub(r'MSMusicEvidence\([^;]+;','',t)
 t=t.replace('_stateReason = @"music_stale";','(void)0;').replace('[self tick];','tick();')
 assert '[' not in t and '@' not in t,t
 return t
hint=common(hint);tick=common(tick)
fixture='''
#include <stdbool.h>
#include <stddef.h>
#include <math.h>
#include <assert.h>
#include <stdio.h>
static bool _timer=true,eligible=true,_playing=true,_awaitingFreshInfo=false,_track=true,_lyricsAwaitingFreshInfo=false;
static bool _sourceFromPID=true,sameDirect=false,_metadataRevalidate=false,_reading=false,_readTimedOut=false,_allowed=true,_lyrics=true,_progressAvailable=true;
static int _verifiedPID=123, _readGeneration=10,_trackGeneration=10,polls,hard,blank,shown;
static double clockNow=100,_validAt=100,_readAt=99.5,_pollAt=102,_candidateUntil,_elapsed=10,_stamp=100,_rate=1,duration=120;
static const char *directName=NULL,*lastLine;
static void tick(void);
static void hardChange(void){hard++;_playing=false;_awaitingFreshInfo=true;}
static void beginCandidate(void){_playing=false;_awaitingFreshInfo=true;_metadataRevalidate=false;}
static void discardCandidate(void){beginCandidate();_track=false;}
static void poll(double now){(void)now;polls++;_reading=true;_readAt=clockNow;}
static const char *lookup(double p){return p>=0&&p<duration?"stable":NULL;}
static void publish(const char *line,bool playing){lastLine=line;if(!line||!playing)blank++;else shown++;}
'''
body=fixture+lease+candidate+policy+'\nstatic void tick(void){'+tick+'}\nstatic void hint(void){'+hint+'}\n'
cases='''
int main(void){
 for(int step=0;step<5;step++) {
  clockNow=_validAt+.5;_readAt=_validAt;_reading=true;
  int gen=_readGeneration;int before=blank;
  for(int i=0;i<20;i++)hint();
  assert(_readGeneration==gen&&hard==0&&blank==before&&lastLine);
  assert(_reading&&_metadataRevalidate&&_validAt==100+step*.5);
  // Real completed same-track callbacks reset revalidation and renew evidence.
  _metadataRevalidate=false;_reading=false;_validAt=clockNow;_stamp=clockNow;
 }
 clockNow=_validAt+.5;_reading=true;hint();assert(lastLine);
 clockNow=_validAt+1.01;tick();assert(!lastLine&&!_playing);
 // Expired/initial unknown samples stay invisible but a hint must not cancel
 // the physical read which alone can replace them. Check a whole hint storm.
 double old=_validAt;int gen=_readGeneration;
 for(int i=0;i<100;i++)hint();
 assert(hard==0&&_readGeneration==gen&&_reading&&_validAt==old&&!_playing&&!lastLine);
 // Dependency seam: real coherent callbacks complete the retained generation.
 _reading=false;_playing=true;_awaitingFreshInfo=false;_validAt=clockNow;_stamp=clockNow;
 _pollAt=clockNow+2.;tick();assert(lastLine&&_playing);
 hardChange();tick();assert(!lastLine&&!_playing);
 puts("PASS actual hint/tick control flow: fresh and expired hint storms preserve in-flight generation; old evidence hidden; coherent completion recovers; hard changes clear");return 0;
}
'''
variants={'baseline':body,
 'expired_hint_cancels':body.replace('beginCandidate();\n        _pollAt', 'hardChange();++_readGeneration;\n        _pollAt'),
 'hint_cancels_inflight':body.replace('_metadataRevalidate = true;','++_readGeneration;_metadataRevalidate = true;'),
 'hint_blanks_line':body.replace('_lyrics && playing && _progressAvailable','_lyrics && playing && !_metadataRevalidate && _progressAvailable'),
 'hint_renews_lease':body.replace('_metadataRevalidate = true;','_validAt=clockNow;_metadataRevalidate = true;')}
temporary=tempfile.TemporaryDirectory(prefix='soft-refresh-evidence-')
E=Path(temporary.name);rows=[]
with tempfile.TemporaryDirectory(prefix='soft-refresh-') as tmp:
 for name,code in variants.items():
  c=Path(tmp)/(name+'.c');exe=Path(tmp)/name;c.write_text(code+cases)
  r=subprocess.run(['cc','-std=c11','-Wall','-Wextra','-Werror','-pedantic',str(c),'-lm','-o',str(exe)],capture_output=True,text=True,timeout=60)
  assert r.returncode==0,(name,'compile failure not a kill',r.stderr)
  run=subprocess.run([str(exe)],capture_output=True,text=True,timeout=15)
  assert run.returncode==0 if name=='baseline' else run.returncode!=0 and 'Assertion' in run.stderr,(name,run.stdout,run.stderr)
  rows.append(dict(name=name,compile=0,exit=run.returncode,stdout=run.stdout,stderr=run.stderr))
(E/'RECEIPTS.json').write_text(json.dumps(rows,indent=2)+'\n');(E/'production-translated.c').write_text(body+cases)
print('PASS exact production hint/tick translated controls and four compiled/runtime-rejected regressions; native runtime NOTRUN')
