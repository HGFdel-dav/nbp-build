#!/usr/bin/env python3
"""Private cloud coordinator. One public build, then private publication of those bytes.
No local iOS build, phone IPC, hidden retries, tag mutation or public private-key use.
All external actions are dependency-injected for portable offline regression tests.
"""
from pathlib import Path
import argparse,datetime as dt,hashlib,json,os,re,sys,time
import app_release as p

PUBLIC='HGFdel-dav/nbp-build';PUBLIC_ID=1485508175
PRIVATE='Niubiprass/OpenMinis';PRIVATE_ID='1392495730'
REF='refs/heads/ios15-160652-four-features'
WORKFLOW='.github/workflows/openminis-cloud-release.yml'
BUILD_WORKFLOW=449112496;BUILD_PATH='.github/workflows/openminis-app.yml'
BUILD_ENVIRONMENT=29756761379

def positive(v):return type(v) is int and 0<v<2**53

def validate_context(env):
    p.need(env.get('GITHUB_ACTIONS')=='true' and env.get('GITHUB_REPOSITORY')==PRIVATE and env.get('GITHUB_REPOSITORY_ID')==PRIVATE_ID,'private cloud repository required')
    p.need(env.get('GITHUB_REF')==REF and env.get('GITHUB_EVENT_NAME')=='workflow_dispatch','fixed private cloud dispatch required')
    p.need(env.get('GITHUB_WORKFLOW_REF')==PRIVATE+'/'+WORKFLOW+'@'+REF,'fixed private controller workflow required')
    p.need(re.fullmatch('[a-f0-9]{40}',env.get('GITHUB_SHA','')) is not None,'exact source SHA required')
    for key in ('GITHUB_RUN_ID','GITHUB_RUN_ATTEMPT'):
        p.need(re.fullmatch('[1-9][0-9]*',env.get(key,'')) is not None,'private run identity required')
    return env['GITHUB_SHA']

def request_id(env):
    validate_context(env)
    raw='\n'.join(env[k] for k in ('GITHUB_REPOSITORY','GITHUB_RUN_ID','GITHUB_RUN_ATTEMPT','GITHUB_SHA'))
    return hashlib.sha256(raw.encode()).hexdigest()[:32]

def store(path,value,exclusive=False):
    path=Path(path);path.parent.mkdir(parents=True,exist_ok=True)
    p.need(not path.is_symlink(),'state symlink refused')
    with path.open('x' if exclusive else 'w') as f:json.dump(value,f,sort_keys=True,indent=2);f.write('\n')

def check_run(run,head,ident=None,attempt=None):
    p.need(run.get('head_sha')==head and run.get('head_branch')=='main' and run.get('event')=='workflow_dispatch' and run.get('workflow_id')==BUILD_WORKFLOW and run.get('path')==BUILD_PATH,'unrelated cloud build')
    for k in ('repository','head_repository'):
        p.need(run.get(k,{}).get('id')==PUBLIC_ID,'wrong source repository')
    p.need(positive(run.get('id')) and positive(run.get('run_attempt')),'invalid source run identity')
    if ident is not None:p.need(run['id']==ident,'source run changed')
    if attempt is not None:p.need(run['run_attempt']==attempt,'source attempt changed; no implicit rerun')
    return run

def source_ref(api,head):
    m=api.json('');p.need(m.get('id')==PUBLIC_ID and m.get('full_name')==PUBLIC and m.get('private') is False,'fixed public build repository required')
    p.need(api.json('git/ref/heads/main').get('object',{}).get('sha')==head,'public build branch changed')
    w=api.json('actions/workflows/'+str(BUILD_WORKFLOW));p.need(w.get('id')==BUILD_WORKFLOW and w.get('path')==BUILD_PATH and w.get('state')=='active','build workflow changed')

def exact_runs(api,head):
    x=api.json('actions/workflows/'+str(BUILD_WORKFLOW)+'/runs?head_sha='+head+'&per_page=100')
    rows=x.get('workflow_runs',[]);p.need(x.get('total_count')==len(rows) and len(rows)<=100,'run listing incomplete')
    return [check_run(r,head) for r in rows]

