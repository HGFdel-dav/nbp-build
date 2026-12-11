"""Gecko host preparation, used ONLY by explicitly approved macOS CI runners.
No shell profile edits, global default changes, fallback version, mirror or retry.
Pinned installer/manifest: fixed Firefox9c70d5d mozboot + Rust release metadata.
Tests exercise this module with disposable fake tools; no local Apple builds.
"""
from pathlib import Path
import hashlib,http.client,json,os,platform,re,selectors,signal,stat,subprocess,sys,time
RUST='1.100.0'
HOST='x86_64-apple-darwin'  # compatibility default for the original Intel offline fixtures
HOST_ARM='aarch64-apple-darwin'
TARGET='aarch64-apple-ios'
TOOLCHAIN=RUST+'-'+HOST
TOOLCHAINS={HOST:'1.100.0-x86_64-apple-darwin',HOST_ARM:'1.100.0-aarch64-apple-darwin'}
RUSTUP='1.29.0'
RUST_COMMIT='0ef1bc386059596dada8fb65b50425aab2ea637a'
CARGO_COMMIT_PREFIX='3acc79c0c'
INSTALLERS={
 HOST:('/rustup/archive/1.29.0/x86_64-apple-darwin/rustup-init','33cf85df9142bc6d29cbc62fa5ca1d4c29622cddb55213a4c1a43c457fb9b2d7'),
 HOST_ARM:('/rustup/archive/1.29.0/aarch64-apple-darwin/rustup-init','aeb4105778ca1bd3c6b0e75768f581c656633cd51368fa61289b6a71696ac7e1'),
}
INSTALLER_PATH,INSTALLER_SHA=INSTALLERS[HOST]
MANIFEST_PATH='/dist/channel-rust-1.100.0.toml'
MANIFEST_SHA='3051e859570f64a8c5acb9d09e87425db52c7d97287c67e8f6d57d7d34ef9258'
OUTPUT_LIMIT=256*1024
ENV_KEYS=('PATH','HOME','TMPDIR','USER','LOGNAME','LANG','LC_ALL','TZ','DEVELOPER_DIR')
_CANCEL=0
class Stop(ValueError):pass
class Cancelled(BaseException):pass
def need(ok,reason):
 if not ok:raise Stop(reason)
def checkpoint():
 if _CANCEL:raise Cancelled()
def emit(stage,status,**fields):
 print('GECKO_HOST_TOOLS '+json.dumps(dict(stage=stage,status=status,**fields),sort_keys=True),flush=True)
def digest(path):
 h=hashlib.sha256()
 with Path(path).open('rb') as f:
  for b in iter(lambda:f.read(65536),b''):
   checkpoint();h.update(b)
 return h.hexdigest()
def save(path,value):
 raw=(json.dumps(value,indent=2,sort_keys=True)+'\n').encode();need(len(raw)<65536,'receipt_limit')
 fd=os.open(path,os.O_WRONLY|os.O_CREAT|os.O_EXCL|os.O_NOFOLLOW,0o600)
 with os.fdopen(fd,'wb') as f:f.write(raw)
def host_for(env):
 machine=platform.machine();runner=env.get('RUNNER_ARCH')
 if machine=='x86_64' and runner in (None,'X64'):return HOST
 if machine in ('arm64','aarch64') and runner in (None,'ARM64'):return HOST_ARM
 raise Stop('unsupported_macos_host_architecture')
def gate(env):
 need(platform.system()=='Darwin','approved_Darwin_host_required')
 host=host_for(env)
 need(env.get('CI')=='true' and env.get('MINIS_GECKO_CI_BUILD_APPROVED')=='1','explicit_CI_build_grant_required')
 need(sys.version_info>=(3,10),'Python_3_10_required')
 return host
