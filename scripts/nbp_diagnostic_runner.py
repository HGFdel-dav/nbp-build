"""Private-only fixed-ID diagnostic adapter; no free-form event output.
The unchanged workflow text stays authoritative. The private driver wraps only
exact reviewed leaf lines; public/legacy runs without NBP context are unchanged.
No test code/argv interception or subprocess monkeypatching is installed.
"""
import os
from pathlib import Path
import shlex
import subprocess
import sys
from nbp_diagnostic_registry import COMMANDS, COMMAND_TO_ID

FIXED_ERROR='PRIVATE_DIAGNOSTIC_UNAVAILABLE'


def context(env, cwd=None):
    if not env.get('NBP_CONTEXT_FILE'):
        return None
    from nbp_ci_context import load
    return load(Path.cwd() if cwd is None else Path(cwd).absolute(),env)


def instrument_shell(body, env):
    if not env.get('NBP_CONTEXT_FILE'):
        return body
    # No arbitrary runtime command becomes an ID. Only exact reviewed lines.
    runner=Path(__file__).resolve()
    result=[]
    for line in body.splitlines(keepends=True):
        stripped=line.strip()
        cid=COMMAND_TO_ID.get(stripped)
        if cid is None:
            result.append(line)
        else:
            indent=line[:len(line)-len(line.lstrip())]
            suffix='\n' if line.endswith('\n') else ''
            result.append(indent+shlex.quote(sys.executable)+' -B '+shlex.quote(str(runner))+' '+cid+suffix)
    return ''.join(result)


def command_for_process(args,env):
    # Match argument tuples, never joined text (spaces cannot alias two argv).
    args=list(map(str,args))
    interpreters={sys.executable, 'python3'}
    if env.get('RUNNER_TEMP'):
        interpreters.add(str(Path(env['RUNNER_TEMP'])/'openminis-workflow-tools/bin/python'))
    if len(args)<2 or args[0] not in interpreters:
        return None
    for command,cid in COMMAND_TO_ID.items():
        words=shlex.split(command)
        if words[:1]==['python3'] and words[1:]==args[1:]:
            return cid
    return None


def launch(cfg,cid,args,env,*,check=False,**kwargs):
    from nbp_diagnostic_journal import append_event
    if cid not in COMMANDS:
        raise ValueError(FIXED_ERROR)
    ticket=append_event(cfg,{'kind':'start','command_id':cid})
    child=dict(env)
    child['NBP_DIAGNOSTIC_COMMAND']=cid
    child['NBP_DIAGNOSTIC_TICKET']=str(ticket)
    # No writes to shared os.environ and no source/evidence credential added.
    try:
        result=subprocess.run(args,env=child,check=False,**kwargs)
    except KeyboardInterrupt:
        # Leave started without fabricated end/exit; terminal summary is partial.
        raise
    except BaseException:
        # Tool launch/timeout errors have no real child exit code to invent.
        raise
    append_event(cfg,{'kind':'end','command_id':cid,'ticket':ticket,'returncode':result.returncode})
    if check:
        result.check_returncode()
    return result


def run_process(args,*,env,check=True,**kwargs):
    args=list(map(str,args))
    cid=command_for_process(args,env)
    if cid is None or not env.get('NBP_CONTEXT_FILE'):
        return subprocess.run(args,env=env,check=check,**kwargs)
    return launch(context(env,kwargs.get('cwd')),cid,args,env,check=check,**kwargs)


def run_selected(command,*,env,cwd,check=False):
    if not env.get('NBP_CONTEXT_FILE'):
        return subprocess.run(['/bin/bash','-euo','pipefail','-c',command],env=env,cwd=cwd,check=check)
    cid=COMMAND_TO_ID.get(command)
    if cid is None:
        raise ValueError(FIXED_ERROR)
    return launch(context(env,cwd),cid,['/bin/bash','-euo','pipefail','-c',command],env,cwd=cwd,check=check)


def native_phase(phase,variant,returncode,verdict='observed'):
    if not os.environ.get('NBP_CONTEXT_FILE'):
        return
    from nbp_diagnostic_journal import append_event
    cid=os.environ.get('NBP_DIAGNOSTIC_COMMAND')
    value=os.environ.get('NBP_DIAGNOSTIC_TICKET','')
    if cid not in COMMANDS or not value.isascii() or not value.isdecimal() or not 1<=int(value)<=4096:
        raise ValueError(FIXED_ERROR)
    append_event(context(os.environ),{'kind':'phase','command_id':cid,'ticket':int(value),
        'phase_id':phase,'variant_id':variant,'returncode':returncode,'verdict':verdict})


def main():
    if len(sys.argv)!=2 or sys.argv[1] not in COMMANDS:
        return 1
    cfg=context(os.environ)
    if cfg is None:
        return 1  # The generated wrapper is ONLY valid in private context.
    cid=sys.argv[1]
    result=launch(cfg,cid,['/bin/bash','-euo','pipefail','-c',COMMANDS[cid]],os.environ)
    code=result.returncode
    return code if code>=0 else 128-code


if __name__=='__main__':
    try:
        raise SystemExit(main())
    except KeyboardInterrupt:
        print(FIXED_ERROR,file=sys.stderr)
        raise SystemExit(130)
    except SystemExit:
        raise
    except BaseException:
        print(FIXED_ERROR,file=sys.stderr)
        raise SystemExit(1)
