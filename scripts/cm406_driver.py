#!/usr/bin/env python3
"""Run only in a private, explicitly requested Codemagic job. No retry, public artifact or updater."""
import contextlib,json,os,platform,re,shutil,subprocess,sys,tempfile,time
from pathlib import Path
import cm406_test_base as base
from cm406_tools import device_sdk,go_bin
from nbp_early_diagnostic import phase
REPO='niubiprass/openminis'; BRANCH='ios15-160652-four-features'; TOKEN='OPENMINIS_PRIVATE_ARTIFACT_TOKEN'; APPROVE='OPENMINIS_PRIVATE_DELIVERY_APPROVAL'
MUSIC='Fail fast on native music monitor runtime'; BROWSER='Verify system browser window handling'; UPDATE='Verify private in-app update implementation'; COMPILE='Build fixed v64 repair source'; PACKAGE='Package without adding elevated entitlements'

def need(cond,msg):
    if not cond:raise ValueError(msg)

FAILED_STAGE=None
SUMMARY_STAGES={'preflight','total','private-destination-preflight','verify-historical-sources',
    'prepare-host-and-source','fixed-device-sdk','native-regression-sdk-headers','stock-app-sdk',
    'effective-minis-release-sdk','restore-pinned-nio-upstream','early-ios15-ui-checks',
    'portable-and-native-checks','go-toolchain','native-dependencies','native:build_lame',
    'native:build_ffmpeg','native:build_ish','native:prepare_alpine_rootfs','native:build_rclone_ios',
    'gecko-real-engine-and-project','app-compile','ipa-package-and-verify','private-delivery'}

def failure_line(ex):
    stage=FAILED_STAGE if FAILED_STAGE in SUMMARY_STAGES else 'preflight'
    detail=''
    if isinstance(ex,subprocess.CalledProcessError):
        code=ex.returncode
        if type(code) is int and 1<=code<=255:
            kind='command_failed';detail=' exit_code='+str(code)
        else:kind='unexpected_error'
    elif isinstance(ex,OSError):
        number=ex.errno
        if type(number) is int and 1<=number<=4095:
            kind='os_error';detail=' errno='+str(number)
        else:kind='unexpected_error'
    elif isinstance(ex,ValueError):kind='validation_refused'
    elif isinstance(ex,KeyboardInterrupt) or type(ex).__name__=='Cancelled':kind='cancelled'
    elif isinstance(ex,SystemExit) and type(ex.code) is int and 1<=ex.code<=255:
        kind='process_exit';detail=' exit_code='+str(ex.code)
    else:kind='unexpected_error'
    return 'NBP_FAILURE no_retry=true stage='+stage+' kind='+kind+detail

# Reviewed gitlinks for this 406 checkout (the three nested entries are from
# 8a61cd5d:deps). Nested module pins and the no-Linux checkout policy are unchanged.
LINUX_MODULE='deps/ish/deps/linux'
ISH_MODULES_BLOB='f797dcc301f4461de82bb33e4c99bbdf38c8d7a3'  # tracked .gitmodules: deps/linux, update=none
MODULE_PINS={
    'deps/ish':'8a61cd5d3a6e226d6a56cfd556123b8658225f69',
    'deps/ish/deps/libapps':'b8cacae35e5b11d64bb736a053921c16ca7faf9e',
    'deps/ish/deps/libarchive':'fc6563f5130d8a7ee1fc27c0e55baef35119f26c',
    LINUX_MODULE:'8ec9bf17f89c6dba818f3ed2427de4223e78644a',
    'deps/proot':'1b444ee1cb2f4896c08166e9a12c905af5416f1c',
}

