"""Real offline Git/filesystem fixtures. Cache layout is not dependency authenticity."""
from pathlib import Path
import contextlib,io,json,os,shutil,subprocess,sys,tempfile,unittest
import test_gecko_build_inputs_20261205 as baseline
import verify_gecko_build_inputs_20261205 as v
RULES=(Path(__file__).resolve().parents[1]/'.gitignore').read_bytes()
CHECKER=Path(v.__file__).read_bytes()
class CacheInputs(unittest.TestCase):
 def git(self,*args,data=None):
  r=subprocess.run(['git',*args],cwd=self.root,env=v.SAFE,input=data,capture_output=True)
  self.assertEqual(r.returncode,0,'offline fixture Git failed: '+r.stderr.decode('utf-8','replace').replace(str(self.root),'<fixture>'))
  return r.stdout
 install=baseline.ExactInputs.install
 advance=baseline.ExactInputs.advance
 verify=baseline.ExactInputs.verify
 def setUp(self):
  baseline.ExactInputs.setUp(self)
  self.install({'plain.txt':('100644',b'original'),'run.sh':('100755',b'#!/bin/sh\nexit 0\n'),'.gitignore':('100644',RULES),'scripts/checker.py':('100644',CHECKER)})
 def add_file(self,name,data=b'fixture'):
  p=self.root/name;p.parent.mkdir(parents=True,exist_ok=True);p.write_bytes(data);return p
 def cache(self):
  for part in ('checkouts/example/Sources/A.swift','repositories/example/HEAD','artifacts/example/payload','workspace-state.json'):
   self.add_file('SPMCache/'+part)
 def rebind(self):
  tracked=self.git('ls-files','-z').split(b'\0');rows={}
  for raw in tracked:
   if not raw:continue
   name=raw.decode()
   if name==v.MANIFEST:continue
   p=self.root/name;rows[name]={'mode':'100755' if p.stat().st_mode&0o111 else '100644','kind':'blob','git_blob':self.git('hash-object','-w','--stdin',data=p.read_bytes()).decode().strip()}
  self.manifest['files']=rows;(self.root/v.MANIFEST).write_text(json.dumps(self.manifest));self.git('add','-u');self.tree=self.git('write-tree').decode().strip();self.advance(v.PARENT)
 def capture_refusal(self,reason):
  err=io.StringIO()
  with contextlib.redirect_stderr(err),self.assertRaisesRegex(ValueError,reason):self.verify()
  return err.getvalue()
 def cli(self):
  return subprocess.run([sys.executable,'-B',str(self.root/'scripts/checker.py')],env={**v.SAFE,'CM_COMMIT':self.head,'PYTHONMALLOC':'malloc','PYTHONDONTWRITEBYTECODE':'1'},capture_output=True,text=True)
 def external(self):
  t=tempfile.TemporaryDirectory(prefix='cache-external-');self.addCleanup(t.cleanup);return Path(t.name)
 def test_cold_cache_does_not_create_directory(self):
  self.assertEqual(self.verify(),4);self.assertFalse((self.root/'SPMCache').exists())
 def test_empty_cache_allowed(self):
  (self.root/'SPMCache').mkdir();self.assertEqual(self.verify(),4)
 def test_restored_declared_layout_passes_not_dependency_audit(self):
  self.cache();out=io.StringIO()
  with contextlib.redirect_stdout(out):self.assertEqual(v.verify(self.root,self.head),4)
  self.assertIn('dependency bytes not verified',out.getvalue())
 def test_original_rule_gap_reproduced_then_fixed(self):
  self.cache();old=RULES.replace(b'/SPMCache/\n',b'');self.assertNotEqual(old,RULES)
  (self.root/'.gitignore').write_bytes(old);self.rebind()
  raw=self.git('ls-files','--others','--exclude-standard','-z')
  self.assertIn(b'SPMCache/workspace-state.json\0',raw)
  self.capture_refusal('unreviewed untracked')
  (self.root/'.gitignore').write_bytes(RULES);self.rebind();self.assertEqual(self.verify(),4)
 def test_cache_plus_unknown_outside_rejected(self):
  self.cache();self.add_file('extra.swift');self.capture_refusal('unreviewed untracked')
 def test_cache_lookalike_sibling_rejected(self):
  self.cache();self.add_file('SPMCache-evil.swift');self.capture_refusal('unreviewed untracked')
 def test_nested_cache_not_exempted(self):
  self.add_file('src/SPMCache/extra.swift');self.capture_refusal('unreviewed untracked')
 def test_cache_unknown_top_level_refused_with_safe_path(self):
  self.cache();self.add_file('SPMCache/unknown.swift');s=self.capture_refusal('unapproved SPM')
  self.assertIn('SPMCache/<withheld>.swift',s);self.assertNotIn('unknown.swift',s)
 def test_root_regular_file_refused(self):
  self.add_file('SPMCache');self.capture_refusal('cache root type')
 def test_root_symlink_refused(self):
  (self.root/'SPMCache').symlink_to(self.external(),target_is_directory=True);self.capture_refusal('cache root type')
 def test_dangling_root_symlink_refused(self):
  (self.root/'SPMCache').symlink_to(self.external()/'missing');self.capture_refusal('cache root type')
 def test_root_fifo_refused(self):
  os.mkfifo(self.root/'SPMCache');self.capture_refusal('cache root type')
 def test_approved_top_directory_symlink_refused(self):
  for name in v.CACHE_DIRS:
   with self.subTest(name=name):
    (self.root/'SPMCache').mkdir(exist_ok=True);p=self.root/'SPMCache'/name;p.symlink_to(self.external(),target_is_directory=True)
    self.capture_refusal('cache entry type');p.unlink()
 def test_approved_top_directory_wrong_type_refused(self):
  for name in v.CACHE_DIRS:
   with self.subTest(name=name):
    p=self.add_file('SPMCache/'+name);self.capture_refusal('cache entry type');p.unlink()
 def test_state_directory_symlink_fifo_refused(self):
  for kind in ('dir','link','fifo'):
   with self.subTest(kind=kind):
    (self.root/'SPMCache').mkdir(exist_ok=True);p=self.root/'SPMCache/workspace-state.json'
    if kind=='dir':p.mkdir()
    elif kind=='link':p.symlink_to(self.external()/'missing')
    else:os.mkfifo(p)
    self.capture_refusal('cache entry type')
    if kind=='dir':p.rmdir()
    else:p.unlink()
 def test_checkout_repository_aliases_refused(self):
  for category in ('checkouts','repositories'):
   for dangling in (False,True):
    with self.subTest(category=category,dangling=dangling):
     d=self.root/'SPMCache'/category;d.mkdir(parents=True,exist_ok=True);target=self.external();p=d/'example';p.symlink_to(target/'absent' if dangling else target,target_is_directory=True)
     self.capture_refusal('checkout or repository root');p.unlink()
 def test_tracked_cache_even_in_manifest_refused(self):
  self.add_file('SPMCache/checkouts/example/A.swift');self.git('add','-f','SPMCache');self.rebind();self.capture_refusal('must not be tracked')
 def test_tracked_exact_cache_path_refused(self):
  self.add_file('SPMCache');self.git('add','-f','SPMCache');self.rebind();self.capture_refusal('must not be tracked')
 def test_indexed_cache_refused_in_direct_boundary_check(self):
  self.add_file('SPMCache/checkouts/example/A.swift');self.git('add','-f','SPMCache')
  with self.assertRaisesRegex(ValueError,'must not be tracked'):v.check_spm_cache(self.root,self.manifest['files'])
 def test_tracked_sibling_is_not_cache_exception(self):
  self.add_file('SPMCache-other');self.git('add','SPMCache-other');self.rebind();self.assertEqual(self.verify(),5)
 def test_changes_to_rules_or_checker_not_exempted(self):
  self.cache()
  for name in ('.gitignore','scripts/checker.py'):
   with self.subTest(name=name):
    p=self.root/name;old=p.read_bytes();p.write_bytes(old+b'\n# changed\n');self.capture_refusal('dirty tracked');p.write_bytes(old)
 def test_checkout_interior_not_claimed_fully_reviewed(self):
  self.cache();self.add_file('SPMCache/checkouts/example/Sources/Added.swift');self.assertEqual(self.verify(),4)
 def test_cli_success_and_refusal_are_real_exit_codes(self):
  self.cache();r=self.cli();self.assertEqual(r.returncode,0,r.stderr);self.assertIn('dependency bytes not verified',r.stdout)
  self.add_file('src/extra.swift');r=self.cli();self.assertEqual(r.returncode,1);self.assertIn('BUILD_INPUT_DIAGNOSTIC',r.stderr);self.assertIn('unreviewed untracked',r.stderr);self.assertNotIn('extra.swift',r.stderr);self.assertNotIn('Traceback',r.stderr)
 def test_cli_cache_type_reason_safe(self):
  (self.root/'SPMCache').symlink_to(self.external()/'fake-secret-password');r=self.cli()
  self.assertEqual(r.returncode,1);self.assertIn('cache root type',r.stderr);self.assertNotIn('fake-secret-password',r.stderr);self.assertNotIn(str(self.root),r.stderr)
 def test_cli_unknown_name_and_contents_never_echoed(self):
  self.add_file('ordinary-random-value-do-not-print.swift',b'fake-body-should-not-appear')
  r=self.cli();self.assertEqual(r.returncode,1);self.assertNotIn('ordinary-random-value-do-not-print',r.stderr);self.assertNotIn('fake-body-should-not-appear',r.stderr)
 def test_cli_control_and_non_utf8_names_still_refused(self):
  for raw in (b'line\nfeed.swift',b'invalid-\xff.swift',b'password=fake-only.swift'):
   with self.subTest(raw=repr(raw)):
    p=os.fsencode(self.root)+b'/'+raw
    try:fd=os.open(p,os.O_WRONLY|os.O_CREAT|os.O_EXCL,0o600)
    except OSError as error:
     import errno
     if raw==b'invalid-\xff.swift' and error.errno==errno.EILSEQ:self.skipTest('host filesystem rejects non-UTF8 names; raw-byte formatter separately tested')
     raise
    os.close(fd)
    r=self.cli();self.assertEqual(r.returncode,1);self.assertIn('withheld',r.stderr);self.assertNotIn('fake-only',r.stderr);self.assertNotIn('line\nfeed',r.stderr);os.unlink(p)
 def test_many_paths_not_silently_accepted(self):
  for i in range(40):self.add_file('extra-%d.swift'%i)
  r=self.cli();self.assertEqual(r.returncode,1);line=next(x for x in r.stderr.splitlines() if x.startswith('BUILD_INPUT_DIAGNOSTIC '))
  report=json.loads(line.split(' ',1)[1]);self.assertEqual(report['total_paths'],40);self.assertEqual(report['shown'],16);self.assertEqual(report['omitted_paths'],24)
 def test_generic_parse_errors_do_not_dump_paths_or_contents(self):
  (self.root/v.MANIFEST).write_text('{"fake-secret-do-not-echo":')
  r=self.cli();self.assertEqual(r.returncode,1);self.assertNotIn(str(self.root),r.stderr);self.assertNotIn('fake-secret-do-not-echo',r.stderr);self.assertNotIn('Traceback',r.stderr);self.assertIn('checkout mismatch',r.stderr)
 def test_wrong_manifest_top_types_safe_cli_rejection(self):
  for value in (None,1,True,'text',[],[{}],{'fake-secret-do-not-echo':1}):
   with self.subTest(type=type(value).__name__):
    (self.root/v.MANIFEST).write_text(json.dumps(value));r=self.cli()
    self.assertEqual(r.returncode,1);self.assertNotIn('Traceback',r.stderr);self.assertNotIn(str(self.root),r.stderr);self.assertNotIn('fake-secret-do-not-echo',r.stderr)
 def test_cancel_propagates_without_cache_creation_or_success(self):
  from unittest import mock
  out=io.StringIO()
  with mock.patch.object(v,'git',side_effect=KeyboardInterrupt),contextlib.redirect_stdout(out),self.assertRaises(KeyboardInterrupt):v.verify(self.root,self.head)
  self.assertFalse((self.root/'SPMCache').exists());self.assertNotIn('INPUTS_OK',out.getvalue())
 def test_ignored_old_engine_still_refused(self):
  self.cache();p=self.root/'.gitignore';p.write_bytes(RULES+b'\n/deps/GeckoBrowser/Engine/\n');self.rebind();self.add_file('deps/GeckoBrowser/Engine/dist/XUL')
  self.assertEqual(self.git('ls-files','--others','--exclude-standard','-z'),b'');self.capture_refusal('preexisting Gecko')