def start(api,env,output,*,test_mode='full',existing_id=0,existing_attempt=1,clock=time.monotonic,wait=time.sleep):
    head=validate_context(env);p.need(test_mode in ('smart','full'),'unsupported test mode')
    from cloud_release_candidate import source_gate
    source_gate(env)
    source_ref(api,head);out=Path(output);out.mkdir(parents=True,exist_ok=True)
    if existing_id:
        p.need(positive(existing_id) and positive(existing_attempt),'resume identity missing')
        run=check_run(api.json('actions/runs/'+str(existing_id)),head,existing_id,existing_attempt)
        p.need(run['status']=='completed' and run['conclusion']=='success','resume requires a successful build; never rerun failed compilation')
        receipt={'head':head,'run_id':existing_id,'attempt':existing_attempt,'mode':'resume-existing-no-build','private_run_id':env['GITHUB_RUN_ID'],'request_id':None}
        store(out/'run.json',receipt,True);return receipt
    p.need(existing_attempt==1,'new build can only start at attempt1')
    prior=exact_runs(api,head)
    p.need(not prior,'source already has build runs: explicitly resume a successful run instead of rebuilding')
    ident=request_id(env)
    store(out/'DISPATCH.intent.json',{'head':head,'request_id':ident,'test_mode':test_mode,'private_run_id':env['GITHUB_RUN_ID'],'dispatches_allowed':1},True)
    # If this call loses its response, do not dispatch again. The durable request ID
    # remains in the private workflow evidence; operator can inspect/resume exact run.
    api.dispatch(test_mode,ident)
    store(out/'DISPATCH.receipt.json',{'head':head,'request_id':ident,'accepted':True},True)
    deadline=clock()+120
    while True:
        rows=exact_runs(api,head)
        exact=[r for r in rows if r.get('display_title')=='OpenMinis build '+ident]
        p.need(len(exact)<=1,'duplicate cloud build correlation')
        if exact:
            run=exact[0];p.need(run['run_attempt']==1,'new cloud build unexpectedly rerun')
            receipt={'head':head,'run_id':run['id'],'attempt':1,'mode':'new-single-build','private_run_id':env['GITHUB_RUN_ID'],'request_id':ident}
            store(out/'run.json',receipt,True);return receipt
        p.need(not rows,'another source build appeared; refusing to choose or dispatch again')
        p.need(clock()<deadline,'dispatch accepted but run not visible; inspect exact request, do not retry build')
        wait(5)

def approve(api,run,env,output):
    head=validate_context(env);rid=run['id'];check_run(run,head,rid,run['run_attempt'])
    rows=api.json('actions/runs/'+str(rid)+'/pending_deployments')
    if not rows:return False
    p.need(isinstance(rows,list) and len(rows)==1,'unexpected protected environment set')
    item=rows[0]
    p.need(item.get('environment',{}).get('id')==BUILD_ENVIRONMENT and item['environment'].get('name')=='private-build' and item.get('current_user_can_approve') is True,'normal protected-environment approval unavailable')
    jobs=api.json('actions/runs/'+str(rid)+'/attempts/'+str(run['run_attempt'])+'/jobs?per_page=100')
    p.need(jobs.get('total_count')==len(jobs.get('jobs',[]))==2,'unexpected build job set at approval')
    indexed={j['name']:j for j in jobs['jobs']}
    p.need(set(indexed)=={'preflight-linux','build'} and indexed['preflight-linux']['conclusion']=='success' and indexed['build']['status']=='waiting','build approval out of order')
    p.need(all(j['run_id']==rid and j['head_sha']==head for j in indexed.values()),'approval jobs differ from source')
    f=Path(output)/'APPROVAL.intent.json'
    if f.exists():return False
    store(f,{'run_id':rid,'attempt':run['run_attempt'],'head':head,'environment_id':BUILD_ENVIRONMENT},True)
    api.approve_pending(rid,BUILD_ENVIRONMENT)
    store(Path(output)/'APPROVAL.receipt.json',{'run_id':rid,'environment_id':BUILD_ENVIRONMENT,'approved':True},True)
    return True

def await_build(api,env,receipt,output,*,clock=time.monotonic,wait=time.sleep,max_seconds=21000):
    head=validate_context(env);p.need(receipt.get('head')==head,'build receipt source mismatch')
    rid=receipt['run_id'];attempt=receipt['attempt'];p.need(positive(rid) and positive(attempt),'invalid source receipt')
    deadline=clock()+max_seconds
    while True:
        source_ref(api,head)
        run=check_run(api.json('actions/runs/'+str(rid)),head,rid,attempt)
        store(Path(output)/'last-run.json',{k:run.get(k) for k in ('id','head_sha','run_attempt','status','conclusion')})
        if run['status']=='completed':
            p.need(run['conclusion']=='success','cloud build failed/cancelled; no publication and no automatic rerun')
            return run
        p.need(run['status'] in ('queued','in_progress','waiting','pending','requested'),'unknown source build state')
        if run['status']=='waiting':approve(api,run,env,output)
        p.need(clock()<deadline,'cloud wait budget reached; resume this exact run, do not rebuild')
        wait(30)

