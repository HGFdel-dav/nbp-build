"""Pinned SwiftNIO 2.103.0 declaration adapter for the unmodified iOS 15.5 SDK.
SE-0341 + SE-0346: opaque input parameters desugar to generic parameters/where.
Do not downgrade NIO, replace the Swift standard library, or change function bodies.
"""
from pathlib import Path
import hashlib,json,os,platform,plistlib,subprocess,sys,tempfile

REVISION='21de5f08c1a166a6dd293d0e587ad977bf8dac5d'
DIRECTORY='Sources/_NIODataStructures'
HASHES={
 'Heap.swift':'b4646fd95e112661789d8e85d484df77579bc683fc928ca2ae1f8b26e2c03581',
 'PriorityQueue.swift':'e1f8b910883246c17b1fcb9304be37719567a07a3eb8e1c7eba9fa5591a314b5',
 '_TinyArray.swift':'e500eb3fb6752fa20e2bf13580429c3cf029e969507e19e8fb249a87dbeb2beb',
}
# Exact reviewed declarations, not a generic source-code regex rewriter.
REPLACEMENTS=(
 ('public init(_ elements: some Sequence<Element>) {',
  'public init<S: Sequence>(_ elements: S) where S.Element == Element {'),
 ('public init(_ elements: some Sequence<Result<Element, some Error>>) throws {',
  'public init<S: Sequence, E: Error>(_ elements: S) throws where S.Element == Result<Element, E> {'),
 ('public mutating func append(contentsOf newElements: some Sequence<Element>) {',
  'public mutating func append<S: Sequence>(contentsOf newElements: S) where S.Element == Element {'),
 ('    init(_ elements: some Sequence<Element>) {',
  '    init<S: Sequence>(_ elements: S) where S.Element == Element {'),
 ('    init(_ newElements: some Sequence<Result<Element, some Error>>) throws {',
  '    init<S: Sequence, E: Error>(_ newElements: S) throws where S.Element == Result<Element, E> {'),
 ('    mutating func append(contentsOf newElements: some Sequence<Element>) {',
  '    mutating func append<S: Sequence>(contentsOf newElements: S) where S.Element == Element {'),
 ('mutating func appendRemainingElements(from iterator: inout some IteratorProtocol<Element>) {',
  'mutating func appendRemainingElements<I: IteratorProtocol>(from iterator: inout I) where I.Element == Element {'),
)

def need(ok,message):
 if not ok:raise ValueError(message)

def digest(data):return hashlib.sha256(data).hexdigest()

def adapt(raw):
 need(digest(raw)==HASHES['_TinyArray.swift'],'unreviewed TinyArray source')
 text=raw.decode()
 for old,new in REPLACEMENTS:
  need(text.count(old)==1,'declaration count drift')
  text=text.replace(old,new)
 result=text.encode()
 for old,new in reversed(REPLACEMENTS):
  need(text.count(new)==1,'ambiguous adapted declaration')
  text=text.replace(new,old)
 need(text.encode()==raw,'adapter changed a function body')
 return result

def read_inputs(root,patched=False):
 root=Path(root);need(root.is_dir() and not root.is_symlink(),'unsafe NIO checkout')
 folder=root/DIRECTORY
 need(folder.resolve().is_relative_to(root.resolve()),'NIO source escapes checkout')
 data={}
 for name,want in HASHES.items():
  p=folder/name;need(p.is_file() and not p.is_symlink(),'missing or unsafe NIO source: '+name)
  raw=p.read_bytes()
  if not (patched and name=='_TinyArray.swift'):need(digest(raw)==want,'NIO source fingerprint drift: '+name)
  data[name]=raw
 return data

def native_command(swift,sdk,sources):
 return [swift,'-typecheck','-parse-as-library','-module-name','_NIODataStructures',
         '-swift-version','6','-target','arm64-apple-ios12.0','-sdk',str(sdk),
         '-enable-experimental-feature','Lifetimes','-enable-upcoming-feature','MemberImportVisibility',
         *map(str,sources)]