def clean_env(original):
 env={k:original[k] for k in ENV_KEYS+('RUNNER_ARCH',) if k in original}
 need(env.get('HOME') and Path(env['HOME']).is_absolute(),'host_home_required')
 env.update(CI='true',MINIS_GECKO_CI_BUILD_APPROVED='1',PYTHONNOUSERSITE='1',PYTHONDONTWRITEBYTECODE='1',MOZ_NOSPAM='1',RUSTUP_AUTO_INSTALL='0',RUSTUP_DIST_SERVER='https://static.rust-lang.org',RUSTUP_UPDATE_ROOT='https://static.rust-lang.org/rustup',CARGO_NET_RETRY='0')
 # An explicitly reviewed MOZCONFIG is set by the caller, never sourced from a shell.
 if original.get('MOZCONFIG'):env['MOZCONFIG']=original['MOZCONFIG']
 return env
class Commands:
 """One actual process per call. No raw output/argv/env persisted, bounded replies."""
 def __init__(self):self.events=[]
 def run(self,stage,args,env,cwd,timeout=30,allow_failure=False):
  checkpoint();p=None;output=bytearray();started=time.monotonic();reason=None
  emit(stage,'start')
  def terminate():
   if p is None:return
   # Closing the consumer first prevents an output-blocked writer from keeping
   # a full pipe alive while the parent waits for termination (also on iSH).
   if p.stdout and not p.stdout.closed:p.stdout.close()
   try:os.killpg(p.pid,signal.SIGTERM)
   except ProcessLookupError:pass
   try:p.wait(timeout=2)
   except subprocess.TimeoutExpired:
    try:os.killpg(p.pid,signal.SIGKILL)
    except ProcessLookupError:pass
    p.wait(timeout=2)
   try:os.killpg(p.pid,signal.SIGKILL)
   except ProcessLookupError:pass
  try:
   p=subprocess.Popen(list(map(str,args)),cwd=cwd,env=env,stdin=subprocess.DEVNULL,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,start_new_session=True)
   checkpoint();os.set_blocking(p.stdout.fileno(),False)
   with selectors.DefaultSelector() as sel:
    sel.register(p.stdout,selectors.EVENT_READ);eof=False
    while not eof or p.poll() is None:
     checkpoint()
     if time.monotonic()-started>timeout:reason='timeout';raise Stop('host_command_timeout')
     for key,_ in sel.select(.1):
      b=os.read(key.fd,8192)
      if not b:eof=True;sel.unregister(p.stdout);continue
      output.extend(b)
      if len(output)>OUTPUT_LIMIT:reason='output_limit';raise Stop('host_command_output_limit')
   p.wait(timeout=2);checkpoint();code=p.returncode
  except (KeyboardInterrupt,Cancelled):reason='cancelled';terminate();raise
  except BaseException:
   reason=reason or 'launch_or_observation_failed';terminate();raise
  finally:
   if p and p.poll() is None:terminate()
   if p and p.stdout:p.stdout.close()
   categories=[]
   if p and p.returncode:
    low=bytes(output).lower()
    categories=[label for label,pattern in [('checksum','checksum'),('download','download'),('permission','permission denied'),('network_timeout','timed out'),('unavailable_component','unavailable'),('missing_file','no such file'),('disk_space','no space left')] if pattern.encode() in low]
   row={'stage':stage,'exit':p.returncode if p else None,'reason':reason,'launches':int(p is not None),'failure_categories':categories};self.events.append(row);emit(stage,'observed',**{k:v for k,v in row.items() if k!='stage'})
  if code and not allow_failure:raise Stop('host_command_failed:'+stage)
  return code,bytes(output).decode('utf-8','replace')

