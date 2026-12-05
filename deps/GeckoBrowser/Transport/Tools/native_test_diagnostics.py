"""Bounded test-only output/report helpers. No network, debugger, retry or raw core dump.
IPS one/two-object handling follows the project's CrashIPSSymbolicator.swift;
identity/time/path matching is intentionally stricter here. Not an Apple parser guarantee.
"""
from pathlib import Path
import datetime,hashlib,json,os,re,stat,time
MAX_LOG=1024*1024
MAX_REPORT=2*1024*1024
MAX_ENTRIES=512
MAX_REPORTS=8
MAX_FRAMES=32
POLL_SECONDS=5.0
SENSITIVE=re.compile(r'(?i)token|password|secret|authorization|credential|bearer|api.?key|cookie|nonce|ticket|private.?key|https?://|ssh://|gh[pousr]_|github_pat_|[\w.+%-]+@[\w.-]+|[A-Za-z0-9_+=/-]{48,}')
# Test PASS labels may contain nonce/ticket; they are exact fixed literals checked separately.
def scrub_line(text):
 if SENSITIVE.search(text):return '<withheld-diagnostic-line>'
 text=re.sub(r'(?<![\w])/(?:[^\s\"\'<>]+)', '<path>',text)
 text=re.sub(r'\b0x[0-9a-fA-F]{6,}\b','<address>',text)
 return ''.join(c if 32<=ord(c)<127 or c=='\t' else '?' for c in text)[:2048]
def safe_symbol(value):
 if not isinstance(value,str) or len(value)>180 or SENSITIVE.search(value) or '/' in value or '\\' in value:return '<withheld>'
 return value if re.fullmatch(r'[A-Za-z0-9_.$ +:\[\]()<>,*~@-]{1,180}',value) else '<withheld>'
def read_regular(path,limit):
 fd=os.open(path,os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK)
 with os.fdopen(fd,'rb') as f:
  a=os.fstat(f.fileno())
  if not stat.S_ISREG(a.st_mode) or a.st_size>limit:raise ValueError('unsafe or oversized diagnostic input')
  data=f.read(limit+1);b=os.fstat(f.fileno())
  if len(data)>limit or len(data)!=a.st_size or (a.st_dev,a.st_ino,a.st_size,a.st_mtime_ns)!=(b.st_dev,b.st_ino,b.st_size,b.st_mtime_ns):raise ValueError('diagnostic input changed')
  return data

def stamp(value):
 if not isinstance(value,str) or len(value)>80:raise ValueError('timestamp absent')
 dt=datetime.datetime.fromisoformat(value.replace('Z','+00:00'))
 if dt.tzinfo is None:raise ValueError('timestamp lacks timezone')
 return dt.timestamp()
def decode_ips(raw):
 def unique(pairs):
  out=dict(pairs)
  if len(out)!=len(pairs):raise ValueError('duplicate report key')
  return out
 def bad(_):raise ValueError('invalid number')
 decoder=json.JSONDecoder(object_pairs_hook=unique,parse_constant=bad)
 text=raw.decode('utf-8','strict').strip();first,offset=decoder.raw_decode(text);tail=text[offset:].strip()
 if not isinstance(first,dict):raise ValueError('report is not object')
 if tail:
  second,end=decoder.raw_decode(tail)
  if tail[end:].strip() or not isinstance(second,dict):raise ValueError('invalid report payload')
  return second
 return first

