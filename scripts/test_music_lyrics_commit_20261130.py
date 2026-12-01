#!/usr/bin/env python3
"""Compile selected production control flow; no Apple/runtime/provider model.
Only ObjC dependency calls (clock, player lookup, timeline lookup, bridge sink,
client cancel) are seams. Extracted guards/state mutations execute as C.
All generated sources/binaries and compiler/runtime receipts remain on disk.
"""
from pathlib import Path
import argparse, hashlib, json, os, re, subprocess

ROOT = Path(__file__).resolve().parents[1]
CORE = ROOT / 'src/ios/MiniSightCore'
if not CORE.is_dir(): CORE = ROOT
P = argparse.ArgumentParser()
P.add_argument('--source', type=Path, default=CORE / 'MiniSightMusicMonitor.m')
P.add_argument('--pre-fix', type=Path)
P.add_argument('--evidence', type=Path, default=ROOT / 'lyrics-completion-evidence')
a = P.parse_args()
a.evidence.mkdir(parents=True, exist_ok=True)

def body(s, signature):
    start = s.index(signature + ' {'); at = s.index('{', start)
    return balanced(s, at)

def balanced(s, at):
    i = at + 1; depth = 1
    while depth:
        depth += (s[i] == '{') - (s[i] == '}'); i += 1
    return s[at+1:i-1]

def translate(t):
    t = re.sub(r'//[^\n]*', '', t)
    t = t.replace('typeof(self) self = weakSelf;', '')
    t = t.replace('!self ||', '!ownerAlive ||').replace('self->', '')
    t = re.sub(r'MSMusicEvidence\([^;]+;', '', t)
    t = re.sub(r'\[self identityEvidence:[^;]+;', '', t)
    t = t.replace('NSString *reason = nil, *direct = MSMusicResolvePlayer(&reason);', 'const char *direct=directName;')
    t = t.replace('NSString *sourceReason = nil, *direct = MSMusicResolvePlayer(&sourceReason);', 'const char *direct=directName;')
    t = t.replace('direct.length && [direct isEqualToString:_source]', 'direct && sameDirect')
    t = t.replace('[player isEqualToString:direct]', 'eq(player,direct)')
    t = t.replace('NSDate.date.timeIntervalSince1970', '(clockNow+1000.)')
    t = t.replace('MSMusicNow()', 'clockNow').replace('[self refreshPresentation]', 'eligible')
    t = t.replace('NSString *line = nil;', 'const char *line=NULL;')
    t = t.replace('NSString *safeLine = [line isKindOfClass:NSString.class] && line.length <= 240 ? line : @"";', 'const char *safeLine = line && strlen(line)<=240 ? line : "";')
    t = t.replace('[_timeline lineAtTime:position]', 'lookup(position)').replace('_track.duration', 'duration')
    t = t.replace('_stateReason = @"music_stale";', '_stateReason = "music_stale";')
    t = t.replace('[_client cancel];', 'cancelClient();')
    t = t.replace('[self handleMediaChange];', 'hardChange();')
    t = t.replace('[self tick];', 'tick();').replace('[self pollAt:now]', 'poll(now)')
    t = t.replace('[self publishLine:_snapshot[@"line"] playing:[_snapshot[@"playing"] boolValue] force:NO]', 'publish(snapshotLine,snapshotPlaying)')
    t = t.replace('[self publishLine:nil playing:NO force:NO]', 'publish(NULL,false)')
    t = t.replace('[self publishLine:line playing:playing force:NO]', 'publish(line,playing)')
    t = re.sub(r'\[self beginCandidate:@"([^"]+)"\]', r'beginCandidate("\1")', t)
    t = re.sub(r'\[self discardCandidate:@"([^"]+)"\]', r'discardCandidate("\1")', t)
    t = t.replace('[self beginPause]', 'beginPause()')
    for old, new in [('NSTimeInterval','double'),('NSUInteger','size_t'),('BOOL','bool'),('YES','true'),('NO','false'),('nil','NULL')]:
        t = re.sub(r'\b'+old+r'\b', new, t)
    t = t.replace('@"', '"')
    assert '[' not in t and '@' not in t and 'self' not in t, t
    return t