def download(path,destination,expected,limit):
 """HTTPS only fixed official host/path, no redirects, mirrors, credentials or retry."""
 allowed=tuple((path,sha,32*1024*1024) for path,sha in INSTALLERS.values())+((MANIFEST_PATH,MANIFEST_SHA,2*1024*1024),)
 need((path,expected,limit) in allowed,'download_not_pinned')
 checkpoint();conn=http.client.HTTPSConnection('static.rust-lang.org',timeout=30);fd=None;created=False;h=hashlib.sha256();total=0;started=time.monotonic()
 try:
  conn.request('GET',path,headers={'User-Agent':'OpenMinis-pinned-host-tools','Accept-Encoding':'identity'})
  r=conn.getresponse();need(r.status==200,'official_download_status');need(r.getheader('Content-Encoding','identity')=='identity','unexpected_download_encoding')
  length=r.getheader('Content-Length');need(length is None or length.isdigit() and 0<int(length)<=limit,'download_length')
  fd=os.open(destination,os.O_WRONLY|os.O_CREAT|os.O_EXCL|os.O_NOFOLLOW,0o600);created=True
  with os.fdopen(fd,'wb') as out:
   fd=None
   while True:
    checkpoint();need(time.monotonic()-started<=120,'download_timeout');b=r.read(65536)
    if not b:break
    total+=len(b);need(total<=limit,'download_limit');h.update(b);out.write(b)
  need(total>0 and (length is None or total==int(length)),'download_incomplete');need(h.hexdigest()==expected,'download_digest_mismatch');checkpoint()
 except BaseException:
  if fd is not None:os.close(fd)
  if created:
   try:Path(destination).unlink()
   except FileNotFoundError:pass
  raise
 finally:conn.close()
 return {'bytes':total,'sha256':h.hexdigest()}

def absolute_home(value,default):
 p=Path(value or default).expanduser();need(p.is_absolute(),'absolute_Rust_home_required');return p.resolve()
def executable(path):
 p=Path(path)
 return p.is_absolute() and p.is_file() and os.access(p,os.X_OK)
def candidates(original):
 import shutil
 cargo=absolute_home(original.get('CARGO_HOME'),str(Path(original['HOME'])/'.cargo'))
 values=[shutil.which('rustup',path=original.get('PATH',os.defpath)),str(cargo/'bin/rustup'),'/usr/local/opt/rustup/bin/rustup','/usr/local/bin/rustup']
 result=[]
 for value in values:
  if value and executable(value) and str(Path(value).absolute()) not in result:result.append(str(Path(value).absolute()))
 return result

def fields(text):
 result={}
 for line in text.splitlines()[1:]:
  if ': ' not in line:continue
  k,v=line.split(': ',1);need(k not in result,'ambiguous_tool_version');result[k]=v
 return result

def probe(up,cargo,rhome,env,commands,cwd,selection=None):
 """No installs or default changes. A nonmatching existing tool is not reusable."""
 host=host_for(env);toolchain=TOOLCHAINS[host]
 env={**env,'CARGO_HOME':str(cargo),'RUSTUP_HOME':str(rhome),'RUSTUP_TOOLCHAIN':toolchain,'RUSTUP_AUTO_INSTALL':'0'}
 code,text=commands.run('rustup_version',[up,'--version'],env,cwd,allow_failure=True)
 if code or not re.match(r'rustup 1\.29\.0(?:\s|$)',text):return None
 code,text=commands.run('installed_toolchains',[up,'toolchain','list'],env,cwd,allow_failure=True)
 if code:return None
 names=[l.split()[0] for l in text.splitlines() if l.strip()]
 choices=[selection] if selection else [toolchain,'stable-'+host]
 chosen=next((n for n in choices if n in names),None)
 if not chosen:return None
 env['RUSTUP_TOOLCHAIN']=chosen
 paths={}
 for name in ('rustc','cargo','rustdoc'):
  code,text=commands.run('resolve_'+name,[up,'which','--toolchain',chosen,name],env,cwd,allow_failure=True)
  if code or len(text)>4096 or len(text.splitlines())!=1:return None
  p=Path(text.strip())
  if not executable(p):return None
  paths[name]=p.resolve()
 root=paths['rustc'].parent.parent
 if not root.is_relative_to((rhome/'toolchains').resolve()) or any(p.parent!=root/'bin' or p.name!=name for name,p in paths.items()):return None
 # Use the resolved toolchain root and real binaries; directory overrides cannot select B.
 env.update(RUSTUP_TOOLCHAIN=str(root),RUSTC=str(paths['rustc']),CARGO=str(paths['cargo']),RUSTDOC=str(paths['rustdoc']))
 env['PATH']=os.pathsep.join([str(root/'bin'),str(cargo/'bin'),str(Path(up).parent),env.get('PATH',os.defpath)])
 code,rust=commands.run('rustc_identity',[paths['rustc'],'--version','--verbose'],env,cwd,allow_failure=True)
 if code or not rust.startswith('rustc '+RUST+' '):return None
 f=fields(rust)
 if f.get('release')!=RUST or f.get('host')!=host or f.get('commit-hash')!=RUST_COMMIT:return None
 code,car=commands.run('cargo_identity',[paths['cargo'],'--version','--verbose'],env,cwd,allow_failure=True)
 if code or not car.startswith('cargo '+RUST+' '):return None
 f=fields(car)
 if not f.get('commit-hash','').startswith(CARGO_COMMIT_PREFIX) or f.get('host')!=host:return None
 code,sysroot=commands.run('rust_sysroot',[paths['rustc'],'--print','sysroot'],env,cwd,allow_failure=True)
 if code or len(sysroot.splitlines())!=1 or Path(sysroot.strip()).resolve()!=root:return None
 code,text=commands.run('installed_targets',[up,'target','list','--installed','--toolchain',chosen],env,cwd,allow_failure=True)
 if code or not {host,TARGET}<=set(text.splitlines()):return None
 for target in (host,TARGET):
  code,text=commands.run('target_library',[paths['rustc'],'--print','target-libdir','--target',target],env,cwd,allow_failure=True)
  expected=root/'lib/rustlib'/target/'lib'
  if code or len(text.splitlines())!=1 or Path(text.strip()).resolve()!=expected.resolve() or not expected.is_dir():return None
  if not any(p.is_file() for p in expected.glob('libstd-*.rlib')):return None
 checkpoint()
 return {'env':env,'rustup':str(up),'root':root,'paths':paths,'toolchain':chosen,'host':host,'identity':{'rustup':RUSTUP,'rust':RUST,'host':host,'target':TARGET,'rustc_commit':RUST_COMMIT,'files':{n:digest(p) for n,p in paths.items()}}}

