#!/usr/bin/env python3
"""Offline fixed-host tests; synthetic env tokens, no network/real credentials."""
from pathlib import Path
import copy,datetime as dt,hashlib,io,json,os,socket,tempfile,unittest
from unittest.mock import patch
import urllib.error,urllib.parse
import cloud_release_host as h
import app_release_transaction as tx
import base64

HEAD='a'*40
TOKENS={'GH_TOKEN':'synthetic-private-token','CLOUD_BUILD_TOKEN':'synthetic-build-token'}

def asset(name,raw,ident=1):return {'id':ident,'name':name,'size':len(raw),'digest':'sha256:'+hashlib.sha256(raw).hexdigest(),'state':'uploaded'}

class Response(io.BytesIO):
    def __init__(self,raw=b'',status=200,headers=None):super().__init__(raw);self.status=status;self.headers=headers or {}

class Opener:
    def __init__(self,responses):self.responses=list(responses);self.requests=[]
    def open(self,req,timeout=0):
        self.requests.append(req)
        if not self.responses:raise AssertionError('unexpected request')
        r=self.responses.pop(0)
        if isinstance(r,BaseException):raise r
        return r

def redirect(kind='release',expired=False):
    prefix='https://release-assets.githubusercontent.com/github-production-release-asset/1392495730/file'
    if kind=='artifact':prefix='https://productionresultssa12.blob.core.windows.net/actions-results/fixture/file'
    q={'sig':'synthetic','spr':'https','sp':'r','se':'2000-01-01T00:00:00Z' if expired else '2099-01-01T00:00:00Z'}
    return prefix+'?'+urllib.parse.urlencode(q)

class MemoryReleaseHost(h.PrivateHost):
    """Real adapter/require_private/rename; only the HTTP/storage boundary is fake."""
    def __init__(self,missing_latest=False):
        super().__init__(HEAD,435)
        self.events=[];self.body={};self.assets=[]
        self.old={'build':434,'version':'1.16','notes':'old','ipa':'old.ipa','size':7,'sha256':hashlib.sha256(b'old IPA').hexdigest()}
        self.original=b'new synthetic original IPA'
        self.new={'build':435,'version':'1.16','notes':'fixture','ipa':self.ipa_name,'size':len(self.original),'sha256':hashlib.sha256(self.original).hexdigest()}
        self.metadata_value={'name':'old release','body':'old notes','prerelease':True}
        self.tag_value={'sha':h.TAG_SHA,'type':'commit'}
        self.add('old.ipa',b'old IPA',10)
        self.add('latest-build434.json' if missing_latest else 'latest.json',tx.raw_manifest(self.old),11)
        self.add(self.ipa_name,self.original,12)
        self.add('latest-build435.ready.json',tx.raw_manifest(self.new),13)
        record={'schema':1,'repository':h.PRIVATE,'channel':h.CHANNEL,'release_id':h.RELEASE_ID,
                'tag_object':self.tag_value,'commit':HEAD,'manifest':self.new,
                'old_asset_id':11,'old_manifest_b64':base64.b64encode(tx.raw_manifest(self.old)).decode(),
                'old_metadata':dict(self.metadata_value),'new_ipa_id':12,'ready_asset_id':13,'ready_name':'latest-build435.ready.json'}
        self.add('update-build435.transaction.json',json.dumps(record).encode(),14)
    def add(self,name,data,ident):self.assets.append(asset(name,data,ident));self.body[ident]=data
    def api(self,path,method='GET',body=None):
        if method=='PATCH':
            self.events.append((method,path,copy.deepcopy(body)))
            if path==f'releases/{h.RELEASE_ID}':self.metadata_value=dict(body);return dict(body)
            match=__import__('re').fullmatch(r'releases/assets/([1-9][0-9]*)',path)
            if match:
                row=next(a for a in self.assets if a['id']==int(match[1]));row.update(body);return copy.deepcopy(row)
            raise AssertionError('unexpected fake mutation')
        if method!='GET':raise AssertionError('unexpected fake mutation')
        if path=='':return {'id':h.PRIVATE_ID,'full_name':h.PRIVATE,'private':True,'owner':{'login':'Niubiprass'},'permissions':{'push':True}}
        if path=='git/ref/heads/'+h.BRANCH:return {'object':{'type':'commit','sha':HEAD}}
        if path=='git/ref/tags/'+h.CHANNEL:return {'object':copy.deepcopy(self.tag_value)}
        if path=='releases/tags/'+h.CHANNEL:return dict(self.metadata_value,id=h.RELEASE_ID,tag_name=h.CHANNEL,draft=False,assets=copy.deepcopy(self.assets))
        if path==f'releases/{h.RELEASE_ID}/assets?per_page=100&page=1':return copy.deepcopy(self.assets)
        raise AssertionError('unexpected fake GET '+path)
    def asset_stream(self,a):return Response(self.body[a['id']])
    def anonymous_404(self,url):return None
    def upload(self,path):raise AssertionError('existing durable transaction must not upload or compile again')