FIXTURE = r'''
#include <stdbool.h>
#include <stddef.h>
#include <math.h>
#include <string.h>
#include <assert.h>
#include <stdio.h>
static bool _timer,eligible,_allowed,_lyrics,_playing,_awaitingFreshInfo,_lyricsAwaitingFreshInfo;
static bool _progressAvailable,_metadataRevalidate,_reading,_readTimedOut,_sourceFromPID,_fetching;
static bool _scopedReader,MSMusicPID,_lyricsRequestFinished,ownerAlive,sameDirect;
static const char *_track,*_timeline,*_identity,*_identifier,*_lyricsDetail,*_stateReason;
static const char *snapshotLine,*directName;
static bool snapshotPlaying;
static int _verifiedPID,polls,cancels,commits;
static size_t _readGeneration,_trackGeneration,_identityEpoch;
static double clockNow,_validAt,_readAt,_pollAt,_candidateUntil,_elapsed,_stamp,_rate,duration;
static double _progressSampleWall,_progressPosition,lastTime;
static bool eq(const char*a,const char*b){return a&&b&&!strcmp(a,b);}
static void tick(void);
static void publish(const char *,bool);
static void beginCandidate(const char *);
static void discardCandidate(const char *);
static void beginPause(void);
static void cancelClient(void){++cancels;}
static void hardChange(void){++_readGeneration;beginCandidate("identity_revalidate");publish(NULL,false);}
static void poll(double now){++polls;_reading=true;_readAt=now;_pollAt=now+2.;}
static const char *lookup(double p){
 if(!_timeline||p<0||p>=duration)return NULL;
 if(eq(_timeline,"A"))return p<11?"A first":p<13?"A second":"A third";
 return p<11?"B first":p<13?"B second":"B third";
}
static void reset(void){
 _timer=eligible=_allowed=_lyrics=_playing=_progressAvailable=ownerAlive=true;
 _awaitingFreshInfo=_lyricsAwaitingFreshInfo=_metadataRevalidate=_reading=_readTimedOut=false;
 _sourceFromPID=MSMusicPID=true;_scopedReader=false;_fetching=false;_lyricsRequestFinished=true;sameDirect=false;
 _track="track A";_timeline="A";_identity=_identifier="A";_lyricsDetail=_stateReason=NULL;
 snapshotLine="A first";snapshotPlaying=true;directName=NULL;_verifiedPID=123;
 polls=cancels=commits=0;_readGeneration=10;_trackGeneration=20;_identityEpoch=0;
 clockNow=_validAt=_stamp=100.;_readAt=99.5;_pollAt=102.;_candidateUntil=0.;
 _elapsed=10.;_rate=1.;duration=120.;_progressSampleWall=_progressPosition=lastTime=0.;
}
'''

def assemble(s):
    lease=s[s.index('static bool MSMusicMetadataLease('):s.index('static bool MSMusicCandidateAlive(')]
    candidate=s[s.index('static bool MSMusicCandidateAlive('):s.index('// Music input owns')]
    source=s[s.index('static inline bool MSMusicMetadataSourceOK('):s.index('static bool MSMusicPIDMatches(')]
    methods=''
    for name,sig,args in [('beginCandidate','- (void)beginCandidate:(NSString *)reason','const char *reason'),('discardCandidate','- (void)discardCandidate:(NSString *)reason','const char *reason'),('beginPause','- (void)beginPause','void'),('tick','- (void)tick','void'),('hint','- (void)handleMetadataChange','void')]:
        methods+='\nstatic void '+name+'('+args+'){'+translate(body(s,sig))+'}\n'
    cfg=body(s,'- (void)configureAllowed:(BOOL)allowed lyrics:(BOOL)lyrics motion:(BOOL)motion container:(NSString *)container presentation:(NSDictionary *)presentation')
    cfg=balanced(cfg,cfg.index('{',cfg.index('if (!changed)')))
    methods+='\nstatic void sameConfigure(void){'+translate(cfg)+'}\n'
    commit=body(s,'- (void)publishLine:(NSString *)line playing:(BOOL)playing force:(BOOL)force').split('    NSString *source =',1)[0]
    methods+='\nstatic void publish(const char *line,bool playing){'+translate(commit)+'\n snapshotLine=safeLine;snapshotPlaying=playing;lastTime=now;++commits;}\n'
    callback=s[s.index('[self->_client fetchTrack:'):]
    callback=callback[callback.index('typeof(self) self = weakSelf;'):]
    callback=callback[:callback.index('[self tick];')+len('[self tick];')]
    methods+='\nstatic void receipt(size_t generation,const char *timeline,const char *detail,const char *player){'+translate(callback)+'}\n'
    return FIXTURE+lease+candidate+source+methods