def publish_existing(source_api,host,env,receipt,output,key_path):
    import shutil
    validate_context(env)
    from cloud_release_candidate import recover_candidate
    output=Path(output);work=output/'candidate';work.mkdir(mode=0o700,exist_ok=False,parents=True)
    try:
        request=recover_candidate(source_api,host,work,env,receipt['run_id'],receipt['attempt'],key_path)
        p.need(isinstance(request,dict),'verified cloud handoff required')
        request=dict(request,source_api=source_api,host=host)
        result=p.publish(host,None,None,output/'publication',existing_request=request)
        p.need(result['phase']=='PUBLISHED_PRIVATE_FEED_VERIFIED','publication is not complete until online verification')
        store(output/'COMPLETE.json',{'state':'CLOUD_RELEASE_COMPLETE','head':env['GITHUB_SHA'],'source_run':receipt['run_id'],'attempt':receipt['attempt'],'build':result['build'],'phase':result['phase'],'ipa_sha256':result['ipa_sha256'],'ipa_bytes':result['ipa_bytes'],'phone_transfer':False,'installed':False},True)
        return result
    finally:
        # Decrypted bytes never become build artifacts; persistent release transaction
        # remains outside this disposable staging directory for exact-source resume.
        shutil.rmtree(work,ignore_errors=True)

def private_key_file(env,runner_temp):
    import tempfile
    value=env.get('ORIGIN_IPA_RECIPIENT_KEY','')
    p.need(bool(value) and len(value.encode())<65536,'private receiver key environment unavailable')
    path=None
    try:
        fd,name=tempfile.mkstemp(prefix='openminis-receiver-',suffix='.pem',dir=runner_temp)
        path=Path(name)
        with os.fdopen(fd,'w') as f:f.write(value if value.endswith('\n') else value+'\n')
        path.chmod(0o600)
        return path
    except BaseException:
        if path is not None:path.unlink(missing_ok=True)
        raise

def main(argv=None):
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action',choices=['start','wait','release'])
    parser.add_argument('--output',required=True,type=Path)
    args=parser.parse_args(argv)
    try:
        env=dict(os.environ);validate_context(env)
        from cloud_release_host import SourceAPI,PrivateHost
        from cloud_release_candidate import source_gate
        c=source_gate(env);source=SourceAPI();host=PrivateHost(env['GITHUB_SHA'],c['build'])
        host.require_private()
        if args.action=='start':
            value=env.get('CLOUD_SOURCE_RUN_ID','').strip()
            old=0 if not value else int(value)
            attempt=int(env.get('CLOUD_SOURCE_ATTEMPT','1'))
            r=start(source,env,args.output,test_mode=env.get('CLOUD_TEST_MODE','full'),existing_id=old,existing_attempt=attempt)
            if env.get('GITHUB_OUTPUT'):
                with Path(env['GITHUB_OUTPUT']).open('a') as f:f.write('source_run='+str(r['run_id'])+'\nsource_attempt='+str(r['attempt'])+'\n')
        else:
            r=json.loads((args.output/'run.json').read_text())
            if args.action=='wait':await_build(source,env,r,args.output)
            else:
                run=check_run(source.json('actions/runs/'+str(r['run_id'])),env['GITHUB_SHA'],r['run_id'],r['attempt'])
                p.need(run['status']=='completed' and run['conclusion']=='success','verified successful source run required')
                key=None
                try:
                    key=private_key_file(env,env['RUNNER_TEMP'])
                    # Key content is intentionally absent from the request and subprocess environment.
                    env.pop('ORIGIN_IPA_RECIPIENT_KEY',None)
                    os.environ.pop('ORIGIN_IPA_RECIPIENT_KEY',None)
                    publish_existing(source,host,env,r,args.output,key)
                finally:
                    if key is not None:key.unlink(missing_ok=True)
        print('CLOUD_RELEASE_STAGE_OK '+args.action+'; no installation')
        return 0
    except BaseException as e:
        if isinstance(e,(KeyboardInterrupt,SystemExit)):
            if isinstance(e,SystemExit):raise
        # No URL, HTTP body, token, stderr or raw exception may escape.
        print('CLOUD_RELEASE_STOPPED '+type(e).__name__+'; inspect sanitized evidence; no automatic rebuild',file=sys.stderr)
        return 1

if __name__=='__main__':raise SystemExit(main())