def verify_selection(selection,commands,cwd):
 env=selection['env'];root=selection['root'];paths=selection['paths']
 need(env['RUSTC']==str(paths['rustc']) and env['CARGO']==str(paths['cargo']) and env['RUSTUP_TOOLCHAIN']==str(root),'Rust_selection_drift')
 for name,path in paths.items():need(digest(path)==selection['identity']['files'][name],'Rust_binary_changed')
 code,text=commands.run('selected_sysroot',[paths['rustc'],'--print','sysroot'],env,cwd)
 need(code==0 and len(text.splitlines())==1 and Path(text.strip()).resolve()==root,'Rust_sysroot_drift')
 checkpoint()

def prepare_rust(work,original,commands):
 """Owned one-shot state. Existing homes never receive installs or target additions."""
 host=gate(original);toolchain=TOOLCHAINS[host];installer_path,installer_sha=INSTALLERS[host]
 env=clean_env(original);work=Path(work).resolve(strict=True)
 state=work/'host-tools';need(not state.exists(),'host_preparation_already_attempted')
 state.mkdir(mode=0o700);save(state/'intent.json',{'rust':RUST,'rustup':RUSTUP,'host':host,'target':TARGET,'one_attempt':True})
 env.update(MOZBUILD_STATE_PATH=str(state/'mozbuild'))
 cargo=absolute_home(original.get('CARGO_HOME'),str(Path(original['HOME'])/'.cargo'));rhome=absolute_home(original.get('RUSTUP_HOME'),str(Path(original['HOME'])/'.rustup'))
 try:
  checkpoint();selection=None
  for up in candidates(original):
   selection=probe(up,cargo,rhome,env,commands,work)
   if selection:break
  if selection:
   mode='reused_exact_complete'
   # Reuse installed binaries read-only, never the user's Cargo config/credentials.
   private_cargo=state/'cargo';private_cargo.mkdir(mode=0o700)
   private_rustup=state/'rustup';private_rustup.mkdir(mode=0o700)
   selection['env'].update(CARGO_HOME=str(private_cargo),RUSTUP_HOME=str(private_rustup))
   selection['env']['PATH']=os.pathsep.join([str(selection['root']/'bin'),env.get('PATH',os.defpath)])
  else:
   mode='prepared_task_private'
   # Verify immutable release metadata before executing even a verified installer.
   release=state/'channel.toml';download(MANIFEST_PATH,release,MANIFEST_SHA,2*1024*1024)
   installer=state/'rustup-init';download(installer_path,installer,installer_sha,32*1024*1024)
   need(digest(installer)==installer_sha,'installer_changed');installer.chmod(0o700)
   cargo=state/'cargo';rhome=state/'rustup'
   env.update(CARGO_HOME=str(cargo),RUSTUP_HOME=str(rhome),RUSTUP_TOOLCHAIN=toolchain)
   commands.run('install_manager',[installer,'-y','--no-modify-path','--default-toolchain','none','--default-host',host,'--profile','minimal'],env,work,timeout=180)
   up=cargo/'bin/rustup';need(executable(up),'private_rustup_missing')
   # Do not allow update of rustup or a user's default toolchain.
   code,text=commands.run('private_rustup_version',[up,'--version'],env,work)
   need(bool(re.match(r'rustup 1\.29\.0(?:\s|$)',text)),'private_rustup_version_mismatch')
   commands.run('install_toolchain',[up,'toolchain','install',toolchain,'--profile','minimal','--no-self-update','--component','rustfmt','--target',TARGET],env,work,timeout=600)
   selection=probe(str(up),cargo,rhome,env,commands,work,selection=toolchain)
   need(selection is not None,'private_toolchain_verification_failed')
  selection['state']=state;selection['mode']=mode
  verify_selection(selection,commands,work)
  save(state/'ready.json',{'mode':mode,**selection['identity'],'target_libraries_observed':True,'archive_validation':'pinned installer/release manifest plus rustup verification; no full-installed-tree claim'})
  emit('rust_environment','ready',mode=mode,rust=RUST,rustup=RUSTUP,host=host,target=TARGET)
  return selection
 except BaseException:
  try:save(state/'failed.json',{'status':'failed','one_attempt_consumed':True,'no_global_install':True})
  except OSError:pass
  raise

