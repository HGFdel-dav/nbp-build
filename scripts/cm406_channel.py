"""One explicitly approved Codemagic 406 -> existing PRIVATE beta-latest transaction.
Only the terminal command exports the authorized token to the private GitHub host.
No new release, link, tag, draft, feed name, device API or automatic retry.
"""
from pathlib import Path
import hashlib,json,os,re,shutil,subprocess,sys,tempfile
import app_release as p
import cm406_private_delivery as d
ACTION='publish-codemagic-406'; PREFIX='publish-406-beta-latest:'
APP='6b0faa86a1a1b821450ddae2';BASE='49316365fec419a97f019e8c7429b79be9a8544b'
RID=455434806;TAG='ce7a2298de2cd999bdf8ad44c73dc8a67b908f58';OLD_ID=811215535;OLD_HASH='f34f172488ba13108cfc6bb8ac3863a2425f627b0dbd2796c2221eae23a43bbd'

def gate(root,e):
    sha=d.context(root,e,False)
    p.need(e.get(d.APPROVAL)==PREFIX+sha and e.get('CM_PROJECT_ID')==APP and re.fullmatch('[0-9a-f]{24}',e.get('CM_BUILD_ID','')),'missing commit-specific approval or wrong Codemagic project')
    p.need(e.get('CM_TRIGGER_SOURCE')=='api' and e.get('CM_BRANCH')==d.BRANCH,'not an approved manual request')
    for k,v in d.APP_ENV.items():p.need(e.get(k)==v,'not 406 validation build')
    # Shallow clones may have no parent object. Read the actual commit header, not HEAD^.
    h=subprocess.check_output(['git','cat-file','-p',sha],cwd=root,env={'PATH':os.defpath,'GIT_NO_LAZY_FETCH':'1','GIT_ALLOW_PROTOCOL':''}).split(b'\n\n',1)[0];p.need([l for l in h.splitlines() if l.startswith(b'parent ')]==[b'parent '+BASE.encode()],'not the approved 406 publisher revision')
    return sha

def incumbent(host,sha):
    host.require_private();ref=host.api('git/ref/heads/'+d.BRANCH)
    p.need(ref['ref']==p.BRANCH and ref['object']['type']=='commit' and ref['object']['sha']==sha,'channel source changed')
    r,a,raw,old=p.live(host);p.need(r['id']==RID and r['tag_name']=='beta-latest' and not r['draft'] and not r.get('immutable') and host.tag()['sha']==TAG,'wrong release or tag')
    p.need(old['build']==395 and a['id']==OLD_ID and hashlib.sha256(raw).hexdigest()==OLD_HASH,'current update changed since approval')
    p.need(p.named(r,'update-build406.transaction.json',required=False) is None,'406 was already staged; inspect before retry')

def candidate():
    root=p.ROOT;sha=gate(root,os.environ);cfg=p.config(root/'scripts/app-release.json');ipa=root/d.IPA
    # Existing private delivery audit binds source and actual ZIP entries, slices, hashes, entitlements and SDK.
    with d.regular(ipa) as stream:d.assets(root,stream,sha)
    manifest=p.verify_ipa(ipa,json.loads(d.small(root/d.RECEIPT,d.JSON_LIMIT)),root/d.SUMS,cfg,sha)
    incumbent(p.GitHub(),sha);return ipa,manifest,sha

def cli(args):
    p.need(args in (['check'],['publish']),'unexpected operation');root=p.ROOT;sha=gate(root,os.environ)
    p.need(shutil.which('gh') and os.environ.get(d.SECRET),'GitHub publisher unavailable');os.environ['GH_TOKEN']=os.environ.pop(d.SECRET);os.environ['GH_PROMPT_DISABLED']='1';os.environ['GH_HOST']='github.com'
    # The ephemeral CLI config must never use a user/runner gh login or repository alias.
    with tempfile.TemporaryDirectory(prefix='minis406-private-gh-') as conf:
        os.environ['GH_CONFIG_DIR']=conf
        host=p.GitHub()
        if args==['check']:
            incumbent(host,sha);print('PRIVATE_CHANNEL_PREFLIGHT_OK build=395');return 0
        result=p.publish(host,None,None,root/'release-evidence',existing_request={'action':ACTION});p.need(result.get('phase')=='PUBLISHED_PRIVATE_FEED_VERIFIED' and result.get('build')==406 and result.get('commit')==sha,'private feed verification incomplete')
        print('PUBLISHED_PRIVATE_FEED_VERIFIED 406 '+sha,flush=True);return 0

if __name__=='__main__':
    try:sys.exit(cli(sys.argv[1:]))
    except Exception as e:
        print('Private 406 update stopped:',str(e) if type(e) in (ValueError,d.Stop,RuntimeError) else type(e).__name__,file=sys.stderr);sys.exit(1)