CASES = r'''
int main(void){
 // Same configuration is not a sample: advance by real monotonic time and
 // resolve the new line, not the old snapshot. No track generation is renewed.
 reset();clockNow=101.25;sameConfigure();
 assert(eq(snapshotLine,"A second")&&snapshotPlaying&&_validAt==100.&&_trackGeneration==20);
 clockNow=103.2;sameConfigure();assert(eq(snapshotLine,"A third")&&snapshotPlaying);
 // A delayed runloop/configuration callback may precede the timer callback.
 reset();clockNow=106.01;sameConfigure();
 assert(!snapshotPlaying&&(!snapshotLine||!snapshotLine[0])&&_validAt==100.);
 // Independently exercise the actual commit fence, not just the fixed caller.
 reset();clockNow=106.01;publish("A first",true);
 assert(!snapshotPlaying&&(!snapshotLine||!snapshotLine[0])&&_validAt==100.);
 reset();_metadataRevalidate=true;clockNow=101.01;publish("A first",true);
 assert(!snapshotPlaying&&(!snapshotLine||!snapshotLine[0])&&_validAt==100.);
 // Exactly one second is still permitted; hints may not move the lease origin.
 reset();_metadataRevalidate=true;clockNow=101.;publish("A first",true);
 assert(snapshotPlaying&&eq(snapshotLine,"A first")&&_validAt==100.);
 reset();_lyricsAwaitingFreshInfo=true;publish("A first",true);
 assert(snapshotPlaying&&(!snapshotLine||!snapshotLine[0])&&_lyricsAwaitingFreshInfo);
 reset();_progressAvailable=false;publish("A first",true);
 assert(snapshotPlaying&&(!snapshotLine||!snapshotLine[0]));
 reset();_timeline=NULL;publish("A first",true);assert(!snapshotLine||!snapshotLine[0]);
 reset();_track=NULL;publish("A first",true);assert(!snapshotLine||!snapshotLine[0]);
 reset();_allowed=false;publish("A first",true);assert(!snapshotPlaying&&(!snapshotLine||!snapshotLine[0]));
 reset();_playing=false;publish("A first",true);assert(!snapshotPlaying&&(!snapshotLine||!snapshotLine[0]));
 reset();_awaitingFreshInfo=true;publish("A first",true);assert(!snapshotPlaying&&(!snapshotLine||!snapshotLine[0]));
 reset();_timer=false;sameConfigure();assert(!snapshotPlaying&&(!snapshotLine||!snapshotLine[0]));
 // Known metadata hints keep their non-renewable lease and never cancel an
 // in-flight sandwich. The expired branch remains hidden without orphan reads.
 reset();_reading=true;clockNow=100.5;size_t gen=_readGeneration;
 for(int i=0;i<100;i++)hint();
 assert(_readGeneration==gen&&_reading&&_validAt==100.&&snapshotPlaying&&snapshotLine[0]);
 clockNow=101.01;hint();assert(_reading&&_readGeneration==gen&&!snapshotPlaying);
 double deadline=_candidateUntil;
 for(int i=0;i<100;i++){hint();}
 assert(_candidateUntil==deadline&&_validAt==100.);
 // Production monitor receipt requires a fresh identity/progress sample before
 // a visible line. Provider/deadline/candidate identity internals are separate.
 reset();_timeline=NULL;_fetching=true;clockNow=100.6;
 receipt(20,"A","synced","com.netease.cloudmusic");
 assert(!_fetching&&_lyricsRequestFinished&&_lyricsAwaitingFreshInfo&&eq(_timeline,"A"));
 assert(!snapshotLine||!snapshotLine[0]);
 // Controlled provider seam: a coherent same-source/PID sample finishes.
 _reading=false;_validAt=clockNow;_stamp=clockNow;_elapsed=11.2;
 _lyricsAwaitingFreshInfo=false;_awaitingFreshInfo=false;_playing=true;_pollAt=clockNow+2.;
 tick();assert(eq(snapshotLine,"A second")&&snapshotPlaying);
 // The hidden candidate has one absolute three-second deadline. Neither
 // configuration nor hint storms may extend it; a late receipt is fenced.
 reset();_reading=true;size_t candidateGen=_trackGeneration;beginCandidate("identity_revalidate");
 double candidateDeadline=_candidateUntil;clockNow=100.5;
 for(int i=0;i<100;i++){hint();}
 assert(_candidateUntil==candidateDeadline&&_validAt==100.);
 clockNow=103.01;tick();
 assert(!_track&&!_timeline&&_trackGeneration>candidateGen&&cancels>0&&!snapshotPlaying);
 receipt(candidateGen,"A","synced","com.netease.cloudmusic");assert(!_timeline);
 // A real pause cancels the pending generation, not a metadata hint.
 reset();size_t old=_trackGeneration;beginPause();
 assert(cancels==1&&_trackGeneration==old+1&&!snapshotPlaying&&_candidateUntil==103.);
 receipt(old,"B","synced","com.netease.cloudmusic");assert(eq(_timeline,"A")&&!snapshotPlaying);
 // Switching A -> B cancels A; its late receipt must never install or publish.
 reset();old=_trackGeneration;discardCandidate("track_changed");publish(NULL,false);
 _track="track B";_playing=true;_awaitingFreshInfo=false;_progressAvailable=true;_fetching=true;
 receipt(old,"A","synced","com.netease.cloudmusic");assert(!_timeline&&_fetching);
 receipt(_trackGeneration,"B","synced","com.netease.cloudmusic");
 assert(eq(_timeline,"B")&&_lyricsAwaitingFreshInfo&&(!snapshotLine||!snapshotLine[0]));
 _validAt=_stamp=clockNow;_elapsed=11.5;_lyricsAwaitingFreshInfo=false;_pollAt=clockNow+2.;tick();
 assert(eq(snapshotLine,"B second")&&snapshotPlaying);
 // Direct-only source disagreement is still a hard revalidation, not admission.
 reset();MSMusicPID=false;directName="com.unsupported.player";_timeline=NULL;_fetching=true;
 receipt(20,"A","synced","com.netease.cloudmusic");
 assert(!snapshotPlaying&&_awaitingFreshInfo&&_readGeneration==11);
 // Hidden, disabled and retired-owner receipts do not mutate state.
 reset();_allowed=false;_fetching=true;receipt(20,"B","synced","com.netease.cloudmusic");assert(eq(_timeline,"A")&&_fetching);
 reset();_lyrics=false;_fetching=true;receipt(20,"B","synced","com.netease.cloudmusic");assert(eq(_timeline,"A")&&_fetching);
 reset();ownerAlive=false;_fetching=true;receipt(20,"B","synced","com.netease.cloudmusic");assert(eq(_timeline,"A")&&_fetching);
 puts("PASS production same-config/tick/commit/metadata/receipt/pause/switch controls");
 return 0;
}
'''

