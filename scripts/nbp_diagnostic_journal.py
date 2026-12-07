#!/usr/bin/env python3
"""Restricted local journal; never authorizes cfg or reports build success.

initialize(cfg) -> None; existing files are NEVER reused or replaced.
append_event(cfg, event) -> int: allocated seq (start's seq is its ticket).
load_summary(cfg) -> {schema, coverage, records, unfinished}.
Only already-authorized Context.cfg is accepted. Source must be below the private root.
Registry import is lazy and strict. No environment, network, logging or CLI.
Limits count the header as one of 4096 records. Incomplete writes are retained.
"""
import fcntl
import hashlib
import json
import os
import re
import stat
from contextlib import contextmanager

NAME = 'diagnostic-journal.jsonl'
MAX_BYTES = 2 * 1024 * 1024
MAX_RECORDS = 4096
MAX_SEQ = MAX_RECORDS - 1
PHASE_IDS = frozenset(('compile', 'execute', 'assert', 'tool-discovery'))
VARIANT_IDS = frozenset(('good-5', 'good-6', *(f'bad-{n}' for n in range(12))))
VERDICTS = frozenset(('observed', 'passed', 'expected-rejection', 'failed',
                      'timeout', 'cancelled'))


class Refused(Exception):
    def __init__(self):
        super().__init__('DIAGNOSTIC_JOURNAL_REFUSED')


def _need(ok):
    if not ok:
        raise Refused()


def _integer(value, low, high):
    return type(value) is int and low <= value <= high


def _registry():
    from nbp_diagnostic_registry import COMMAND_IDS
    _need(type(COMMAND_IDS) is frozenset and 0 < len(COMMAND_IDS) <= MAX_RECORDS)
    _need(all(type(v) is str and re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9_.:-]{0,95}', v)
              for v in COMMAND_IDS))
    return COMMAND_IDS


def _encode(obj):
    return (json.dumps(obj, sort_keys=True, separators=(',', ':'),
                       ensure_ascii=True) + '\n').encode('ascii')


def _decode(line):
    def pairs(items):
        obj = dict(items)
        _need(len(obj) == len(items))
        return obj
    def bad(_):
        raise Refused()
    value = json.loads(line.decode('ascii'), object_pairs_hook=pairs, parse_constant=bad)
    _need(type(value) is dict and _encode(value) == line + b'\n')
    return value


def _path(value):
    _need(type(value) is str and 1 < len(value) <= 4096 and value.startswith('/')
          and not value.startswith('//') and '\x00' not in value
          and os.path.normpath(value) == value)
    return value


def _open_directory(path):
    fd = os.open('/', os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
    try:
        for part in path[1:].split('/'):
            nxt = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW |
                          os.O_CLOEXEC, dir_fd=fd)
            os.close(fd)
            fd = nxt
        return fd
    except BaseException:
        os.close(fd)
        raise


def _dir_identity(fd, private):
    st = os.fstat(fd)
    _need(stat.S_ISDIR(st.st_mode) and st.st_uid == os.geteuid())
    _need(stat.S_IMODE(st.st_mode) == 0o700 if private else not st.st_mode & 0o022)
    return st.st_dev, st.st_ino


@contextmanager
def _location(cfg):
    _need(type(cfg) is dict and type(cfg.get('source')) is dict
          and type(cfg.get('runtime')) is dict)
    src, rt = cfg['source'], cfg['runtime']
    commit, run, attempt = src['commit'], rt['run_id'], rt['run_attempt']
    _need(type(commit) is str and re.fullmatch('[0-9a-f]{40}', commit))
    _need(type(run) is str and re.fullmatch('[1-9][0-9]{0,19}', run))
    _need(_integer(attempt, 1, 1))
    root, source = _path(rt['private_root']), _path(rt['source_root'])
    _need(root != source and source.startswith(root + '/'))
    header = dict(schema=1, kind='header', source_commit=commit,
                  run_id=run, run_attempt=attempt)
    pfd = _open_directory(root)
    try:
        sfd = _open_directory(source)
        try:
            pi, si = _dir_identity(pfd, True), _dir_identity(sfd, False)
            _need(pi != si)
            def recheck():
                _need(_dir_identity(pfd, True) == pi and _dir_identity(sfd, False) == si)
                for path, identity, private in ((root, pi, True), (source, si, False)):
                    fd = _open_directory(path)
                    try:
                        _need(_dir_identity(fd, private) == identity)
                    finally:
                        os.close(fd)
            recheck()
            yield pfd, header, recheck
        finally:
            os.close(sfd)
    finally:
        os.close(pfd)


def _file_stat(st):
    _need(stat.S_ISREG(st.st_mode) and stat.S_IMODE(st.st_mode) == 0o600
          and st.st_uid == os.geteuid() and st.st_nlink == 1)


def _snapshot(st):
    return (st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns,
            st.st_mode, st.st_uid, st.st_nlink)


def _check_file(fd, pfd):
    st = os.fstat(fd)
    _file_stat(st)
    named = os.stat(NAME, dir_fd=pfd, follow_symlinks=False)
    _file_stat(named)
    _need(_snapshot(st) == _snapshot(named))
    return _snapshot(st)


@contextmanager
def _locked(pfd, write=False, create=False):
    flags = os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC
    flags |= (os.O_RDWR | os.O_APPEND) if write else os.O_RDONLY
    if create:
        flags |= os.O_CREAT | os.O_EXCL
    fd = os.open(NAME, flags, 0o600, dir_fd=pfd)
    try:
        _file_stat(os.fstat(fd))
        fcntl.flock(fd, fcntl.LOCK_EX if write else fcntl.LOCK_SH)
        _check_file(fd, pfd)
        yield fd
    finally:
        # close releases flock, including cancellation/error paths.
        os.close(fd)