def run(args,env):
 return subprocess.run(list(map(str,args)),env=env,text=True,capture_output=True,timeout=120)

def passed(result,label):
 if result.returncode:
  print(result.stderr[-9000:],file=sys.stderr)
  raise ValueError(label+' failed; no App build or publication')

def check_checkout(root,env,patched=False):
 q=run(['git','-C',root,'rev-parse','HEAD'],env);passed(q,'NIO revision check')
 need(q.stdout.strip()==REVISION,'NIO resolved revision drift')
 q=run(['git','-C',root,'status','--porcelain','--untracked-files=no'],env);passed(q,'NIO worktree check')
 want=' M '+DIRECTORY+'/_TinyArray.swift' if patched else ''
 need(q.stdout.rstrip('\r\n')==want,'unreviewed NIO tracked edits')

def verify(root,receipt,env):
 check_checkout(root,env,True);data=read_inputs(root,True);r=json.loads(Path(receipt).read_text())
 need(r.get('schema')==1 and r.get('revision')==REVISION and r.get('source_sha256')==HASHES and r.get('sdk')==str(Path(env['MINIS_IOS_SDK']).resolve(strict=True)) and r.get('device_typecheck')=='PASS' and r.get('original_rejected') is True and r.get('host_equivalence')=='PASS','missing native NIO validation')
 raw=data['_TinyArray.swift'];text=raw.decode()
 for old,new in reversed(REPLACEMENTS):
  need(text.count(new)==1,'adapted source drift');text=text.replace(new,old)
 need(adapt(text.encode())==raw and r.get('adapted_sha256')==digest(raw),'adapted NIO receipt mismatch')
 print('PASS pinned NIO declarations and native receipt still match')

def prepare(root,receipt,env):
 need(platform.system()=='Darwin' and platform.machine()=='arm64','native NIO gate requires hosted Apple silicon')
 root=Path(root);receipt=Path(receipt);check_checkout(root,env)
 data=read_inputs(root);corrected=adapt(data['_TinyArray.swift'])
 sdk=Path(env['MINIS_IOS_SDK']).resolve(strict=True)
 with (sdk/'SDKSettings.plist').open('rb') as f:need(plistlib.load(f).get('Version')=='15.5','wrong native SDK')
 # Never expose a publication credential to compilers or probes.
 need(not any(env.get(k) for k in ('OPENMINIS_PRIVATE_ARTIFACT_TOKEN','OPENMINIS_PRIVATE_DELIVERY_APPROVAL')),'private credential leaked into NIO gate')
 hostenv=dict(env)
 for k in ('SDKROOT','IPHONEOS_DEPLOYMENT_TARGET'):hostenv.pop(k,None)
 q=run(['/usr/bin/xcrun','--find','swiftc'],hostenv);passed(q,'Swift discovery');swift=q.stdout.strip();need(Path(swift).is_file(),'missing Swift compiler')
 q=run(['/usr/bin/xcrun','--sdk','macosx','--show-sdk-path'],hostenv);passed(q,'host SDK discovery');host_sdk=q.stdout.strip();need(Path(host_sdk).is_dir(),'missing host SDK')
 probe=Path(__file__).with_name('cm406_nio155_probe.swift').read_bytes()
 with tempfile.TemporaryDirectory(prefix='nio155-gate-') as tmp:
  tmp=Path(tmp);before=tmp/'before';after=tmp/'after';before.mkdir();after.mkdir()
  for name,raw in data.items():
   (before/name).write_bytes(raw);(after/name).write_bytes(corrected if name=='_TinyArray.swift' else raw)
  original=run(native_command(swift,sdk,[before/n for n in HASHES]),hostenv)
  valid_negative=original.returncode!=0 and "protocol 'Sequence' does not have primary associated types" in original.stderr and "protocol 'IteratorProtocol' does not have primary associated types" in original.stderr
  if not valid_negative:print(original.stderr[-9000:],file=sys.stderr)
  need(valid_negative,'original iOS 15.5 failure not reproduced; SDK or source changed')
  result=run(native_command(swift,sdk,[after/n for n in HASHES]),hostenv);passed(result,'adapted whole _NIODataStructures iOS 15.5 typecheck')
  outputs=[]
  for directory in (before,after):
   (directory/'main.swift').write_bytes(probe);exe=directory/'probe'
   build=run([swift,'-swift-version','6','-O','-sdk',host_sdk,directory/'_TinyArray.swift',directory/'main.swift','-o',exe],hostenv);passed(build,'host TinyArray behavior compile')
   result=run([exe],hostenv);passed(result,'host TinyArray behavior run');need(result.stdout.splitlines() and result.stdout.splitlines()[-1].startswith('PASS TinyArray behavior '),'missing executed behavior cases');outputs.append(result.stdout)
  need(outputs[0]==outputs[1],'TinyArray behavior changed')
 # No source checkout writes before both native checks actually pass.
 path=root/DIRECTORY/'_TinyArray.swift';need(path.read_bytes()==data['_TinyArray.swift'],'NIO source changed during validation')
 receipt.parent.mkdir(parents=True,exist_ok=True)
 r=dict(schema=1,revision=REVISION,source_sha256=HASHES,adapted_sha256=digest(corrected),original_rejected=True,device_typecheck='PASS',host_equivalence='PASS',host_result=outputs[0].strip(),sdk=str(sdk))
 try:
  with tempfile.NamedTemporaryFile(dir=path.parent,delete=False) as f:temp=Path(f.name);f.write(corrected)
  temp.chmod(path.stat().st_mode);os.replace(temp,path)
  receipt.write_text(json.dumps(r,indent=2)+'\n');verify(root,receipt,env)
 except BaseException:
  path.write_bytes(data['_TinyArray.swift'])
  if receipt.exists():receipt.unlink()
  raise
 print('PASS NIO 2.103.0 seven declaration adaptations: original device rejection, corrected whole module, host behavior equivalence')

