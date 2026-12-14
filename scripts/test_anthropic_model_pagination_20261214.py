#!/usr/bin/env python3
"""Anthropic/Magpie pagination: offline specification and exact source contracts.
--require-native compiles real ModelPagination.swift; missing Swift is nonzero
NOTRUN. No networking, credential reads, application build or device actions.
"""
from pathlib import Path
import argparse, hashlib, json, shutil, subprocess, sys, tempfile, unittest
from urllib.parse import urljoin, urlsplit, urlunsplit, parse_qsl, urlencode
ROOT=Path(__file__).resolve().parents[1]
BASE='93e7c6200f93e4b0685221ea7b0218eff19aab13'
API_PATH='src/ios/Providers/Anthropic/AnthropicModelsAPI.swift'
API=ROOT/API_PATH
HELPER=ROOT/'src/ios/Providers/ModelPagination.swift'
FIXTURE=ROOT/'scripts/fixtures/anthropic_model_pagination_20261214.swift'
API_BASE_SHA='de02da4f7c038c6834fcaf13263dd13a2bd9ffe7703d7a50e55c715648ca181c'
API_SHA='9631bcffea44ad78cfc0ce4720a09bf0d64a7be2733b03f258751c7c6b9fc5a2'
HELPER_SHA='3aea7c152613f84854406fecc2524b36f58b87209f29777c3b65766270dda279'
START='http://127.0.0.1:3425/v1/models?limit=512'
IDS=[f'magpie/model-{i}' for i in range(32)]+['penguin-go/gemini-omni-1.2-flash']
def sha(b):return hashlib.sha256(b).hexdigest()
def reviewed_anthropic_base(root=ROOT):
    """Exact reviewed candidate only; never accepts arbitrary current changes."""
    assert sha((Path(root)/API_PATH).read_bytes())==API_SHA, 'unreviewed Anthropic change'
    old=subprocess.check_output(['git','show',BASE+':'+API_PATH],cwd=root)
    assert sha(old)==API_BASE_SHA
    return old

def page(payload,rows=None,url=START):
    """Independent Python contract, not execution of Swift."""
    rows=IDS if rows is None else rows
    flag=next((payload[k] for k in ('has_more','hasMore') if type(payload.get(k)) is bool),None)
    if flag is False:return rows,None,False
    def token(v):return v.strip() or None if isinstance(v,str) else None
    cursor=next((v for k in ('next_cursor','next_page_token','next') if (v:=token(payload.get(k))) is not None),None)
    if cursor is None and flag is True:cursor=token(payload.get('last_id'))
    if cursor is None:return rows,None,flag is True
    a=urlsplit(urljoin(url,cursor));b=urlsplit(url)
    if urlunsplit(a)!=url and a.query:
        safe=(a.scheme,a.hostname,a.port,a.path)==(b.scheme,b.hostname,b.port,b.path) and not (a.username or a.password or a.fragment)
        return rows,urlunsplit(a) if safe else None,True
    pairs=parse_qsl(b.query,keep_blank_values=True)
    for i,(k,_) in enumerate(pairs):
        if k in ('after_id','before_id','page','offset','page_token','cursor'):
            pairs[i]=(k,cursor);break
    else:pairs.append(('after_id',cursor))
    return rows,urlunsplit(b._replace(query=urlencode(pairs))),True

def collect(fetch):
    u=START;seen=set();out=[]
    for _ in range(100):
        seen.add(u);rows,nxt,more=fetch(u)
        if more:
            if not rows:raise ValueError('empty continuation')
            if nxt is None:raise ValueError('missing cursor')
            if nxt in seen:raise ValueError('loop')
            out.extend(rows);u=nxt
        else:return out+rows
    raise ValueError('page cap')