def _read(fd, pfd):
    before = _check_file(fd, pfd)
    _need(0 <= before[2] <= MAX_BYTES)
    os.lseek(fd, 0, os.SEEK_SET)
    data = bytearray()
    while len(data) <= MAX_BYTES:
        block = os.read(fd, min(65536, MAX_BYTES + 1 - len(data)))
        if not block:
            break
        data.extend(block)
    _need(len(data) == before[2] and len(data) <= MAX_BYTES
          and _check_file(fd, pfd) == before)
    return bytes(data), before


def _event(event, ids, opened):
    _need(type(event) is dict)
    kind = event.get('kind')
    _need(type(kind) is str and kind in ('start', 'end', 'phase'))
    keys = {'kind', 'command_id'}
    if kind != 'start':
        keys |= {'ticket', 'returncode'}
    if kind == 'phase':
        keys |= {'phase_id', 'variant_id', 'verdict'}
    _need(set(event) == keys)
    command = event['command_id']
    _need(type(command) is str and command in ids)
    if kind != 'start':
        ticket = event['ticket']
        _need(_integer(ticket, 1, MAX_SEQ) and opened.get(ticket) == command)
        _need(_integer(event['returncode'], -255, 255))
    if kind == 'phase':
        for key, allowed in (('phase_id', PHASE_IDS), ('variant_id', VARIANT_IDS),
                             ('verdict', VERDICTS)):
            _need(type(event[key]) is str and event[key] in allowed)
    return dict(event)


def _parse(raw, header, ids):
    """Return only the validated prefix on corruption; never skip bad lines."""
    records, opened = [], {}
    lines = raw.split(b'\n')
    try:
        _need(len(lines) > 1)
        found = _decode(lines[0])
        _need(type(found.get('schema')) is int and type(found.get('run_attempt')) is int
              and found == header)
        for line in lines[1:-1]:
            _need(len(records) + 1 < MAX_RECORDS)
            record = _decode(line)
            event = dict(record)
            seq = event.pop('seq')
            _need(_integer(seq, 1, MAX_SEQ) and seq == len(records) + 1)
            if event.get('kind') == 'start':
                ticket = event.pop('ticket')
                _need(_integer(ticket, 1, MAX_SEQ) and ticket == seq)
            else:
                ticket = event.get('ticket')
            _event(event, ids, opened)
            if event['kind'] == 'start':
                opened[ticket] = event['command_id']
            elif event['kind'] == 'end':
                del opened[ticket]
            records.append(record)
        _need(lines[-1] == b'')
        return records, opened, True
    except Exception:
        return records, opened, False


def _write_all(fd, data):
    offset = 0
    while offset < len(data):
        count = os.write(fd, data[offset:])
        _need(type(count) is int and count > 0)
        offset += count
    os.fsync(fd)


def _verified_write(fd, pfd, recheck, old, before, line):
    _need(len(old) + len(line) <= MAX_BYTES)
    recheck()
    _need(_check_file(fd, pfd) == before)
    expected = hashlib.sha256(old + line).digest()
    _write_all(fd, line)
    after, _ = _read(fd, pfd)
    _need(len(after) == len(old) + len(line) and hashlib.sha256(after).digest() == expected)
    recheck()


def initialize(cfg):
    """Create header exclusively; no recovery, reset, mkdir or chmod."""
    try:
        _registry()
        with _location(cfg) as (pfd, header, recheck):
            with _locked(pfd, write=True, create=True) as fd:
                old, before = _read(fd, pfd)
                _need(old == b'')
                _verified_write(fd, pfd, recheck, old, before, _encode(header))
                os.fsync(pfd)
    except Exception:
        raise Refused() from None


def append_event(cfg, event):
    """Allocate seq under flock; start ticket == seq; all calls return seq.

    Input start: kind, command_id.
    Input end: kind, command_id, ticket, returncode.
    Input phase: end fields plus phase_id, variant_id, verdict.
    Unknown keys (including caller-supplied seq) are refused.
    """
    try:
        ids = _registry()
        with _location(cfg) as (pfd, header, recheck):
            with _locked(pfd, write=True) as fd:
                raw, before = _read(fd, pfd)
                records, opened, valid = _parse(raw, header, ids)
                _need(valid and len(records) + 1 < MAX_RECORDS)
                record = _event(event, ids, opened)
                seq = len(records) + 1
                record['seq'] = seq
                if record['kind'] == 'start':
                    record['ticket'] = seq
                _verified_write(fd, pfd, recheck, raw, before, _encode(record))
                return seq
    except Exception:
        raise Refused() from None


def load_summary(cfg):
    """Coverage is journal completeness, NEVER build/test success.

    Header-only or open tickets: partial. Balanced nonempty log: complete.
    Missing/unsafe/corrupt/unbound: unavailable, with validated prefix only
    when a stable safe file and bound header were successfully read.
    """
    records, opened = [], {}
    coverage = 'unavailable'
    try:
        ids = _registry()
        with _location(cfg) as (pfd, header, recheck):
            with _locked(pfd) as fd:
                raw, before = _read(fd, pfd)
                records, opened, valid = _parse(raw, header, ids)
                recheck()
                _need(_check_file(fd, pfd) == before)
                if valid:
                    coverage = 'partial' if opened or not records else 'complete'
    except Exception:
        # A failed snapshot/permission check invalidates even the parsed prefix.
        records, opened = [], {}
    return dict(schema=1, coverage=coverage, records=records,
                unfinished=[dict(ticket=t, command_id=opened[t]) for t in sorted(opened)])
