#!/usr/bin/env python3
"""Read-only 406 build checks; one test clones local toy repos, never GitHub/Codemagic."""
import contextlib, hashlib, io, os, re, subprocess, sys, tempfile, unittest
from pathlib import Path
from unittest.mock import patch
import cm406_driver as d

# Independent field fixture: exact upstream Git tree, not copied from production at runtime.
L='deps/ish/deps/linux'
PINS={'deps/ish':'e6521d9cfe9cd48f19917fc3b23aea622ba358b4',
      'deps/ish/deps/libapps':'b8cacae35e5b11d64bb736a053921c16ca7faf9e',
      'deps/ish/deps/libarchive':'fc6563f5130d8a7ee1fc27c0e55baef35119f26c',
      L:'8ec9bf17f89c6dba818f3ed2427de4223e78644a',
      'deps/proot':'1b444ee1cb2f4896c08166e9a12c905af5416f1c'}
POLICY=b'''[submodule "libapps"]
\tpath = deps/libapps
\turl = https://github.com/ish-app/libapps
[submodule "deps/libarchive"]
\tpath = deps/libarchive
\turl = https://github.com/libarchive/libarchive
[submodule "deps/linux"]
\tpath = deps/linux
\turl = https://github.com/ish-app/linux
\tupdate = none
\tshallow = true
'''

def offline(root):
    cfg=Path(root)/'fixture-global.config';cfg.write_bytes(b'')
    return {'PATH':os.defpath,'HOME':str(root),'LC_ALL':'C','GIT_CONFIG_NOSYSTEM':'1',
            'GIT_CONFIG_GLOBAL':str(cfg),'GIT_ALLOW_PROTOCOL':'file','GIT_TERMINAL_PROMPT':'0',
            'GIT_AUTHOR_NAME':'fixture','GIT_AUTHOR_EMAIL':'fixture@example.invalid',
            'GIT_COMMITTER_NAME':'fixture','GIT_COMMITTER_EMAIL':'fixture@example.invalid'}

def checkout_pin_records(raw):
    # HEAD tree, not worktree contents or a status generated from MODULE_PINS.
    if type(raw) is not bytes or not 0 < len(raw) <= 2048:
        raise ValueError('checkout_pin_record_shape')
    records={}
    try:
        for line in raw.split(b'\0'):
            if not line:continue
            meta,name=line.split(b'\t',1);mode,kind,oid=meta.decode('ascii').split()
            path=name.decode('ascii')
            if (path not in ('deps/ish','deps/proot') or path in records
                    or mode!='160000' or kind!='commit' or not re.fullmatch('[0-9a-f]{40}',oid)):
                raise ValueError('checkout_pin_record_shape')
            records[path]=oid
    except (ValueError,UnicodeError):raise ValueError('checkout_pin_record_shape') from None
    if set(records)!={'deps/ish','deps/proot'}:raise ValueError('checkout_pin_record_shape')
    if records!={name:PINS[name] for name in records}:
        raise ValueError('checkout_gitlink_differs_from_independent_fixture')
    if d.MODULE_PINS!=PINS:
        raise ValueError('driver_lock_differs_from_independent_fixture')
    policy_oid=hashlib.sha1(b'blob '+str(len(POLICY)).encode()+b'\0'+POLICY).hexdigest()
    if d.ISH_MODULES_BLOB!=policy_oid:raise ValueError('driver_policy_differs_from_independent_fixture')
    return records

def verify_checkout_pins(root):
    env={'PATH':os.defpath,'GIT_CONFIG_NOSYSTEM':'1',
         'GIT_CONFIG_GLOBAL':'/nonexistent-nbp-pin-audit-config','GIT_NO_LAZY_FETCH':'1',
         'GIT_TERMINAL_PROMPT':'0','GIT_ALLOW_PROTOCOL':''}
    result=subprocess.run(['git','--no-pager','-c','core.hooksPath=/nonexistent-nbp-pin-hooks',
                          'ls-tree','-z','HEAD','--','deps/ish','deps/proot'],
                         cwd=root,env=env,capture_output=True,timeout=20)
    if result.returncode!=0:raise ValueError('checkout_git_identity_unavailable')
    return checkout_pin_records(result.stdout)

def rows(flags=None):
    markers={L:'-',**(flags or {})}
    return [(markers.get(p,' ')+oid+' '+p+('' if markers.get(p)=='-' else ' (heads/source)')) for p,oid in PINS.items()]