def verify_submodules(env):
    rows=subprocess.check_output(['git','submodule','status','--recursive'],env=env,text=True).splitlines()
    seen=set(); skipped=False
    for line in rows:
        m=re.fullmatch(r'([ +U-])([0-9a-f]{40}) ([^\s]+)(?: \([^\r\n]*\))?',line)
        need(m is not None,'malformed recursive submodule status')
        state,oid,path=m.groups()
        need(path in MODULE_PINS,'unexpected submodule in 406 checkout')
        need(path not in seen,'duplicate submodule: '+path);seen.add(path)
        need(oid==MODULE_PINS[path],'wrong locked submodule revision: '+path)
        if state=='-' and path==LINUX_MODULE:
            skipped=True
        else:
            need(state==' ','required submodule is uninitialized, divergent or conflicted: '+path)
    need(seen==set(MODULE_PINS),'missing submodule status: '+', '.join(sorted(set(MODULE_PINS)-seen)))
    if skipped:
        # Verify the exact upstream declaration (not a local .git/config override),
        # and don't let a stale/nonempty directory masquerade as the omitted module.
        policy=Path('deps/ish/.gitmodules'); missing=Path(LINUX_MODULE)
        need(policy.is_file() and not policy.is_symlink(),'iSH checkout policy missing')
        blob=subprocess.check_output(['git','hash-object','--no-filters',str(policy)],env=env,text=True).strip()
        need(blob==ISH_MODULES_BLOB,'iSH checkout policy differs from pinned update=none declaration')
        need(not missing.is_symlink() and (not missing.exists() or (missing.is_dir() and not any(missing.iterdir()))),'nonempty or unsafe skipped Linux directory')
        print('406 checkout OK: required dependencies match; pinned iSH deliberately omits deps/linux.',flush=True)
    return skipped

def guard(e,head):
    need(e.get('CM_TRIGGER_SOURCE')=='api' and e.get('CM_BRANCH')==BRANCH and e.get('CM_REPO_SLUG','').lower()==REPO,'only manual runs on the exact repository and branch are allowed')
    need(e.get('CM_PULL_REQUEST','false').lower()=='false' and not e.get('CM_TAG'),'PR or tag not allowed')
    need(re.fullmatch('[a-f0-9]{40}',head) and head==e.get('CM_COMMIT'),'checkout differs from selected commit')
    need(e.get(APPROVE)=='static-only:'+head,'424 is build-verify-only; exact static-only commit approval is required')
    need(e.get('MINIS_GECKO_COMPAT_BUILD')=='1','build424 requires the full Gecko compatible browser, not a silent WK-only fallback')
    need(bool(e.get(TOKEN)),'private-only delivery is not configured; no build started')

@contextlib.contextmanager
def clock(name):
    global FAILED_STAGE
    start=time.monotonic();out='failed';print('START '+name,flush=True)
    try:
        yield
    except BaseException:
        if FAILED_STAGE is None:FAILED_STAGE=name
        out='failed'
        raise
    else:out='ok'
    finally:print(f'BUILD_TIMING {name}: {time.monotonic()-start:.1f}s {out}',flush=True)

def run(*args,env,check=True):
    from nbp_diagnostic_runner import run_process
    return run_process(args,env=env,check=check)
def shell(body,env):
    need('${{' not in body,'unmapped Actions expression')
    from nbp_diagnostic_runner import instrument_shell
    run('/bin/bash','-euo','pipefail','-c',instrument_shell(body,env),env=env)
def read_steps(venv,env):
    # The private test build uses its actual existing commands, not a fork of the release recipe.
    s="import json,yaml; w=yaml.load(open('.github/workflows/openminis-app.yml'),Loader=yaml.BaseLoader); print(json.dumps({j:[x for x in y['steps'] if 'run' in x] for j,y in w['jobs'].items()}))"
    return json.loads(subprocess.check_output([venv,'-c',s],env=env))
def package_body(template,source_ok):
    key='${{ steps.source_gate.outcome }}';need(template.count(key)==1,'unexpected packaging guard')
    return template.replace(key,'success' if source_ok else 'failure')