def match_ips(raw,program,pid,started,ended,binary,uuid=None):
 p=decode_ips(raw)
 if p.get('procName')!=program or type(p.get('pid')) is not int or p['pid']!=pid:return None
 launch=stamp(p.get('procLaunch'));capture=stamp(p.get('captureTime'))
 if abs(launch-started)>2 or not started-1<=capture<=ended+2 or capture<launch:return None
 if p.get('procPath')!=str(binary):return None
 images=p.get('usedImages');threads=p.get('threads');index=p.get('faultingThread')
 if not isinstance(images,list) or len(images)>256 or not isinstance(threads,list) or len(threads)>1024:return None
 if type(index) is not int or not 0<=index<len(threads):return None
 if uuid:
  matched=[x for x in images if isinstance(x,dict) and x.get('path')==str(binary) and str(x.get('uuid','')).lower()==uuid.lower()]
  if len(matched)!=1:return None
 thread=threads[index]
 if not isinstance(thread,dict) or not isinstance(thread.get('frames'),list):return None
 frames=[]
 for f in thread['frames'][:MAX_FRAMES]:
  if not isinstance(f,dict):continue
  i=f.get('imageIndex');offset=f.get('imageOffset')
  if type(i) is not int or not 0<=i<len(images) or type(offset) is not int or not 0<=offset<2**40:continue
  image=images[i]
  if not isinstance(image,dict):continue
  frames.append({'image':safe_symbol(image.get('name')),'symbol':safe_symbol(f.get('symbol')),'image_offset':offset})
 ex=p.get('exception',{});ex=ex if isinstance(ex,dict) else {}
 exception=ex.get('type');signal=ex.get('signal')
 return {'format':'ips','matched_program':program,'matched_pid':pid,'launch_time_matched':True,'binary_path_matched':True,'uuid_matched':bool(uuid),'exception':exception if exception in ('EXC_BAD_ACCESS','EXC_CRASH','EXC_BAD_INSTRUCTION','EXC_BREAKPOINT','EXC_RESOURCE') else 'unknown','signal':signal if signal in ('SIGSEGV','SIGABRT','SIGBUS','SIGILL','SIGTRAP','SIGKILL') else 'unknown','faulting_thread':index,'frames':frames,'frames_available':bool(frames)}

def match_legacy(raw,program,pid,started,ended,binary,uuid=None):
 # Legacy reports without launch time/path cannot be tied to this run: reject them.
 text=raw.decode('utf-8','strict')
 def field(name):
  values=re.findall(r'^'+re.escape(name)+r':\s*([^\r\n]+)',text,re.M)
  return values[0].strip() if len(values)==1 else None
 if field('Process')!=f'{program} [{pid}]' or field('Path')!=str(binary):return None
 launch=stamp(field('Launch Time'));capture=stamp(field('Date/Time'))
 if abs(launch-started)>2 or not started-1<=capture<=ended+2 or capture<launch:return None
 # UUID needs a unique matching image record; do not accept a mere UUID anywhere.
 if uuid:
  expected=re.escape(uuid.replace('-',''))
  image=re.findall(r'^\s*0x[0-9a-fA-F]+\s+-\s+0x[0-9a-fA-F]+\s+'+re.escape(program)+r'\s+[^\n]*<([A-Fa-f0-9-]+)>\s+(.+)$',text,re.M)
  if sum(u.replace('-','').lower()==uuid.replace('-','').lower() and path==str(binary) for u,path in image)!=1:return None
 fault=field('Crashed Thread')
 if not fault or not re.match(r'^\d+(?:\s|$)',fault):return None
 index=int(fault.split()[0]);section=re.search(r'^Thread '+str(index)+r' Crashed:[^\n]*\n(.*?)(?:\n\s*\n|\Z)',text,re.S|re.M)
 frames=[]
 if section:
  for line in section[1].splitlines()[:MAX_FRAMES]:
   m=re.match(r'^\s*\d+\s+(\S+)\s+0x[0-9a-fA-F]+\s+(.+?)(?:\s+\+\s+(\d+))?$',line)
   if m:frames.append({'image':safe_symbol(m[1]),'symbol':safe_symbol(m[2]),'symbol_offset':int(m[3]) if m[3] and len(m[3])<12 else 0})
 ex=field('Exception Type') or '';signal=re.search(r'\((SIG[A-Z]+)\)',ex)
 return {'format':'crash','matched_program':program,'matched_pid':pid,'launch_time_matched':True,'binary_path_matched':True,'uuid_matched':bool(uuid),'exception':ex.split()[0] if ex.split() and ex.split()[0] in ('EXC_BAD_ACCESS','EXC_CRASH','EXC_BAD_INSTRUCTION','EXC_BREAKPOINT') else 'unknown','signal':signal[1] if signal and signal[1] in ('SIGSEGV','SIGABRT','SIGBUS','SIGILL','SIGTRAP') else 'unknown','faulting_thread':index,'frames':frames,'frames_available':bool(frames)}

def report_candidates(roots,program,started):
 found=[];capability=[];limited=False
 for root in roots:
  root=Path(root)
  if root.is_symlink() or not root.is_dir():capability.append('unavailable');continue
  capability.append('readable')
  try:
   with os.scandir(root) as entries:
    for i,entry in enumerate(entries):
     if i>=MAX_ENTRIES:limited=True;break
     name=entry.name
     if not re.fullmatch(re.escape(program)+r'[_-][A-Za-z0-9_.-]{1,100}\.(?:ips|crash)',name):continue
     if entry.is_symlink() or not entry.is_file(follow_symlinks=False):continue
     st=entry.stat(follow_symlinks=False)
     if st.st_mtime<started-2:continue
     found.append((st.st_mtime,Path(entry.path)))
  except OSError:capability[-1]='unreadable'
 found.sort(key=lambda pair:pair[0],reverse=True)
 if len(found)>MAX_REPORTS:limited=True
 return [p for _,p in found[:MAX_REPORTS]],capability,limited

