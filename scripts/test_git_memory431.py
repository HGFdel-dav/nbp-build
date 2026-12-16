"""Run with python3 -B scripts/test_git_memory431.py. No user repo or network."""
import os
import signal
import subprocess as sp
import tempfile
from pathlib import Path

root = Path(__file__).resolve().parents[1]
export = ['sh', str(root / 'scripts/fixtures/git-export431.sh')]
knobs = ('core.deltaBaseCacheLimit=1m', 'core.packedGitLimit=4m',
         'core.packedGitWindowSize=1m', 'index.threads=1', 'checkout.workers=1')
source = (root / 'src/ios/Agent/Chat/AIChatViewModel+ConcurrentTools.swift').read_text()
branch = source.split('case "shell_execute":', 1)[1].split('case "file_read":', 1)[0]
assert branch.count('try await executeCommand(command,') == 1
assert branch.index('cancelledHere = true') < branch.index('if result.exitCode > 0, !Task.isCancelled, !userDidCancel')
for needle in ('fatal: inflate: out of memory', 'malloc failed', 'MemoryError', 'toolSuccess = result.exitCode == 0'):
    assert needle in branch
print('Swift source checks only: pass', flush=True)

with tempfile.TemporaryDirectory(dir='/tmp') as tmp:
    work = Path(tmp)
    env = dict(PATH=os.environ['PATH'], HOME=tmp, LC_ALL='C', GIT_CONFIG_NOSYSTEM='1')
    trace = work / 'trace'

    def run(args, data=None, check=True, **extra):
        return sp.run(args, cwd=work, env={**env, **extra}, input=data,
                      capture_output=True, check=check, timeout=60)

    def git(*args, data=None):
        return run(['git', *args], data).stdout

    def sample(*args, **extra):
        trace.write_bytes(b'')
        result = run(export + list(args), check=False, GIT_TRACE2_EVENT=str(trace), **extra)
        starts = [line for line in trace.read_bytes().splitlines() if b'"event":"start"' in line]
        assert starts, result.stderr
        return result, starts

    print(git('--version').decode().strip(), flush=True)
    git('init', '-q', '--template=')
    name = 'a b;$(false)\n.bin'
    body = bytes(range(256)) * 8192
    (work / name).write_bytes(body)
    (work / 'b.bin').write_bytes(body[:-3] + b'END')
    (work / 'empty').touch()
    git('add', '--', name, 'b.bin', 'empty')
    tree = git('write-tree').strip().decode()
    ids = git('ls-tree', '--format=%(objectname)', tree) + tree.encode() + b'\n'
    git('pack-objects', '-q', '--threads=1', '.git/objects/pack/pack', data=ids)
    git('prune-packed')
    assert b'count: 0\n' in git('count-objects', '-v')
    cfg = work / '.git/config'
    before = cfg.read_bytes(), (work / '.git/index').read_bytes()
    obj = tree + ':' + name
    for mode, ref in [('list', tree), ('blob', obj), ('blob', tree + ':b.bin'), ('blob', tree + ':empty')]:
        normal = git('ls-tree', '-rz', ref, '--') if mode == 'list' else git('cat-file', 'blob', ref)
        p, calls = sample(mode, ref)
        assert (p.returncode, p.stdout, p.stderr) == (0, normal, b''), p.stderr
        assert len(calls) == 2 and all(k.encode() in calls[-1] for k in knobs)
        print(mode, len(normal), 'bytes equal', flush=True)
    assert before == (cfg.read_bytes(), (work / '.git/index').read_bytes())

    include = work / 'included'
    include.write_text('[CORE]\n PackedGitLimit = 8m\n')
    global_cfg = work / 'global'
    global_cfg.write_text('[include]\n path = included\n')
    for extra in [dict(GIT_CONFIG_GLOBAL=str(global_cfg)),
                  dict(GIT_CONFIG_COUNT='1', GIT_CONFIG_KEY_0='index.threads', GIT_CONFIG_VALUE_0='2'),
                  dict(GIT_CONFIG_PARAMETERS="'index.threads=3'")]:
        p, calls = sample('blob', obj, **extra)
        assert p.returncode == 0 and p.stdout == body and b'"-c"' not in calls[-1], p.stderr
    cfg.write_bytes(before[0] + b'[checkout]\n workers = 2\n')
    p, calls = sample('list', tree)
    assert not p.returncode and b'"-c"' not in calls[-1]
    cfg.write_bytes(before[0])
    print('config/index unchanged; include, env x2, local win', flush=True)

    missing = tree + ':not-here'
    normal = run(['git', 'cat-file', 'blob', missing], check=False)
    p, calls = sample('blob', missing)
    assert p.returncode != 0 and len(calls) == 2
    assert (p.returncode, p.stdout, p.stderr) == (normal.returncode, normal.stdout, normal.stderr)
    print('missing blob:', p.returncode, 'same stderr, one export', flush=True)
    bad = work / 'invalid'
    bad.write_text('[broken\n')
    # Git can reject malformed global config before Trace2 even starts.
    bad_run = run(['sh', '-x', *export[1:], 'list', tree], check=False, GIT_CONFIG_GLOBAL=str(bad))
    assert bad_run.returncode and not bad_run.stdout and b'bad config' in bad_run.stderr
    assert bad_run.stderr.count(b'git --no-pager') == 1 and b'ls-tree -rz' not in bad_run.stderr.replace(b'set -- ls-tree -rz', b'')
    for args in [('reset', tree), ('blob', '--help'), ('list', tree, 'extra')]:
        assert run(export + list(args), check=False).returncode == 2
    print('bad config: probe only; unsafe arguments rejected', flush=True)

    # Stop the consumer too: iSH may defer SIGTERM while a full pipe stays open.
    trace.write_bytes(b'')
    with sp.Popen(export + ['blob', obj], cwd=work, stdout=sp.PIPE,
                  env={**env, 'GIT_TRACE2_EVENT': str(trace)}) as proc:
        try:
            assert proc.stdout.read(1) == body[:1]
            proc.send_signal(signal.SIGTERM)
            proc.stdout.close()
            rc = proc.wait(timeout=10)
            assert rc != 0, rc
        finally:
            if proc.poll() is None:
                proc.kill()
    assert trace.read_bytes().count(b'"event":"start"') == 2
    print('stop: SIGTERM + reader close, exit', rc, 'one export; PASS')
