"""Reusable last *packaged* source for batched commits. Missing/stale marker => full checks, never HEAD~1."""
import hashlib,json,os,re,subprocess,sys
from pathlib import Path

def git(*args):return subprocess.check_output(['git',*args],stderr=subprocess.DEVNULL).decode().strip()
def context():
    # A changed plan or actual toolchain invalidates prior test coverage.
    xcode=subprocess.check_output(['/usr/bin/xcodebuild','-version']);return hashlib.sha256(xcode+git('ls-tree','HEAD','scripts/cm406_test_base.py','scripts/cm406_driver.py','scripts/ci_select_tests.py','.github/workflows/openminis-app.yml','codemagic.yaml').encode()).hexdigest()
def match(marker,ctx,ancestor):
    sha=marker.get('source') if isinstance(marker,dict) else None
    return sha if isinstance(sha,str) and re.fullmatch(r'[a-f0-9]{40}',sha) and marker.get('schema')==1 and marker.get('context')==ctx and marker.get('verified') is True and ancestor(sha) else None

def read(path):
    try:
        return match(json.loads(path.read_text()),context(),lambda sha:subprocess.run(['git','merge-base','--is-ancestor',sha,'HEAD'],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL).returncode==0)
    except (ValueError,OSError,subprocess.SubprocessError):return None

def save(path):
    v=json.loads(Path('ipa-verification.json').read_text());h=git('rev-parse','HEAD')
    if v.get('commit')!=h or v.get('CRC')!='PASS' or v.get('codesign_deep_strict')!='PASS' or v.get('entitlements_exact_source') is not True or not v.get('images') or not v.get('tampered_codepages_rejected'):raise ValueError('no verified package receipt for HEAD')
    path.parent.mkdir(parents=True,exist_ok=True);tmp=path.with_suffix('.new');tmp.write_text(json.dumps(dict(schema=1,source=h,context=context(),verified=True))+'\n');os.replace(tmp,path)

if __name__=='__main__':
    mode=sys.argv[1];p=Path(sys.argv[2]);
    if mode=='save':save(p)
    elif mode=='github-env':
        b=None if os.getenv('ASKED_TEST_MODE')=='full' else read(p)
        with Path(os.environ['GITHUB_ENV']).open('a') as o:o.write('VERIFIED_TEST_MODE='+('smart' if b else 'full')+'\nVERIFIED_DIFF_BASE='+(b or '')+'\n')
    else:raise SystemExit('invalid operation')
