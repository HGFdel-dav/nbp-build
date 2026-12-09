"""Public, pinned device SDK and Go toolchain. Does not select an iOS SDKROOT for host processes."""
import hashlib, os, pathlib, plistlib, shutil, stat, subprocess, tarfile, tempfile, urllib.request
P = pathlib.Path
SDK_COMMIT='4a48e5409f8ea6ac422c44d91b86fa0f8ae010ff'
SDK_TREE='9ed26fdef09a5185a8d3fb4ebb35c79c749dac6c'
GO_VERSION='go1.26.1'; GO_SHA='65773dab2f8cc4cd23d93ba6d0a805de150ca0b78378879292be0b903b8cdd08'

def git_object(kind,data):
    return hashlib.sha1(kind+b' '+str(len(data)).encode()+b'\0'+data).digest()

def hashfile(path,git=False):
    h=hashlib.sha1() if git else hashlib.sha256()
    if git: h.update(b'blob '+str(path.stat().st_size).encode()+b'\0')
    with path.open('rb') as f:
        for chunk in iter(lambda: f.read(1024*1024), b''): h.update(chunk)
    return h.digest()

def sdk_tree(path):
    parts=[]
    for p in path.iterdir():
        n=os.fsencode(p.name); m=p.lstat().st_mode
        if stat.S_ISLNK(m): mode=b'120000'; oid=git_object(b'blob',os.fsencode(os.readlink(p))); key=n
        elif stat.S_ISDIR(m): mode=b'40000'; oid=sdk_tree(p); key=n+b'/'
        elif stat.S_ISREG(m): mode=b'100755' if m&0o100 else b'100644'; oid=hashfile(p,True); key=n
        else: raise ValueError('unexpected SDK entry')
        parts.append((key,mode+b' '+n+b'\0'+oid))
    return git_object(b'tree',b''.join(data for _,data in sorted(parts)))

def device_sdk(cache,work,env):
    sdk=cache/'sdk155'/SDK_TREE/'iPhoneOS15.5.sdk'; sdk.parent.mkdir(parents=True,exist_ok=True)
    def valid(p):return p.is_dir() and not p.is_symlink() and sdk_tree(p).hex()==SDK_TREE
    if valid(sdk):print('SDK cache HIT (fixed Git tree)',flush=True)
    else:
        print('SDK cache MISS; fetching only the fixed SDK',flush=True)
        def cmd(*a):subprocess.run(list(a),check=True,env=env)
        clone=work/'sdk-source'; cmd('git','init','-q',str(clone)); g=('git','-C',str(clone));cmd(*g,'remote','add','origin','https://github.com/xybp888/iOS-SDKs.git');cmd(*g,'sparse-checkout','init','--cone');cmd(*g,'sparse-checkout','set','iPhoneOS15.5.sdk');cmd(*g,'fetch','-q','--no-tags','--depth=1','--filter=blob:none','origin',SDK_COMMIT);cmd(*g,'checkout','-q','--detach',SDK_COMMIT)
        source=clone/'iPhoneOS15.5.sdk';
        if not valid(source):raise ValueError('pinned SDK checkout tree mismatch')
        if sdk.is_symlink():raise ValueError('unexpected SDK cache symlink')
        if sdk.exists():shutil.rmtree(sdk)
        shutil.move(str(source),str(sdk))
    with (sdk/'SDKSettings.plist').open('rb') as f:
        if plistlib.load(f).get('Version')!='15.5':raise ValueError('invalid SDK version')
    return sdk

def go_bin(cache,work,env):
    def version(exe):return subprocess.check_output([str(exe),'version'],env={**env,'GOTOOLCHAIN':'local'},text=True).strip()
    host=shutil.which('go',path=env.get('PATH')); want='go version '+GO_VERSION+' darwin/amd64'
    if host and version(host)==want:return str(P(host).parent)
    cache=(cache/'go-archive');cache.mkdir(parents=True,exist_ok=True); archive=cache/(GO_VERSION+'-darwin-amd64.tar.gz')
    if not archive.is_file() or archive.is_symlink() or hashfile(archive).hex()!=GO_SHA:
        print('Fetching pinned Go toolchain, verifying SHA256',flush=True)
        with tempfile.NamedTemporaryFile(dir=cache,delete=False) as out:
            tmp=P(out.name)
            with urllib.request.urlopen('https://go.dev/dl/'+GO_VERSION+'.darwin-amd64.tar.gz',timeout=65) as r:shutil.copyfileobj(r,out,1024*1024)
        if hashfile(tmp).hex()!=GO_SHA:tmp.unlink();raise ValueError('Go archive hash mismatch')
        os.replace(tmp,archive)
    # Authenticated upstream tar only; no secrets/cache state copied into the install.
    subprocess.run(['/usr/bin/tar','-xzf',str(archive),'-C',str(work)],check=True,env=env)
    exe=work/'go/bin/go'
    if version(exe)!=want:raise ValueError('wrong Go installation')
    return str(exe.parent)

NATIVE_FORMULAE=('meson','ninja','pkg-config','nasm','llvm','lld','libarchive','ccache')
def brew_identity(env,installed_only=False):
    import json
    info=json.loads(subprocess.check_output(['brew','info','--json=v2','--formula',*NATIVE_FORMULAE],env=env))['formulae'];rows=[]
    if len(info)!=len(NATIVE_FORMULAE):raise ValueError('incomplete native tool metadata')
    for rec in info:
        if not rec.get('versions',{}).get('stable'):raise ValueError('missing Homebrew version')
        installed=[x['version'] for x in rec.get('installed',[]) if x.get('version')];target=rec['versions']['stable']+(('_'+str(rec['revision'])) if rec.get('revision') else '')
        if installed_only and not installed:raise ValueError('native tool was not installed')
        rows.append([rec['name'],rec.get('linked_keg') or (installed[-1] if installed else target),rec.get('version_scheme',0)])
    inputs=[sorted(rows),SDK_TREE,GO_SHA,*(hashfile(P('scripts')/name).hex() for name in ('cm406_driver.py','cm406_tools.py','cm406_xcrun.sh','cm406_deps.py'))]
    return hashlib.sha256(json.dumps(inputs,sort_keys=True).encode()).hexdigest()