def upstream(root,env,restore=False):
 """Remove only the exact R16 cached edit. Never discard unknown changes."""
 root=Path(root);data=read_inputs(root,True);raw=data['_TinyArray.swift']
 if digest(raw)==HASHES['_TinyArray.swift']:
  check_checkout(root,env);print('PASS pinned NIO upstream source is pristine');return
 need(restore,'NIO upstream source changed after restoration')
 text=raw.decode()
 for old,new in reversed(REPLACEMENTS):
  need(text.count(new)==1,'unknown NIO modification; will not overwrite')
  text=text.replace(new,old)
 original=text.encode();need(adapt(original)==raw,'cached NIO modification is not exactly the R16 adapter')
 check_checkout(root,env,True)
 path=root/DIRECTORY/'_TinyArray.swift';temp=None
 try:
  with tempfile.NamedTemporaryFile(dir=path.parent,delete=False) as f:temp=Path(f.name);f.write(original)
  temp.chmod(path.stat().st_mode)
  need(path.read_bytes()==raw,'NIO cache changed during restore')
  os.replace(temp,path);temp=None
  read_inputs(root);check_checkout(root,env)
 except BaseException:
  # Own exact write only; never reset the repository or delete its cache.
  if path.read_bytes()==original:path.write_bytes(raw)
  raise
 finally:
  if temp is not None and temp.exists():temp.unlink()
 print('PASS restored only the exact R16 NIO cache edit to pinned upstream bytes')

if __name__=='__main__':
 try:
  need(len(sys.argv)==2 and sys.argv[1] in ('prepare','verify','restore-upstream','verify-upstream'),'unexpected NIO operation')
  root=Path('SPMCache/checkouts/swift-nio');receipt=Path('cm406-nio155.json');env=dict(os.environ)
  if sys.argv[1] in ('restore-upstream','verify-upstream'):upstream(root,env,sys.argv[1]=='restore-upstream')
  else:(prepare if sys.argv[1]=='prepare' else verify)(root,receipt,env)
 except (OSError,ValueError,KeyError,subprocess.SubprocessError) as ex:
  print('NIO155 gate stopped: '+(str(ex) if isinstance(ex,ValueError) else type(ex).__name__),file=sys.stderr);sys.exit(1)