# Run by the *official* `mach python --virtualenv build` command. No separate pip
# implementation: fixed Mach creates its own sites, then these imports fail closed.
PYTHON_CHECK="""import importlib.metadata as m, sys
import zstandard, taskgraph
from packaging.version import Version
assert sys.version_info >= (3,10)
assert m.version('taskcluster-taskgraph') == '24.1.1'
assert Version('0.11.1') <= Version(m.version('zstandard')) <= Version('0.25.0')
print('MINIS_GECKO_PYTHON_READY_V1')
"""

def configure_readback(path,selection,tree,mozconfig):
 need(path.is_file() and not path.is_symlink() and path.stat().st_size<=2*1024*1024,'configure_receipt_missing_or_large')
 value=json.loads(path.read_text());need(isinstance(value,dict),'configure_receipt_type')
 need(Path(value['topsrcdir']).resolve()==tree.resolve(),'configure_source_mismatch')
 need(Path(value['topobjdir']).resolve()==(tree/'obj-minis-gecko').resolve(),'configure_object_mismatch')
 need(Path(value['mozconfig']['path']).resolve()==mozconfig.resolve(),'configure_mozconfig_mismatch')
 sub=value['substs'];need(isinstance(sub,dict),'configure_substitutions_missing')
 for key,name in (('RUSTC','rustc'),('CARGO','cargo')):
  need(isinstance(sub.get(key),str) and Path(sub[key]).resolve()==selection['paths'][name],'configure_Rust_tool_mismatch')
 need(sub.get('RUST_TARGET')==TARGET and sub.get('RUST_HOST_TARGET')==selection['host'],'configure_Rust_target_mismatch')
 need(sub.get('RUSTC_VERSION')==RUST,'configure_Rust_version_mismatch')
 for key in ('CC','CXX','HOST_CC','HOST_CXX','CBINDGEN','NODEJS'):
  need(bool(sub.get(key)),'configure_tool_missing:'+key)
 return {'rust':RUST,'host':selection['host'],'target':TARGET,'configure_selected_same_tools':True,'upstream_configure_required_tools_observed':True}