class HostTests(unittest.TestCase):
    def setUp(self):
        self.tmp=tempfile.TemporaryDirectory();self.root=Path(self.tmp.name)
        self.env=patch.dict(os.environ,TOKENS,clear=True);self.env.start();self.addCleanup(self.env.stop);self.addCleanup(self.tmp.cleanup)
        self.net=patch.object(socket,'socket',side_effect=AssertionError('live network forbidden'));self.net.start();self.addCleanup(self.net.stop)
    def source(self,responses):
        a=h.SourceAPI();a.opener=Opener(responses);return a
    def private(self,responses=()):
        a=h.PrivateHost(HEAD,435);a.opener=Opener(responses);return a
    def memory(self,missing_latest=False):
        (self.root/'scripts').mkdir(exist_ok=True)
        (self.root/'scripts/app-release.json').write_text(json.dumps({'build':435,'version':'1.16','notes':'fixture'}))
        pinned=patch.object(h.p,'ROOT',self.root);pinned.start();self.addCleanup(pinned.stop)
        return MemoryReleaseHost(missing_latest)
    def test_constructors_only_allow_fixed_token_names(self):
        with self.assertRaises(ValueError):h.SourceAPI('GH_TOKEN')
        with self.assertRaises(ValueError):h.PrivateHost(HEAD,435,'CLOUD_BUILD_TOKEN')
        for build in [434,True,'435',-1]:
            with self.subTest(build=build),self.assertRaises(ValueError):h.PrivateHost(HEAD,build)
    def test_source_dispatch_exact_inputs_and_no_secret_in_body(self):
        a=self.source([Response(status=204)]);a.dispatch('full','b'*32)
        req=a.opener.requests[0]
        self.assertEqual(req.method,'POST');self.assertEqual(json.loads(req.data),{'ref':'main','inputs':{'test_mode':'full','release_request':'b'*32}})
        self.assertEqual(req.get_header('Authorization'),'Bearer '+TOKENS['CLOUD_BUILD_TOKEN'])
        self.assertNotIn(TOKENS['GH_TOKEN'],str(req.data))
    def test_invalid_dispatch_and_environment_fail_before_request(self):
        a=self.source([])
        for mode,ident in [('other','b'*32),('full','bad')]:
            with self.assertRaises(ValueError):a.dispatch(mode,ident)
        for rid,eid in [(0,h.ENVIRONMENT_ID),(1,1),(True,h.ENVIRONMENT_ID)]:
            with self.assertRaises(ValueError):a.approve_pending(rid,eid)
        self.assertEqual(a.opener.requests,[])
    def test_approval_fixed_endpoint_and_body(self):
        a=self.source([Response(b'[]')]);a.approve_pending(91)
        req=a.opener.requests[0]
        self.assertTrue(req.full_url.endswith('/actions/runs/91/pending_deployments'))
        self.assertEqual(json.loads(req.data)['environment_ids'],[h.ENVIRONMENT_ID])
        self.assertEqual(json.loads(req.data)['state'],'approved')
    def test_source_requests_cannot_cross_repositories_or_non_https(self):
        a=self.source([])
        for url in ['http://api.github.com/repos/'+h.PUBLIC,'https://api.github.com/repos/'+h.PRIVATE,'https://uploads.github.com/repos/'+h.PUBLIC+'/releases/1/assets','https://evil.invalid/repos/'+h.PUBLIC]:
            with self.subTest(url=url),self.assertRaises(ValueError):a._open(url)
        self.assertEqual(a.opener.requests,[])
    def test_safe_api_path_rejects_injection(self):
        for path in ['/bad','../bad','a/../bad','a//b','a?x=y&x=z','a?x=','a#frag','https://evil.invalid/a','a%2fb']:
            with self.subTest(path=path),self.assertRaises(ValueError):h._path(path)
        self.assertEqual(h._path(''), '');self.assertEqual(h._path('actions/runs?head_sha='+'a'*40+'&per_page=100'),'actions/runs?head_sha='+'a'*40+'&per_page=100')
    def test_redirect_drops_both_tokens_and_cookies(self):
        data=b'cloud bytes';a=self.source([Response(status=302,headers={'Location':redirect('artifact')}),Response(data)])
        with a._stream('actions/artifacts/81/zip','artifact') as r:self.assertEqual(r.read(),data)
        first,second=a.opener.requests
        self.assertEqual(first.get_header('Authorization'),'Bearer '+TOKENS['CLOUD_BUILD_TOKEN'])
        self.assertIsNone(second.get_header('Authorization'));self.assertIsNone(second.get_header('Cookie'))
    def test_release_redirect_only_trusted_unexpired_https(self):
        good=redirect();self.assertEqual(h._cdn(good,'release'),good)
        for url in [redirect(expired=True),good.replace('https:','http:'),good.replace('release-assets.githubusercontent.com','evil.invalid'),good+'&sig=second',good.replace('spr=https','spr=http'),good.replace('/file?','/../file?'),good+'#fragment',good.replace('sp=r','sp=rw')]:
            with self.subTest(url=url),self.assertRaises(ValueError):h._cdn(url,'release')
    def test_bad_redirect_never_gets_second_request(self):
        a=self.source([Response(status=302,headers={'Location':'https://evil.invalid/file'})])
        with self.assertRaises(ValueError):a._stream('actions/artifacts/81/zip','artifact')
        self.assertEqual(len(a.opener.requests),1)
    def test_download_stream_digest_size_and_absent_destination(self):
        data=b'x'*100;meta={'role':'delivery','id':81,'name':'OpenMinis-private-'+HEAD,'size':len(data),'sha256':hashlib.sha256(data).hexdigest()};target=self.root/'a.zip'
        a=self.source([Response(data)]);self.assertEqual(a.download_artifact(meta,target),target);self.assertEqual(target.read_bytes(),data)
        with self.assertRaises(ValueError):a.download_artifact(meta,target)
    def test_failed_download_leaves_no_partial_and_never_retries(self):
        meta={'role':'evidence','id':82,'name':'Minis-v64r-build-evidence','size':5,'sha256':'a'*64};target=self.root/'a.zip'
        a=self.source([Response(b'12345')])
        with self.assertRaises(ValueError):a.download_artifact(meta,target)
        self.assertFalse(target.exists());self.assertEqual(list(self.root.iterdir()),[]);self.assertEqual(len(a.opener.requests),1)
    def test_stream_requires_all_bytes_and_exact_digest(self):
        for raw in [b'x',b'xxxxx',b'xxxxxx']:
            with self.subTest(raw=raw),self.assertRaises(ValueError):h._verify_stream(Response(raw),5,'a'*64)
        h._verify_stream(Response(b'hello'),5,hashlib.sha256(b'hello').hexdigest())
    def test_private_get_uses_installation_token_without_user_api(self):
        a=self.private([Response(b'{"id":1}')]);self.assertEqual(a.api('')['id'],1)
        self.assertEqual(a.opener.requests[0].get_header('Authorization'),'Bearer '+TOKENS['GH_TOKEN'])
        self.assertTrue(a.opener.requests[0].full_url.endswith('/repos/'+h.PRIVATE))
    def test_private_mutation_types_and_targets_refused(self):
        a=self.private([])
        for path,method,body in [('releases/1','PATCH',{}),('git/ref/tags/beta-latest','PATCH',{'sha':HEAD}),('releases/455434806','DELETE',None),('releases/assets/7','PATCH',{'name':'new.ipa'}),('releases/assets/7','POST',{'name':'latest.json'}),('releases/455434806','PATCH',{'name':'bad'})]:
            with self.subTest(path=path,method=method),self.assertRaises(ValueError):a.api(path,method,body)
        self.assertEqual(a.opener.requests,[])
    def test_require_private_fixed_identity_installation_token_not_user_pat(self):
        a=self.private();rows=[asset('old.ipa',b'old')]
        def api(path,method='GET',body=None):
            self.assertEqual(method,'GET')
            if path=='':return {'id':h.PRIVATE_ID,'full_name':h.PRIVATE,'private':True,'owner':{'login':'Niubiprass'},'permissions':{'push':True}}
            if path=='git/ref/heads/'+h.BRANCH:return {'object':{'sha':HEAD,'type':'commit'}}
            self.fail(path)
        a.api=api;a.tag=lambda:{'sha':h.TAG_SHA,'type':'commit'};a.release=lambda:{'assets':copy.deepcopy(rows)};a.anonymous_404=lambda url:None
        a.require_private();self.assertEqual(len(a.retained),1)
        rows[0]['size']=99
        with self.assertRaises(ValueError):a.require_private()
    def test_private_repo_wrong_identity_or_public_fails(self):
        good={'id':h.PRIVATE_ID,'full_name':h.PRIVATE,'private':True,'owner':{'login':'Niubiprass'},'permissions':{'push':True}}
        for changes in [{'id':1},{'private':False},{'full_name':h.PUBLIC},{'permissions':{'push':False}},{'owner':{'login':'other'}}]:
            a=self.private();a.api=lambda *args,**kw:dict(good,**changes)
            with self.subTest(changes=changes),self.assertRaises(ValueError):a.require_private()
    def test_release_complete_paginated_asset_inventory(self):
        a=self.private();one=asset('one',b'one')
        def api(path,*args,**kw):
            if path=='releases/tags/'+h.CHANNEL:return {'id':h.RELEASE_ID,'tag_name':h.CHANNEL,'draft':False,'assets':[]}
            if path==f'releases/{h.RELEASE_ID}/assets?per_page=100&page=1':return [one]
            self.fail(path)
        a.api=api;self.assertEqual(a.release()['assets'],[one])
    def test_fixed_tag_anchor_never_moves(self):
        a=self.private();a.api=lambda *a:{'object':{'sha':'b'*40,'type':'commit'}}
        with self.assertRaises(ValueError):a.tag()
    def test_upload_rejects_other_build_key_or_any_unknown_file(self):
        a=self.private()
        for name in ['Minis-1.16-build434-iOS15.5.ipa','recipient-key.pem','latest.json','other.transaction.json']:
            path=self.root/name;path.write_bytes(b'test')
            with self.subTest(name=name),self.assertRaises(ValueError):a.upload(path)
        self.assertEqual(a.opener.requests,[])
    def test_only_exact_transaction_index_activation_and_rollback_renames_allowed(self):
        a=self.memory();rel=a.release()
        old=h.p.named(rel,'latest.json');ready=h.p.named(rel,'latest-build435.ready.json')
        self.assertEqual(a.rename(old,'latest-build434.json')['name'],'latest-build434.json')
        self.assertEqual(a.rename(ready,'latest.json')['name'],'latest.json')
        for row,new in [(h.p.named(a.release(),'old.ipa'),'latest.json'),
                        (h.p.named(a.release(),'update-build435.transaction.json'),'latest.json'),
                        (old,'other.json'),(old,'latest-build433.json')]:
            with self.subTest(row=row['name'],new=new),self.assertRaises(ValueError):a.rename(row,new)
    def test_online_ipa_full_stream_sha_not_only_head(self):
        data=b'cloud original IPA';m={'build':435,'version':'1.16','notes':'fixture','ipa':'Minis-1.16-build435-iOS15.5.ipa','size':len(data),'sha256':hashlib.sha256(data).hexdigest()};a=self.private();a.require_private=lambda:None;a.anonymous_404=lambda url:None;a.release=lambda:{'assets':[asset(m['ipa'],data)]};a.asset_stream=lambda asset:Response(data)
        a.public_ipa(m);a.asset_stream=lambda asset:Response(data[:-1])
        with self.assertRaises(ValueError):a.public_ipa(m)
    def test_anonymous_visibility_uses_fixed_canonical_pages_no_token(self):
        a=self.private([Response(status=404)]);a.anonymous_404('https://github.com/'+h.PRIVATE)
        self.assertIsNone(a.opener.requests[0].get_header('Authorization'))
        with self.assertRaises(ValueError):a.anonymous_404('https://evil.invalid')
    def test_json_limits_and_transport_errors_sanitized(self):
        a=self.source([RuntimeError('synthetic secret URL should not escape')])
        with self.assertRaises(RuntimeError) as e:a.json('')
        self.assertNotIn('secret URL',str(e.exception))
        with self.assertRaises(ValueError):h._bounded(Response(b'x'*10),4)

    def test_upload_original_ipa_streams_header_via_stdin_no_secret_argv(self):
        from types import SimpleNamespace
        a=self.private();a.require_private=lambda:None;a.release=lambda:{'assets':[]}
        path=self.root/a.ipa_name;path.write_bytes(b'original synthetic IPA')
        def curl(command,**kw):
            self.assertEqual(command[0],'curl');self.assertIn('@-',command)
            self.assertNotIn(TOKENS['GH_TOKEN'],' '.join(command));self.assertNotIn(TOKENS['GH_TOKEN'],str(kw.get('env',{})))
            self.assertEqual(kw['input'],('Authorization: Bearer '+TOKENS['GH_TOKEN']+'\n').encode())
            Path(command[command.index('-o')+1]).write_text(json.dumps(asset(path.name,path.read_bytes())))
            return SimpleNamespace(returncode=0,stdout=b'',stderr=b'')
        with patch.object(h.subprocess,'run',side_effect=curl) as call:a.upload(path)
        call.assert_called_once();self.assertEqual(list(self.root.iterdir()),[path])
    def test_upload_failure_does_not_retry_or_remove_original(self):
        from types import SimpleNamespace
        a=self.private();a.require_private=lambda:None;a.release=lambda:{'assets':[]}
        path=self.root/a.ipa_name;path.write_bytes(b'original synthetic IPA')
        with patch.object(h.subprocess,'run',return_value=SimpleNamespace(returncode=22,stdout=b'',stderr=b'private failure')) as call:
            with self.assertRaises(ValueError):a.upload(path)
        call.assert_called_once();self.assertEqual(path.read_bytes(),b'original synthetic IPA');self.assertEqual(list(self.root.iterdir()),[path])
    def test_ready_json_upload_bound_and_digest(self):
        a=self.private();a.require_private=lambda:None;a.release=lambda:{'assets':[]}
        path=self.root/'latest-build435.ready.json';path.write_bytes(b'{"build":435}')
        a.opener=Opener([Response(json.dumps(asset(path.name,path.read_bytes())).encode(),status=201)])
        a.upload(path);req=a.opener.requests[0]
        self.assertEqual(req.method,'POST');self.assertEqual(req.data,path.read_bytes());self.assertIn('/releases/'+str(h.RELEASE_ID)+'/assets?',req.full_url)
    def test_preserved_ready_asset_can_activate_during_exact_transaction_resume(self):
        a=self.memory();a.require_private()
        current=h.p.named(a.release(),'latest.json');ready=h.p.named(a.release(),'latest-build435.ready.json')
        a.rename(current,'latest-build434.json');a.rename(ready,'latest.json');a.require_private()
        row=next(x for x in a.assets if x['id']==ready['id']);row['name']='elsewhere.json'
        with self.assertRaises(ValueError):a.require_private()
    def test_atomic_download_wont_overwrite_destination_created_midstream(self):
        raw=b'artifact';a=self.source([Response(raw)]);target=self.root/'a.zip'
        meta={'role':'delivery','id':81,'name':'OpenMinis-private-'+HEAD,'size':len(raw),'sha256':hashlib.sha256(raw).hexdigest()}
        real=h.os.link
        def raced(src,dst):
            target.write_bytes(b'preserve concurrent file');return real(src,dst)
        with patch.object(h.os,'link',side_effect=raced):
            with self.assertRaises(FileExistsError):a.download_artifact(meta,target)
        self.assertEqual(target.read_bytes(),b'preserve concurrent file');self.assertEqual(list(self.root.iterdir()),[target])

    def test_missing_latest_durable_transaction_resumes_in_one_invocation(self):
        a=self.memory(missing_latest=True);before={x['id']:(x['size'],x['digest']) for x in a.assets}
        self.assertIsNone(h.p.named(a.release(),'latest.json',required=False))
        a.require_private()  # snapshot begins with OLD BACKUP + own READY, no latest
        result=tx.publish(a,self.root/'missing-do-not-build.ipa',a.new,self.root/'publication',HEAD)
        self.assertEqual(result['phase'],'PUBLISHED_PRIVATE_FEED_VERIFIED')
        self.assertEqual(json.loads(a.public_manifest()),a.new)
        self.assertEqual(h.p.named(a.release(),'latest.json')['id'],13)
        self.assertEqual(h.p.named(a.release(),'latest-build434.json')['id'],11)
        self.assertEqual(before,{x['id']:(x['size'],x['digest']) for x in a.assets})
        after=len(a.events)
        result=tx.publish(a,self.root/'still-missing.ipa',a.new,self.root/'publication',HEAD)
        self.assertEqual(result['mode'],'verify_only_already_online');self.assertEqual(after,len(a.events))
    def test_stale_pre_recovery_asset_object_uses_current_name_by_id(self):
        a=self.memory(missing_latest=True);old=h.p.named(a.release(),'latest-build434.json')
        a.require_private();a.rename(old,'latest.json')
        # Same stale object still says backup although ID now names live latest.
        self.assertEqual(old['name'],'latest-build434.json')
        self.assertEqual(a.rename(old,'latest-build434.json')['name'],'latest-build434.json')
    def test_unrelated_backup_cannot_be_promoted_even_with_valid_own_transaction(self):
        a=self.memory(missing_latest=True);a.add('latest-build433.json',b'not-owned-index',99)
        before=copy.deepcopy(a.assets)
        with self.assertRaises(ValueError):a.rename(h.p.named(a.release(),'latest-build433.json'),'latest.json')
        self.assertEqual(before,a.assets);self.assertEqual(a.events,[])
    def test_missing_latest_resume_requires_source_bound_valid_transaction(self):
        a=self.memory(missing_latest=True)
        t=json.loads(a.body[14]);t['commit']='b'*40;a.body[14]=json.dumps(t).encode();row=next(x for x in a.assets if x['id']==14);row.update(asset(row['name'],a.body[14],14))
        with self.assertRaises(ValueError):a.require_private()
        self.assertEqual(a.events,[])
    def test_old_name_only_rename_mutation_is_rejected_by_missing_latest_fixture(self):
        a=self.memory(missing_latest=True);original=a.rename
        def old_gate(row,name):
            # Exact earlier defect: use stale caller object instead of current ID.
            old=row['name'];versioned=lambda x:__import__('re').fullmatch(r'latest-build[1-9][0-9]*(?:\.previous-[1-9][0-9]*)?\.json',x) is not None
            allowed=(old=='latest.json' and (versioned(name) or name=='latest-build435.ready.json')) or (name=='latest.json' and (versioned(old) or old=='latest-build435.ready.json'))
            h.p.need(allowed,'old stale-name-only gate rejected recovery')
            return original(row,name)
        a.rename=old_gate
        with self.assertRaises(ValueError):tx.publish(a,self.root/'never-build.ipa',a.new,self.root/'publication',HEAD)
        self.assertEqual(json.loads(a.public_manifest()),a.old)

if __name__=='__main__':unittest.main(verbosity=2)