def main(ci=None):
    global FAILED_STAGE
    FAILED_STAGE=None
    with phase('driver.host',enabled=ci is not None):
        need(platform.system()=='Darwin' and platform.machine()=='x86_64','only hosted Intel; no local build')
        if ci is None:
            need(Path.cwd().resolve()==Path(os.environ.get('CM_BUILD_DIR','/')).resolve(),'not in provider checkout')
    if ci is None:
        head=base.git('rev-parse','HEAD');guard(os.environ,head)
    else:
        with phase('driver.head'):
            from nbp_ci_context import git as private_git
            head=private_git(Path.cwd(),'rev-parse','HEAD')
        with phase('driver.authorize'):
            ci.authorize(Path.cwd(),os.environ,head)
    with phase('driver.exact_input',enabled=ci is not None):
        from verify_gecko_build_inputs_20261205 import verify as verify_inputs
        verify_inputs(Path.cwd(),head)
    if ci is not None:
        with phase('driver.journal_initialize'):
            from nbp_diagnostic_journal import initialize
            initialize(ci.cfg)
    with phase('driver.environment',enabled=ci is not None):
        private={k:os.environ.pop(k) for k in [TOKEN,APPROVE]};env=dict(os.environ)
        if ci is not None:
            from nbp_ci_context import build_environment
            env=build_environment(env)
        from gecko_compat_ipa_profile import enabled as gecko_enabled
        gecko=gecko_enabled()
        if gecko:
            need(env.get('MINIS_GECKO_COMPAT_APPROVAL')=='build:'+head,'separate exact-commit Gecko build approval missing')
            need(private[APPROVE]=='static-only:'+head,'compatible browser has no automatic publish approval')
        channel = False  # Build424 has no updater publication authorization.
        delivery = 'scripts/cm406_private_delivery.py'
        env.update(HOMEBREW_NO_AUTO_UPDATE='1',HOMEBREW_NO_ANALYTICS='1',PYTHONUNBUFFERED='1',GIT_TERMINAL_PROMPT='0',GOTOOLCHAIN='local',IOS_DEPLOYMENT_TARGET='15.5');env.pop('SDKROOT',None);env.pop('IPHONEOS_DEPLOYMENT_TARGET',None)
    with phase('driver.verify_host',enabled=ci is not None):
        need(subprocess.check_output(['/usr/bin/xcodebuild','-version'],env=env,text=True).splitlines()==['Xcode 26.0.1','Build version 17A400'],'unexpected Xcode image')
        if ci is None:
            for flag,want in [('-productVersion','15.7'),('-buildVersion','24G222')]:
                need(subprocess.check_output(['/usr/bin/sw_vers',flag],env=env,text=True).splitlines()==[want],'unexpected macOS image')
        else:ci.verify_host(env)
    cache=Path.home()/'Library/Caches/OpenMinisCI';marker=cache/'verified/last.json';source_ok=False
    with tempfile.TemporaryDirectory(prefix='openminis406-',**({'dir':str(ci.work())} if ci is not None else {})) as tmp:
        work=Path(tmp); env.update(RUNNER_TEMP=tmp,GITHUB_WORKSPACE=str(Path.cwd()),GITHUB_ENV=str(work/'vars'),RUNNER_OS='macOS',CI='true');decl=Path(env['GITHUB_ENV'])
        if ci is not None:
            fd=os.open(decl,os.O_WRONLY|os.O_CREAT|os.O_EXCL|os.O_NOFOLLOW,0o600);os.close(fd)
        with clock('private-destination-preflight'):
            run(sys.executable,'scripts/app_release_validation.py',env=env)
            vals=dict(l.split('=',1) for l in decl.read_text().splitlines());need(vals=={'APP_MODE':'build','APP_BUILD':'424','APP_IPA':'Minis-1.16-build424-iOS15.5.ipa','APP_PUBLISH_ALLOWED':'0'},'invalid testing-only release declaration');env.update(vals)
            if channel and not shutil.which('gh',path=env['PATH']):run('brew','install','gh',env=env)
            run(sys.executable,delivery,'check',env={**env,**private})
        with clock('verify-historical-sources'):
            run(sys.executable,'scripts/cm406_history.py',env=env)
        with clock('prepare-host-and-source'):
            run(sys.executable,'scripts/test_cm406_submodules.py','--require-checkout',env=env)
            run('git','submodule','update','--init','--recursive',env=env)
            verify_submodules(env)
            venv=work/'openminis-workflow-tools';run(sys.executable,'-m','venv',venv,env=env);vp=venv/'bin/python';run(vp,'-m','pip','install','--disable-pip-version-check','PyYAML==6.0.3','Pillow==12.0.0',env=env)
            env['MINIS_ISH_ACCELERATION'] = 'runtime'
            jobs=read_steps(vp,env);steps={s.get('name'):s['run'] for s in jobs['build']};gate=next(s['run'] for s in jobs['build'] if s.get('id')=='source_gate')
            example=Path('src/ios/Configs/ProviderCustomization.xcconfig.example');config=example.with_suffix('');
            if not config.exists():shutil.copyfile(example,config)
        with clock('fixed-device-sdk'):
            sdk=device_sdk(cache,work,env);env['MINIS_IOS_SDK']=str(sdk)
            shim=work/'tools';shim.mkdir();p=shutil.copyfile('scripts/cm406_xcrun.sh',shim/'xcrun');Path(p).chmod(0o755);env['PATH']=str(shim)+os.pathsep+env['PATH']
        with clock('native-regression-sdk-headers'):
            run(sys.executable,'scripts/cm406_sdk_probe.py',env=env)
        with clock('stock-app-sdk'):
            from cm406_effective_sdk import stock_overrides
            compile_overrides=stock_overrides(env)
        with clock('effective-minis-release-sdk'):
            from cm406_effective_sdk import commands
            probe,steps[COMPILE]=commands(steps[COMPILE])
            compile_overrides['XCBUILD_SKIP_RUN_DESTINATION_OVERRIDE']='YES'
            shell(probe,{**env,**compile_overrides})
        with clock('restore-pinned-nio-upstream'):
            run(sys.executable,'scripts/cm406_nio155.py','restore-upstream',env={**env,**compile_overrides})
        with clock('early-ios15-ui-checks'):
            run(sys.executable,'scripts/cm406_early_ios15.py',env={**env,'V64R_REQUIRE_SWIFT':'1'})
        with clock('portable-and-native-checks'):
            if gecko:
                # Capture the real delivery verdict before diagnostic self-tests.
                # It remains mandatory and fail-fast; no extra run or retry.
                run(sys.executable,'scripts/test_cm406_private_delivery.py',env=env)
            if ci is not None:
                for name in ('test_nbp_diagnostic_journal.py','test_nbp_diagnostic_runner.py','test_nbp_diagnostic_evidence.py','test_nbp_diagnostic_process.py','test_nbp_early_diagnostic.py','test_nbp_evidence_note.py','test_nbp_evidence_paths.py','test_nbp_delivery_status.py','test_nbp_delivery_retention.py','test_nbp_c054_trace.py','test_nbp_c054_result.py','test_nbp_c054_process.py','test_nbp_c054_t10.py','test_nbp_intel_host_20261209.py','test_nbp_intel_integration_20261209.py'):
                    run(vp,'scripts/'+name,env=env)
            pre=next(s['run'] for s in jobs['preflight-linux'] if s['name'].startswith('Cheap Linux'));shell(pre,env)
            for name in (UPDATE,MUSIC,BROWSER):shell(steps[name],env)
            b=base.read(marker);env.update(CI_TEST_MODE='smart' if b else 'full',CI_DIFF_BASE=b or '');print('Verified source baseline:',b or 'none; full suite',flush=True);shell(gate,env);source_ok=True
            if gecko:
                run(sys.executable,'scripts/test_cm406_pat_compat_20261205.py',env=env)
                run(sys.executable,'scripts/test_gecko_build_inputs_20261205.py',env=env)
                run(sys.executable,'scripts/test_gecko_cache_boundary_20261205.py',env=env)
                run(vp,'scripts/test_gecko_full_build_20261204.py',env=env)
                run(sys.executable,'scripts/test_gecko_host_tools.py',env=env)
                run(sys.executable,'scripts/test_gecko_compat_20261204.py','--require-native',env=env)
                run(sys.executable,'scripts/test_gecko_browser_20261202.py',env=env)
                if ci is not None:
                    for name in ('test_nbp_ci_context.py','test_nbp_private_entry.py','test_nbp_private_evidence.py'):
                        run(vp,'scripts/'+name,env=env)
        with clock('go-toolchain'):
            env['PATH']=go_bin(cache,work,env)+os.pathsep+env['PATH']
        with clock('native-dependencies'):
            # Keep cache-key tool discovery consistent across cold & warm machines.
            from cm406_tools import brew_identity,NATIVE_FORMULAE
            env['CM406_NATIVE_TOOLS_ID']=brew_identity(env)
            rr=run(sys.executable,'scripts/cm406_deps.py','restore',env=env,check=False)
            if rr.returncode==3:
                run('brew','install',*NATIVE_FORMULAE,env=env)
                env['CM406_NATIVE_TOOLS_ID']=brew_identity(env,installed_only=True)
                pfx=lambda name:subprocess.check_output(['brew','--prefix',name],env=env,text=True).strip()+'/bin'
                buildenv=dict(env);buildenv['PATH']=os.pathsep.join([str(shim),pfx('llvm'),pfx('lld'),env['PATH']]);scripts=['deps/build_lame.sh','deps/build_ffmpeg.sh','deps/build_ish.sh','deps/prepare_alpine_rootfs.sh','deps/build_rclone_ios.sh']
                for f in scripts:
                    with clock('native:'+Path(f).stem):run('/bin/bash',f,env=buildenv)
                run(sys.executable,'scripts/cm406_deps.py','store',env=env)
            else:need(rr.returncode==0,'dependency cache checkout failed; no build or auto-retry')
        if gecko:
            with clock('gecko-real-engine-and-project'):
                # System absolute xcrun avoids the old15.5 regression shim.
                stock_sdk=Path(subprocess.check_output(['/usr/bin/xcrun','--sdk','iphoneos','--show-sdk-path'],env=env,text=True).strip())
                engine_env={**env,'MINIS_GECKO_CI_BUILD_APPROVED':'1'}
                engine_env['PATH']=os.pathsep.join(p for p in env['PATH'].split(os.pathsep) if p!=str(shim))
                run(sys.executable,'scripts/prepare_gecko_engine.py','--build','--sdk',stock_sdk,'--work',work/'gecko-source',env=engine_env)
                # Source-only project registration uses a pinned generator, not a prebuilt project stub.
                gems=work/'gecko-project-gems'
                run('gem','install','xcodeproj','--version','1.27.0','--no-document','--install-dir',gems,env=engine_env)
                engine_env.update(GEM_HOME=str(gems),GEM_PATH=str(gems))
                run(sys.executable,'scripts/prepare_gecko_browser.py','--project-only',env=engine_env)
                run(sys.executable,'scripts/verify_gecko_engine.py',env=engine_env)
        with clock('app-compile'):
            need(source_ok,'mandatory checks incomplete')
            run(sys.executable,'scripts/prepare_ish_acceleration.py','--mode','runtime','--apply',env=env)
            run(sys.executable,'scripts/verify_ish_acceleration.py','--native','--result',work/'jit-library.json',env=env)
            run(sys.executable,'scripts/cm406_nio155.py','verify-upstream',env={**env,**compile_overrides})
            shell(steps[COMPILE],{**env,**compile_overrides})
        with clock('ipa-package-and-verify'):
            run(sys.executable,'scripts/cm406_nio155.py','verify-upstream',env={**env,**compile_overrides})
            shell(package_body(steps[PACKAGE],source_ok),env)
        with clock('private-delivery'):
            run(sys.executable,delivery,'publish' if channel else 'upload',env={**env,**private});base.save(marker)
        print('Verified original private update channel; not installed.' if channel else 'Verified test package stored privately. No app update or installation.',flush=True)

if __name__=='__main__':
    try:
        with clock('total'):main()
    except (OSError,ValueError,subprocess.CalledProcessError) as ex:
        # Emit only a fixed phase, exception class and numeric OS/process code.
        print(failure_line(ex),file=sys.stderr,flush=True);sys.exit(1)
