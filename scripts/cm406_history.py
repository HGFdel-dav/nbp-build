#!/usr/bin/env python3
"""CM406 history-input preflight. Run at the checkout root; no CLI overrides."""
from pathlib import Path
from typing import NamedTuple
import os
import re
import subprocess
import sys


class Pin(NamedTuple):
    oid: str
    blobs: tuple = ()       # relative to src/ios
    short: bool = False     # production test uses the seven-digit spelling
    diff: bool = False      # test compares this tree with the checkout


SIDE = 'b4c0661d5631ebab4d1a2e6f3fd4c805d4030a6c'
PICKER = 'Views/Providers/UnifiedModelPicker.swift'
IOS = 'src/ios'
PINS = (
    Pin('2ed178e866cd71eac986ba83dbf1d8bf3b46a971', short=True, diff=True),
    Pin('b113f88f0d6035e15e16533af825fe250052d578', (
        'Localizable.xcstrings', 'Shared/EnvVarStore.swift', 'Agent/Session/SkillStore.swift',
        'Views/Settings/EnvironmentVariablesView.swift', PICKER), short=True),
    Pin(SIDE, ('Views/Chat/MinisShareSheet.swift',)),
    Pin('ecddbef45c77041ea5f70e6a7ea0aa7728580289', (PICKER,)),
    # Second git show in accepted_performance_baseline(), after ecddbef succeeds.
    Pin('6d32564fd545538864e6e63b9b57dde634390d44', (PICKER,)),
    Pin('255a24feac02ab02ab24535bceee3207d0204112', (PICKER,)),
    Pin('4c1a5eb1325f9d376859dbdd33c4b4505be3d6be', (
        'Views/Chat/AIChatView.swift', 'Views/Chat/AudioWaveformView.swift')),
    Pin('a9e3d7e833aa1377b0ef34a5fc97e704a950904d', (
        'Agent/Speech/SpeechRecognitionManager.swift', 'MiniSightWakeController.swift',
        'MiniSightWakeEngine.swift', 'MiniSightWakeAssets.swift', 'MiniSightWakePolicy.swift',
        'MiniSightWakeRemote.swift', 'MiniSightWakeName.swift', 'MiniSightWakeAudioPulse.swift',
        'Providers/Voice/AudioSessionCoordinator.swift', 'MiniSightVoiceBridge.swift')),
    Pin('b0bec05b69dae0ed9ab57fda817f1e18b60d98de', ('Providers/ProviderMultiKeys.swift',), short=True),
)


class HistoryError(Exception):
    """Safe diagnostic (fixed labels/OIDs/paths only; never Git output)."""


def git(root, *args, capture=False, transport=False):
    # Explicit inheritance: no CI token, trace destination or alternate checkout.
    keys = 'PATH HOME XDG_CONFIG_HOME TMPDIR GIT_CONFIG_GLOBAL GIT_CONFIG_NOSYSTEM'.split()
    if transport:
        keys += 'SSH_AUTH_SOCK GIT_SSH GIT_SSH_COMMAND GIT_ASKPASS SSH_ASKPASS'.split()
    env = {k: os.environ[k] for k in keys if k in os.environ}
    protocols = ('file', 'https', 'ssh')
    allowed = os.environ.get('GIT_ALLOW_PROTOCOL', ':'.join(protocols)).split(':')
    env.update(LC_ALL='C', GIT_OPTIONAL_LOCKS='0', GIT_TERMINAL_PROMPT='0',
               GIT_NO_LAZY_FETCH='1', GIT_NO_REPLACE_OBJECTS='1',
               GIT_ALLOW_PROTOCOL=':'.join(p for p in protocols if p in allowed) if transport else '')
    try:
        return subprocess.run(['git', '--no-pager', '-c', 'core.hooksPath=' + os.devnull,
                               '-c', 'core.fsmonitor=false', '-c', 'diff.autoRefreshIndex=false', *args],
                              cwd=root, env=env, stdin=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                              stdout=subprocess.PIPE if capture else subprocess.DEVNULL,
                              timeout=120 if transport else 30)
    except (OSError, subprocess.TimeoutExpired):
        raise HistoryError('Git unavailable or timed out during ' + args[0]) from None


def equals(root, expected, *args):
    r = git(root, *args, capture=True)
    return r.returncode == 0 and r.stdout == (expected + '\n').encode('ascii')


def commit(root, ref, oid):
    # A bare rev-parse of 40 hex digits can echo a nonexistent object.
    return equals(root, oid, 'rev-parse', '--verify', ref + '^{commit}')


def check_inputs(root, p):
    ref = p.oid[:7] if p.short else p.oid
    if p.short and not commit(root, ref, p.oid):
        raise HistoryError('wrong or ambiguous short revision for ' + p.oid)
    if p.diff:
        if (not equals(root, 'tree', 'cat-file', '-t', p.oid + ':' + IOS) or
            git(root, 'diff', '--no-ext-diff', '--no-textconv', '--ignore-submodules=dirty',
                '--name-only', ref, '--', IOS).returncode):
            raise HistoryError('unreadable diff tree ' + p.oid + ':' + IOS)
    for name in p.blobs:
        path = ':' + IOS + '/' + name
        if (not equals(root, 'blob', 'cat-file', '-t', p.oid + path) or
            git(root, 'show', '--no-ext-diff', '--no-textconv', ref + path).returncode):
            raise HistoryError('unreadable old blob ' + p.oid + path)


def verify(root, pins=PINS, side=SIDE):
    """Return True only if the one permitted side object needed a fetch."""
    if not equals(root, 'true\n', 'rev-parse', '--is-inside-work-tree', '--show-prefix'):
        raise HistoryError('run at the checkout root')
    # The later tests use ordinary Git. Never validate the original and then let
    # those tests silently read a refs/replace substitute instead.
    replacements = git(root, 'for-each-ref', '--count=1', '--format=%(objectname)',
                       'refs/replace/', capture=True)
    if replacements.returncode or replacements.stdout:
        raise HistoryError('cannot certify original objects with replacement refs')
    if any(not re.fullmatch('[0-9a-f]{40}', p.oid) for p in pins):
        raise HistoryError('invalid history pin (full SHA-1 required)')
    missing = [p for p in pins if not commit(root, p.oid, p.oid)]
    if any(p.oid != side for p in missing):
        raise HistoryError('missing history; check CM_CLONE_UNSHALLOW: ' + ' '.join(p.oid for p in missing))
    for p in pins:
        if p not in missing:
            check_inputs(root, p)
    if not missing:
        return False
    # No destination ref, no use of the configured fetch refspec, no local tags,
    # no FETCH_HEAD write. Git may add the side OID to .git/shallow.
    if (git(root, 'config', '--get', 'remote.origin.url').returncode or
        git(root, 'fetch', '--depth=1', '--no-tags', '--no-recurse-submodules',
            '--no-write-fetch-head', '--no-prune', '--refmap=', '--no-auto-maintenance',
            '--no-write-commit-graph', 'origin', side, transport=True).returncode or
        not commit(root, side, side)):
        raise HistoryError('fixed side commit unavailable: ' + side)
    check_inputs(root, missing[0])
    return True


def main():
    if len(sys.argv) != 1:
        print('usage: python3 scripts/cm406_history.py', file=sys.stderr)
        return 2
    try:
        fetched = verify(Path.cwd())
    except HistoryError as exc:
        print('CM406 history: FAIL:', exc, file=sys.stderr)
        return 1
    print('CM406 history: OK (%d pinned commits, side fetch=%d)' % (len(PINS), fetched))
    return 0


if __name__ == '__main__':
    sys.exit(main())