class SafeDiagnostics(unittest.TestCase):
 def test_os_and_git_errors_suppressed_in_executed_cli_mock(self):
  import runpy
  from unittest import mock
  for error in (OSError('fake-secret-file-error'),subprocess.CalledProcessError(128,['fake-secret-command'],stderr=b'fake-secret-stderr')):
   with self.subTest(type=type(error).__name__):
    out=io.StringIO()
    with mock.patch('subprocess.check_output',side_effect=error),mock.patch.dict(os.environ,{'CM_COMMIT':'a'*40}),contextlib.redirect_stderr(out),self.assertRaises(SystemExit) as stop:
     runpy.run_path(v.__file__,run_name='__main__')
    self.assertEqual(stop.exception.code,1);self.assertIn('checkout mismatch',out.getvalue());self.assertNotIn('fake-secret',out.getvalue());self.assertNotIn('Traceback',out.getvalue());self.assertNotIn(v.__file__,out.getvalue())
 def report(self,raw,reviewed=()):
  out=io.StringIO()
  with contextlib.redirect_stderr(out):v.report_paths('untracked-source',raw,reviewed)
  text=out.getvalue();self.assertLessEqual(len(text.encode('ascii')),4096);self.assertEqual(text.count('\n'),1)
  return json.loads(text.split(' ',1)[1]),text
 def test_reviewed_components_and_fixed_cache_visible(self):
  r,s=self.report(b'SPMCache/checkouts/A.swift\0src/A.swift\0',['src/A.swift'])
  self.assertEqual(r['paths'],['SPMCache/checkouts/A.swift','src/A.swift']);self.assertEqual(r['withheld_shown_paths'],0)
 def test_unapproved_ascii_components_hidden(self):
  r,s=self.report(b'src/guessable-random-string.swift\0',['src/A.swift'])
  self.assertEqual(r['paths'],['src/<withheld>.swift']);self.assertNotIn('guessable-random-string',s)
 def test_sensitive_even_reviewed_and_unknown_names_hidden(self):
  names=['src/token.txt','src/cookie.json','src/authorization.txt','src/github_pat_FAKEONLY.swift','src/private-key.txt','src/'+('Z'*60)+'.swift']
  r,s=self.report(('\0'.join(names)+'\0').encode(),names)
  self.assertEqual(r['withheld_shown_paths'],6)
  for name in names:self.assertNotIn(name,s)
 def test_unsafe_paths_encoding_and_length_hidden(self):
  raw=b'/absolute/path\0../up\0a//b\0a/./b\0a\\b\0bad\x1bname\0line\nfeed\0bad\xff\0'+b'x'*241+b'\0'
  r,s=self.report(raw);self.assertEqual(r['total_paths'],9);self.assertEqual(r['paths'],['<withheld-unsafe-path>']*9)
 def test_total_output_cap_with_many_components(self):
  raw=((b'a/'*110)+b'x.swift\0')*100
  r,s=self.report(raw);self.assertEqual(r['total_paths'],100);self.assertLess(r['shown'],16);self.assertEqual(r['omitted_paths'],100-r['shown']);self.assertEqual(r['withheld_shown_paths'],r['shown'])
 def test_reason_is_not_unbounded_input_channel(self):
  out=io.StringIO()
  with contextlib.redirect_stderr(out):v.report_paths('fake-secret-do-not-print',b'x\0',[])
  self.assertNotIn('fake-secret-do-not-print',out.getvalue());self.assertIn('source-input-refusal',out.getvalue())

if __name__=='__main__':unittest.main(verbosity=2)