def configured_build(work,tree,env,run):
 """One prepare/configure/build sequence. No retry or engine-output publication here."""
 global _CANCEL
 checkpoint();gate(env);commands=Commands();previous={};selection=None
 def cancel(signum,frame):
  global _CANCEL
  _CANCEL=signum
  raise Cancelled()
 try:
  for sig in (signal.SIGTERM,signal.SIGINT):previous[sig]=signal.signal(sig,cancel)
  selection=prepare_rust(work,env,commands);selected=selection['env'];state=selection['state'];config=Path(selected['MOZCONFIG']);config_hash=digest(config)
  # Explicit pip site selection, including on MOZ_AUTOMATION hosts. Private state,
  # official requirements and default constraints; not desktop bootstrap.
  selected.update(MACH_BUILD_PYTHON_NATIVE_PACKAGE_SOURCE='pip',PIP_CONFIG_FILE=os.devnull,PIP_INDEX_URL='https://pypi.org/simple',PIP_DISABLE_PIP_VERSION_CHECK='1',PIP_RETRIES='0',PIP_CACHE_DIR=str(state/'pip-cache'),UV_CACHE_DIR=str(state/'uv-cache'),XDG_CACHE_HOME=str(state/'cache'))
  (state/'mozbuild').mkdir(mode=0o700,exist_ok=True)
  # A script file avoids ambiguous forwarding of Python's -c through Mach argparse.
  python_check=state/'check-python.py';python_check.write_text(PYTHON_CHECK)
  checkpoint();run([sys.executable,'mach','--no-interactive','python','--virtualenv','build',python_check],cwd=tree,env=selected);checkpoint()
  need(digest(config)==config_hash,'mozconfig_changed_during_host_prepare');verify_selection(selection,commands,tree)
  # configure genuinely compiles host/target probes and may download bootstrap tools.
  # It belongs to the same explicitly approved FULL CI, never a read-only/local check.
  run([sys.executable,'mach','--no-interactive','configure'],cwd=tree,env=selected);checkpoint()
  need(digest(config)==config_hash,'mozconfig_changed_during_configure')
  observed=state/'configure-environment.json'
  run([sys.executable,'mach','--no-interactive','environment','--format','json','--verbose','--output',observed],cwd=tree,env=selected);checkpoint()
  summary=configure_readback(observed,selection,tree,config);observed.unlink()
  verify_selection(selection,commands,tree);save(state/'configured.json',summary);emit('configure','verified',**summary)
  run([sys.executable,'mach','build'],cwd=tree,env=selected);checkpoint()
  need(digest(config)==config_hash,'mozconfig_changed_during_build');verify_selection(selection,commands,tree)
  save(state/'complete.json',{'status':'engine_build_returned_zero','mode':selection['mode'],**selection['identity']})
 except BaseException:
  if selection:
   try:save(selection['state']/'sequence-failed.json',{'status':'stopped','cancelled':bool(_CANCEL),'build_success':False})
   except OSError:pass
  raise
 finally:
  for sig,handler in previous.items():signal.signal(sig,handler)
  if selection:
   save(selection['state']/'commands.json',{'events':commands.events})
  _CANCEL=0

def mach_run(args,cwd=None,env=None):
 """Preserve actual compiler output; terminate the whole owned group on cancel.
 The existing complete-CI 60 minute limit remains the outer build deadline.
 """
 checkpoint();p=None
 try:
  p=subprocess.Popen(list(map(str,args)),cwd=cwd,env=env,start_new_session=True)
  checkpoint();code=p.wait();checkpoint()
  if code:raise subprocess.CalledProcessError(code,[str(v) for v in args])
 except BaseException:
  if p:
   try:os.killpg(p.pid,signal.SIGTERM)
   except ProcessLookupError:pass
   try:p.wait(timeout=3)
   except subprocess.TimeoutExpired:
    try:os.killpg(p.pid,signal.SIGKILL)
    except ProcessLookupError:pass
    p.wait(timeout=3)
   try:os.killpg(p.pid,signal.SIGKILL)
   except ProcessLookupError:pass
  raise