s = a.source.read_text()
versions = [('fixed',s,True)]
# Each mutation must be present, compile successfully, and then fail an assert.
changes = [
 ('cached_config_replay', 'if (_timer && _allowed) [self tick];\n        else [self publishLine:nil playing:NO force:NO];', '[self publishLine:_snapshot[@"line"] playing:[_snapshot[@"playing"] boolValue] force:NO];'),
 ('stale_commit_admitted', 'sampleNow - _validAt <= 6.', 'sampleNow - _validAt <= 600.'),
 ('soft_lease_ignored', '(!_metadataRevalidate || MSMusicMetadataLease(YES, YES, sampleNow, _validAt))', 'true'),
 ('receipt_fence_ignored', '!playing || _lyricsAwaitingFreshInfo ||', '!playing || false ||'),
 ('progress_fence_ignored', '!_progressAvailable || !_track || !_timeline', 'false || !_track || !_timeline'),
 ('late_generation_admitted', 'generation != self->_trackGeneration', '(generation == 0 && generation != self->_trackGeneration)'),
 ('result_skips_revalidation', 'self->_lyricsAwaitingFreshInfo = YES;', 'self->_lyricsAwaitingFreshInfo = NO;'),
]
for name,old,new in changes:
    assert s.count(old)==1,(name,s.count(old))
    versions.append((name,s.replace(old,new),False))
if a.pre_fix: versions.append(('pre_fix_recovered_music',a.pre_fix.read_text(),False))
rows=[]
for name,source,good in versions:
    c=a.evidence/(name+'.c'); exe=a.evidence/(name+'.bin')
    c.write_text(assemble(source)+CASES)
    cmd=[os.environ.get('CC','cc'),'-std=c11','-Wall','-Wextra','-Werror','-pedantic',str(c),'-lm','-o',str(exe)]
    build=subprocess.run(cmd,capture_output=True,text=True,timeout=60)
    row=dict(name=name,source_sha256=hashlib.sha256(source.encode()).hexdigest(),compile_command=cmd,compile_exit=build.returncode,compile_stdout=build.stdout,compile_stderr=build.stderr)
    rows.append(row)
    (a.evidence/'RECEIPTS.json').write_text(json.dumps(rows,indent=2)+'\n')
    assert build.returncode==0,(name,'compile failure is NOT a runtime kill',build.stderr)
    run=subprocess.run([str(exe)],capture_output=True,text=True,timeout=15)
    row.update(runtime_exit=run.returncode,stdout=run.stdout,stderr=run.stderr)
    (a.evidence/'RECEIPTS.json').write_text(json.dumps(rows,indent=2)+'\n')
    assert run.returncode==0 if good else run.returncode!=0 and 'Assertion' in run.stderr,(name,row)
    print(name+': compile=0 runtime='+str(run.returncode)+(' PASS' if good else ' REJECTED'))
print('Portable production excerpts only. Apple ObjC/runtime and visible UI NOTRUN.')