class Offline(unittest.TestCase):
    def test_terminal_all_flags_and_cursors(self):
        for flag in ('has_more','hasMore'):
            for key in ('last_id','next_cursor','next_page_token','next'):
                self.assertEqual(page({flag:False,key:IDS[-1]}),(IDS,None,False))
    def test_absent_flag_tail_is_not_next(self):
        for payload in ({},{'has_more':None},{'hasMore':None}):
            self.assertFalse(page(dict(payload,last_id=IDS[-1]))[2])
    def test_false_alias_precedence(self):
        self.assertFalse(page({'has_more':False,'hasMore':True,'last_id':'tail'})[2])
    def test_true_slash_id_preserves_query(self):
        for flag in ('has_more','hasMore'):
            _,nxt,more=page({flag:True,'last_id':IDS[-1]})
            self.assertTrue(more);self.assertEqual(urlsplit(nxt).path,'/v1/models')
            self.assertEqual(dict(parse_qsl(urlsplit(nxt).query)),{'limit':'512','after_id':IDS[-1]})
    def test_cursor_alias_replacement(self):
        for key in ('after_id','before_id','page','offset','page_token','cursor'):
            _,nxt,_=page({'next':'new'},url=START+'&'+key+'=old')
            self.assertEqual(dict(parse_qsl(urlsplit(nxt).query)),{'limit':'512',key:'new'})
    def test_explicit_next_fields_and_urls(self):
        for key in ('next_cursor','next_page_token','next'):
            for value in ('actual','?cursor=x',START+'&cursor=x'):
                self.assertTrue(page({key:value})[2])
    def test_cross_origin_path_or_identity_fails(self):
        for bad in ('https://evil.invalid/v1/models?x=y','http://127.0.0.1:9999/v1/models?x=y',
                    'http://127.0.0.1:3425/other?x=y','http://user@127.0.0.1:3425/v1/models?x=y',
                    START+'&x=y#frag'):
            _,nxt,more=page({'next':bad});self.assertTrue(more);self.assertIsNone(nxt)
    def test_true_missing_cursor_fails(self):
        for value in (None,'','  '):
            with self.assertRaisesRegex(ValueError,'missing cursor'):
                collect(lambda u:page({'has_more':True,'last_id':value},url=u))
    def test_terminal_single_request_and_two_page_complete(self):
        calls=[]
        def fetch(u):
            calls.append(u);return page({'has_more':len(calls)==1,'last_id':IDS[-1]},url=u)
        self.assertEqual(collect(fetch),IDS+IDS);self.assertEqual(len(calls),2)
        calls.clear()
        def terminal(u):calls.append(u);return page({'has_more':False,'last_id':IDS[-1]},url=u)
        self.assertEqual(collect(terminal),IDS);self.assertEqual(len(calls),1)
    def test_loop_empty_and_cap_still_fail(self):
        with self.assertRaisesRegex(ValueError,'loop'):collect(lambda u:page({'next':'same'},url=u))
        with self.assertRaisesRegex(ValueError,'empty'):collect(lambda u:page({'next':'more'},[],u))
        calls=[]
        def fetch(u):calls.append(u);return page({'next':str(len(calls))},url=u)
        with self.assertRaisesRegex(ValueError,'page cap'):collect(fetch)
        self.assertEqual(len(calls),100)
    def test_failed_second_page_does_not_return_partial(self):
        calls=[]
        def fetch(u):
            calls.append(u)
            if len(calls)==2:raise RuntimeError('page two failed')
            return page({'next':'two'},url=u)
        with self.assertRaisesRegex(RuntimeError,'page two failed'):collect(fetch)
    def test_exact_candidate_and_legacy_projection(self):
        self.assertEqual(sha(HELPER.read_bytes()),HELPER_SHA)
        old=reviewed_anthropic_base();self.assertIn(b'hasMore || next != nil',old)
        now=API.read_text();self.assertNotIn('hasMore || next != nil',now)
        self.assertIn('pagingEnabled: true, cursorParameter: "after_id")',now)
    def test_complete_cache_cancel_and_auth_preserved(self):
        now=API.read_text()
        self.assertLess(now.index('let models = try await performFetch(request)'),now.index('ModelsCache.save(models'))
        self.assertIn('try Task.checkCancellation()\n                ModelsCache.save',now)
        self.assertIn('if Task.isCancelled || error is CancellationError',now)
        self.assertIn('NSURLErrorCancelled',now)
        self.assertIn('return ModelsDevAPI.enrichModels(raw)',now)
        old=reviewed_anthropic_base().decode()
        self.assertEqual(now[:now.index('    /// Try `{base}')],old[:old.index('    /// Try `{base}')])
        self.assertEqual(now[now.index('// MARK: - Models Cache'):],old[old.index('// MARK: - Models Cache'):])

def native():
    compiler=shutil.which('swiftc')
    if not compiler:return {'status':'NOTRUN','reason':'swiftc unavailable','exit':77}
    results=[]
    with tempfile.TemporaryDirectory(prefix='anthropic-pagination-') as d:
        for version in ('5','6'):
            exe=Path(d)/('test'+version)
            p=subprocess.run([compiler,'-swift-version',version,'-parse-as-library',str(HELPER),str(FIXTURE),'-o',str(exe)],capture_output=True,text=True,timeout=180)
            print(p.stdout,end='');print(p.stderr,end='',file=sys.stderr)
            if p.returncode:return {'status':'FAIL_COMPILE','version':version,'exit':p.returncode}
            p=subprocess.run([str(exe)],capture_output=True,text=True,timeout=120)
            print(p.stdout,end='');print(p.stderr,end='',file=sys.stderr);results.append({'version':version,'exit':p.returncode})
            if p.returncode:return {'status':'FAIL_RUN','results':results,'exit':p.returncode}
    return {'status':'PASS_PRODUCTION_HELPER_ONLY','results':results,'exit':0}
if __name__=='__main__':
    p=argparse.ArgumentParser();p.add_argument('--require-native',action='store_true');p.add_argument('--offline',action='store_true');p.add_argument('--result',type=Path);a=p.parse_args()
    result=unittest.TextTestRunner(verbosity=2).run(unittest.defaultTestLoader.loadTestsFromTestCase(Offline))
    n=native() if a.require_native else {'status':'NOTRUN_OFFLINE_MODE','exit':77}
    code=1 if not result.wasSuccessful() else n['exit'] if a.require_native else 0
    data={'scope':'OFFLINE_SPEC_AND_EXACT_SOURCE','tests':result.testsRun,'passed':result.wasSuccessful(),'native':n,'exit':code,'source_sha256':{API_PATH:sha(API.read_bytes()),str(HELPER.relative_to(ROOT)):sha(HELPER.read_bytes())}}
    if a.result:a.result.parent.mkdir(parents=True,exist_ok=True);a.result.write_text(json.dumps(data,indent=2)+'\n')
    print('ANTHROPIC_PAGINATION', 'OFFLINE_PASS' if result.wasSuccessful() else 'FAIL','native='+n['status']);sys.exit(code)