def collect_crash(roots,program,pid,started,ended,binary,uuid=None,wait_seconds=POLL_SECONDS,waiter=None):
 import threading
 waiter=waiter or threading.Event().wait
 deadline=time.monotonic()+min(max(wait_seconds,0),POLL_SECONDS);attempts=0;rejected=0;limited=False;capability=[]
 while True:
  attempts+=1;paths,capability,over=report_candidates(roots,program,started);limited|=over
  for p in paths:
   try:
    raw=read_regular(p,MAX_REPORT)
    result=(match_ips if p.suffix=='.ips' else match_legacy)(raw,program,pid,started,ended,binary,uuid)
    if result:
     result.update(status='matched',polls=attempts,scan_limited=limited,capability=capability)
     return result
    rejected+=1
   except (OSError,ValueError,UnicodeError,TypeError,RecursionError):rejected+=1
  if attempts>=11 or time.monotonic()>=deadline:break
  waiter(min(0.5,max(0,deadline-time.monotonic())))
 return {'status':'crash_report_missing','polls':attempts,'rejected_reports':rejected,'scan_limited':limited,'capability':capability,'matched_program':program,'matched_pid':pid,'frames_available':False}

def write_json(path,value):
 # Files are inside a freshly created 0700 evidence directory; no raw reports.
 raw=(json.dumps(value,ensure_ascii=True,sort_keys=True,indent=2)+'\n').encode()
 if len(raw)>256*1024:raise ValueError('diagnostic receipt too large')
 fd=os.open(path,os.O_WRONLY|os.O_CREAT|os.O_EXCL|os.O_NOFOLLOW,0o600)
 with os.fdopen(fd,'wb') as f:f.write(raw)

def preserve_symbols(work,evidence,program,limit=64*1024*1024):
 """Preserve only this program and its adjacent dSYM within a total bound."""
 work=Path(work);evidence=Path(evidence);binary=work/program;items=[];total=0;pending=[binary,work/(program+'.dSYM')];visited=0
 while pending:
  p=pending.pop()
  try:st=p.lstat()
  except FileNotFoundError:continue
  visited+=1
  if visited>128:raise ValueError('symbol inventory too large')
  if stat.S_ISLNK(st.st_mode):raise ValueError('symbol symlink refused')
  r=p.relative_to(work)
  if len(r.parts)>8 or not all(re.fullmatch(r'[A-Za-z0-9_.-]{1,120}',x) for x in r.parts):raise ValueError('symbol path refused')
  if stat.S_ISDIR(st.st_mode):
   with os.scandir(p) as entries:
    for entry in entries:
     if visited+len(pending)>=128:raise ValueError('symbol inventory too large')
     pending.append(Path(entry.path))
   continue
  if not stat.S_ISREG(st.st_mode):raise ValueError('symbol type refused')
  total+=st.st_size
  if total>limit:raise ValueError('symbol byte limit exceeded')
  items.append((p,r,st.st_size))
 if not items:return {'status':'no_binary','files':0,'bytes':0}
 dest=evidence/'symbols';dest.mkdir(mode=0o700);records=[]
 for p,rel,size in items:
  q=dest/rel;q.parent.mkdir(parents=True,exist_ok=True,mode=0o700);h=hashlib.sha256();written=0
  fd=os.open(p,os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK)
  with os.fdopen(fd,'rb') as src,q.open('xb') as out:
   st=os.fstat(src.fileno())
   if not stat.S_ISREG(st.st_mode) or st.st_size!=size:raise ValueError('symbol input changed')
   while True:
    b=src.read(8192)
    if not b:break
    written+=len(b)
    if written>size:raise ValueError('symbol grew')
    h.update(b);out.write(b)
   if written!=size:raise ValueError('symbol truncated')
  q.chmod(0o600);records.append({'file':str(rel),'bytes':written,'sha256':h.hexdigest()})
 return {'status':'preserved','files':len(records),'bytes':total,'records':records,'not_uploaded':True}