class PinnedCheckout(unittest.TestCase):
    def verify(self,lines,policy=POLICY,payload=None):
        with tempfile.TemporaryDirectory() as tmp,contextlib.chdir(tmp),contextlib.redirect_stdout(io.StringIO()):
            root=Path(tmp);ish=root/'deps/ish';ish.mkdir(parents=True)
            if policy is not None:(ish/'.gitmodules').write_bytes(policy)
            if payload=='nonempty':p=root/L;p.mkdir(parents=True);(p/'old').touch()
            if payload=='symlink':p=root/L;p.parent.mkdir(parents=True);p.symlink_to(ish,target_is_directory=True)
            env=offline(root);real=subprocess.check_output
            def output(args,**kw):
                if args==['git','submodule','status','--recursive']:return '\n'.join(lines)+'\n' if lines else ''
                self.assertEqual(args,['git','hash-object','--no-filters','deps/ish/.gitmodules']);return real(args,**kw)
            with patch.object(d.subprocess,'check_output',side_effect=output):return d.verify_submodules(env)
    def test_exact_recorded_shape_previously_failed(self):
        field=rows();self.assertFalse(all(x.startswith(' ') for x in field));self.assertIs(self.verify(field),True)
    def test_all_checked_out_at_lock_remains_valid(self):self.assertIs(self.verify(rows({L:' '})),False)
    def test_omitted_or_uninitialized_required_is_refused(self):
        for name in PINS:
            with self.subTest(missing=name),self.assertRaises(ValueError):self.verify([line for p,line in zip(PINS,rows()) if p!=name])
            if name!=L:
                with self.subTest(uninitialized=name),self.assertRaises(ValueError):self.verify(rows({name:'-'}))
    def test_parent_child_and_required_revision_mismatch(self):
        for p,oid in PINS.items():
            with self.subTest(changed=p),self.assertRaises(ValueError):self.verify([s.replace(oid,'0'*40) for s in rows()])
    def test_divergence_conflict_everywhere(self):
        for p in PINS:
            for state in '+U':
                with self.subTest(p=p,state=state),self.assertRaises(ValueError):self.verify(rows({p:state}))
    def test_wrong_policy_or_dirty_skipped_directory(self):
        for conf in (None,POLICY.replace(b'update = none',b'update = checkout')):
            with self.subTest(policy=conf is not None),self.assertRaises(ValueError):self.verify(rows(),conf)
        for contents in ('nonempty','symlink'):
            with self.subTest(contents=contents),self.assertRaises(ValueError):self.verify(rows(),payload=contents)
    def test_never_ignore_unrecognized_output(self):
        for extra in (['-bad'], [], [rows()[-1]], ['-'+PINS[L]+' deps/ish/deps/linux-extra']):
            with self.subTest(extra=extra),self.assertRaises(ValueError):self.verify(rows()+extra if extra else [])

    def test_independent_pins_and_policy_are_not_the_driver_table(self):
        self.assertIsNot(PINS,d.MODULE_PINS)
        self.assertEqual(PINS,d.MODULE_PINS)
        self.assertEqual(hashlib.sha1(b'blob '+str(len(POLICY)).encode()+b'\0'+POLICY).hexdigest(),d.ISH_MODULES_BLOB)

    def test_numeric_build_edits_in_hash_are_rejected(self):
        # Same correct input remains independent while the EXPECTATION is corrupted.
        for digits in ('417','418','419'):
            broken=dict(PINS);broken['deps/proot']=PINS['deps/proot'].replace('416',digits)
            self.assertNotEqual(broken,PINS)
            with self.subTest(build=digits),patch.object(d,'MODULE_PINS',broken):
                with self.assertRaisesRegex(ValueError,'wrong locked submodule revision: deps/proot'):
                    self.verify(rows({L:' '}))

    def test_real_HEAD_gitlinks_and_independent_expectation(self):
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp);env=offline(root)
            def git(*args,data=None):
                result=subprocess.run(['git','-C',str(root),*args],env=env,input=data,capture_output=True,timeout=20)
                self.assertEqual(result.returncode,0,result.stderr[-300:]);return result.stdout
            git('init','-q','--template=')
            for name in ('deps/ish','deps/proot'):
                git('update-index','--add','--cacheinfo','160000',PINS[name],name)
            git('-c','commit.gpgsign=false','commit','-qm','offline actual gitlink fixture')
            self.assertEqual(verify_checkout_pins(root),{n:PINS[n] for n in ('deps/ish','deps/proot')})
            broken=dict(PINS);broken['deps/proot']=PINS['deps/proot'].replace('416','418')
            with patch.object(d,'MODULE_PINS',broken),self.assertRaisesRegex(ValueError,'driver_lock_differs'):
                verify_checkout_pins(root)
            git('update-index','--cacheinfo','160000',broken['deps/proot'],'deps/proot')
            git('-c','commit.gpgsign=false','commit','-qm','deliberately wrong dependency pointer')
            # Even when wrong tree and wrong production agree, independent pins refuse.
            with patch.object(d,'MODULE_PINS',broken),self.assertRaisesRegex(ValueError,'checkout_gitlink_differs'):
                verify_checkout_pins(root)

    def test_gitlink_shape_duplicates_missing_and_kind_refused(self):
        raw=b''.join(('160000 commit '+PINS[n]+'\t'+n).encode()+b'\0' for n in ('deps/ish','deps/proot'))
        self.assertEqual(len(checkout_pin_records(raw)),2)
        for bad in (raw+raw,raw.split(b'\0')[0]+b'\0',raw.replace(b'160000',b'100644',1),
                    raw.replace(b' commit ',b' blob ',1),raw+b'bad\0',b'',raw.decode('ascii')):
            with self.subTest(shape=type(bad).__name__),self.assertRaises(ValueError):checkout_pin_records(bad)
        with patch.object(d,'ISH_MODULES_BLOB','0'*40),self.assertRaisesRegex(ValueError,'policy_differs'):
            checkout_pin_records(raw)

    def test_tree_query_has_no_inherited_credentials_and_failure_stops(self):
        with patch.dict(os.environ,{'GITHUB_TOKEN':'offline-canary','TOKEN':'offline-canary'},clear=True), \
                patch.object(subprocess,'run',return_value=subprocess.CompletedProcess([],1)) as run:
            with self.assertRaisesRegex(ValueError,'git_identity_unavailable'):verify_checkout_pins('.')
            self.assertEqual(run.call_count,1)
            self.assertFalse(any('TOKEN' in k for k in run.call_args.kwargs['env']))
            self.assertEqual(run.call_args.kwargs['env']['GIT_ALLOW_PROTOCOL'],'')
        with patch.object(subprocess,'run',side_effect=KeyboardInterrupt),self.assertRaises(KeyboardInterrupt):
            verify_checkout_pins('.')

    def test_real_git_shallow_recursive_checkout(self):
        # Entirely local file remotes: exercise the exact two git commands that the
        # hosted machine used. Only fixture object IDs change, never the checker logic.
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp);env=offline(root)
            def git(repo,*args,data=None):
                r=subprocess.run(['git','-C',str(repo),*args],input=data,text=True,env=env,capture_output=True,timeout=40)
                self.assertEqual(r.returncode,0,r.stderr[-350:]);return r.stdout
            def repo(label,children):
                path=root/label;path.mkdir();git(path,'init','-q');(path/'README').write_text(label)
                git(path,'add','README');config='';entries=''
                for name,sub,remote,oid,skip in children:
                    config+=f'[submodule "{name}"]\n\tpath = {sub}\n\turl = {remote.as_uri()}\n'
                    if skip:config+='\tupdate = none\n\tshallow = true\n'
                    entries+=f'160000 {oid}\t{sub}\n'
                if children:
                    (path/'.gitmodules').write_text(config);git(path,'add','.gitmodules');git(path,'update-index','--index-info',data=entries)
                git(path,'commit','-qm',label);return path,git(path,'rev-parse','HEAD').strip()
            leaf,leaf_oid=repo('leaf',[])
            ish,ish_oid=repo('ish',[('libapps','deps/libapps',leaf,leaf_oid,False),('deps/libarchive','deps/libarchive',leaf,leaf_oid,False),('deps/linux','deps/linux',leaf,leaf_oid,True)])
            app,_=repo('app',[('deps/ish','deps/ish',ish,ish_oid,False),('deps/proot','deps/proot',leaf,leaf_oid,False)])
            checkout=root/'work';git(root,'clone','-q','--depth','50',app.as_uri(),str(checkout));git(checkout,'submodule','update','--init','--depth','50','--recursive');git(checkout,'submodule','update','--init','--recursive')
            actual=git(checkout,'submodule','status','--recursive').splitlines();self.assertEqual(len(actual),5);self.assertTrue(any(s.startswith('-'+leaf_oid+' '+L) for s in actual));self.assertFalse(all(s.startswith(' ') for s in actual))
            template={p:(ish_oid if p=='deps/ish' else leaf_oid) for p in PINS};policy_blob=git(ish,'rev-parse','HEAD:.gitmodules').strip()
            with patch.object(d,'MODULE_PINS',template),patch.object(d,'ISH_MODULES_BLOB',policy_blob),contextlib.chdir(checkout),contextlib.redirect_stdout(io.StringIO()):
                self.assertIs(d.verify_submodules(env),True)
                # The optional module may be present too, but only at the clean locked revision.
                git(checkout/'deps/ish','submodule','update','--init','--checkout','--','deps/linux')
                self.assertIs(d.verify_submodules(env),False)
                git(checkout,'submodule','deinit','-f','--','deps/proot')
                with self.assertRaisesRegex(ValueError,r'deps/proot'):d.verify_submodules(env)

if __name__=='__main__':
    if '--require-checkout' in sys.argv:
        if sys.argv.count('--require-checkout')!=1:raise SystemExit(2)
        sys.argv.remove('--require-checkout')
        try:verify_checkout_pins(Path(__file__).resolve().parents[1])
        except KeyboardInterrupt:raise SystemExit(130) from None
        except Exception:
            print('INDEPENDENT_CHECKOUT_PINS_REFUSED',file=sys.stderr)
            raise SystemExit(1) from None
        print('INDEPENDENT_CHECKOUT_PINS_OK; not native or build proof',flush=True)
    unittest.main(verbosity=2)
