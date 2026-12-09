#!/usr/bin/env python3
"""Local-only journal tests. Importing this file creates nothing and runs nothing.

Run with a sanitized environment, e.g. env -i PATH=/usr/bin:/bin HOME=/tmp
LC_ALL=C python3 -I -B scripts/test_nbp_diagnostic_journal.py -v.
No registered command is executed; subprocesses only run this Python harness.
"""
import errno
import fcntl
import importlib.util
import json
import os
import select
import signal
import stat
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock


def modules():
    """Explicit, lazy sibling imports also work with Python isolated mode."""
    directory = os.path.dirname(os.path.realpath(__file__))
    loaded = []
    for name in ('nbp_diagnostic_registry', 'nbp_diagnostic_journal'):
        if name not in sys.modules:
            spec = importlib.util.spec_from_file_location(name, os.path.join(directory, name + '.py'))
            module = importlib.util.module_from_spec(spec)
            sys.modules[name] = module
            spec.loader.exec_module(module)
        loaded.append(sys.modules[name])
    return loaded[1], loaded[0]


def encode(obj):
    return (json.dumps(obj, sort_keys=True, separators=(',', ':'), ensure_ascii=True) + '\n').encode('ascii')


def config(root):
    return {'source': {'commit': 'a' * 40}, 'runtime': {
        'run_id': '417', 'run_attempt': 1, 'private_root': root,
        'source_root': os.path.join(root, 'src')}}


def start(command='c001'):
    return {'kind': 'start', 'command_id': command}


def end(ticket, rc=1, command='c001'):
    return {'kind': 'end', 'command_id': command, 'ticket': ticket, 'returncode': rc}


def phase(base_ticket, **changes):
    event = dict(end(base_ticket), kind='phase', phase_id='compile', variant_id='bad-0',
                 verdict='expected-rejection')
    event.update(changes)
    return event


def child_main(mode, root, loops):
    journal, _ = modules()
    cfg = config(root)
    if mode == 'cancel':
        ticket = journal.append_event(cfg, start())
        print('OPEN ' + str(ticket), flush=True)
        sys.stdin.buffer.read(1)
        return
    real_flock = journal.fcntl.flock
    first = True

    def announce(fd, operation):
        nonlocal first
        if first:
            first = False
            print('LOCK', flush=True)
        return real_flock(fd, operation)

    # Only instrument this child's flock; the underlying flock is real.
    with mock.patch.object(journal.fcntl, 'flock', side_effect=announce):
        tickets = []
        for _ in range(loops):
            ticket = journal.append_event(cfg, start())
            tickets.append(ticket)
            journal.append_event(cfg, end(ticket, -15))
        print(json.dumps(tickets), flush=True)


class JournalTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.j, cls.registry = modules()

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='nbp-journal-sanitized-', dir=os.path.realpath('/tmp'))
        self.addCleanup(self.temp.cleanup)
        self.base = os.path.realpath(self.temp.name)
        os.chmod(self.base, 0o700)
        self.number = 0
        self.cfg, self.path = self.fixture()

    def fixture(self, initialize=False):
        self.number += 1
        root = os.path.join(self.base, 'private-' + str(self.number))
        os.mkdir(root, 0o700)
        os.chmod(root, 0o700)
        os.mkdir(os.path.join(root, 'src'), 0o755)
        os.chmod(os.path.join(root, 'src'), 0o755)
        cfg = config(root)
        if initialize:
            self.j.initialize(cfg)
        return cfg, os.path.join(root, self.j.NAME)

    def raw(self, path=None):
        with open(path or self.path, 'rb') as stream:
            return stream.read()

    def put(self, data, path=None):
        path = path or self.path
        with open(path, 'wb') as stream:
            stream.write(data)
        os.chmod(path, 0o600)

    def summary(self, cfg=None, coverage=None, records=None):
        result = self.j.load_summary(cfg or self.cfg)
        self.assertEqual(set(result), {'schema', 'coverage', 'records', 'unfinished'})
        self.assertIs(type(result['schema']), int)
        self.assertEqual(result['schema'], 1)
        if coverage is not None:
            self.assertEqual(result['coverage'], coverage)
        if records is not None:
            self.assertEqual(result['records'], records)
        return result

    def refused(self, function, *args):
        with self.assertRaisesRegex(self.j.Refused, '^DIAGNOSTIC_JOURNAL_REFUSED$'):
            function(*args)

    def reject_unchanged(self, event, cfg=None, path=None):
        before = self.raw(path)
        self.refused(self.j.append_event, cfg or self.cfg, event)
        self.assertEqual(self.raw(path), before)

    def child_env(self):
        return {'PATH': '/usr/bin:/bin', 'HOME': self.base, 'TMPDIR': self.base,
                'LC_ALL': 'C', 'PYTHONDONTWRITEBYTECODE': '1',
                'NBP_TEST_CANARY': 'SANITIZED_LOCAL_ONLY'}

    def spawn(self, mode='writer', loops=3):
        process = subprocess.Popen(
            [sys.executable, '-I', '-B', os.path.realpath(__file__), '--child', mode,
             self.cfg['runtime']['private_root'], str(loops)],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            bufsize=0, cwd=self.base, env=self.child_env())

        def cleanup():
            if process.poll() is None:
                process.kill()
            process.communicate(timeout=10)
        self.addCleanup(cleanup)
        return process

    def line(self, process):
        data = bytearray()
        deadline = time.monotonic() + 20
        while not data.endswith(b'\n'):
            remaining = deadline - time.monotonic()
            self.assertGreater(remaining, 0, 'child readiness timed out')
            self.assertTrue(select.select([process.stdout], [], [], remaining)[0])
            block = os.read(process.stdout.fileno(), 1)
            self.assertTrue(block, 'child exited before readiness')
            data.extend(block)
        return bytes(data)

    def test_registry_is_fixed_168_ids(self):
        self.assertIs(type(self.registry.COMMAND_IDS), frozenset)
        self.assertEqual(self.registry.COMMAND_IDS,
                         frozenset('c%03d' % n for n in range(1, 166)) | {'c166', 'c167', 'c168'})

    def test_missing_is_unavailable_without_creation(self):
        self.summary(coverage='unavailable', records=[])
        self.refused(self.j.append_event, self.cfg, start())
        self.assertFalse(os.path.lexists(self.path))

    def test_initialize_header_permissions_and_partial(self):
        self.j.initialize(self.cfg)
        self.summary(coverage='partial', records=[])
        self.assertEqual(stat.S_IMODE(os.stat(self.path).st_mode), 0o600)
        expected = dict(schema=1, kind='header', source_commit='a' * 40, run_id='417', run_attempt=1)
        self.assertEqual(self.raw(), encode(expected))

    def test_multiple_failures_repeated_id_are_retained(self):
        self.j.initialize(self.cfg)
        for index, rc in enumerate((2, 3, -15, 255)):
            ticket = self.j.append_event(self.cfg, start())
            self.assertEqual(ticket, index * 2 + 1)
            self.assertEqual(self.j.append_event(self.cfg, end(ticket, rc)), ticket + 1)
        result = self.summary(coverage='complete')
        self.assertEqual([r['returncode'] for r in result['records'] if r['kind'] == 'end'], [2, 3, -15, 255])
        self.assertEqual(result['unfinished'], [])
        self.assertEqual([r['seq'] for r in result['records']], list(range(1, 9)))

    def test_nested_same_id_tickets_close_independently(self):
        self.j.initialize(self.cfg)
        a = self.j.append_event(self.cfg, start())
        b = self.j.append_event(self.cfg, start('c002'))
        c = self.j.append_event(self.cfg, start())
        self.j.append_event(self.cfg, end(a))
        self.j.append_event(self.cfg, end(c))
        self.assertEqual(self.summary(coverage='partial')['unfinished'], [{'ticket': b, 'command_id': 'c002'}])
        self.j.append_event(self.cfg, end(b, 9, 'c002'))
        self.summary(coverage='complete')

    def test_phase_expected_rejection_is_not_build_success(self):
        self.j.initialize(self.cfg)
        ticket = self.j.append_event(self.cfg, start())
        self.assertEqual(self.j.append_event(self.cfg, phase(ticket)), 2)
        result = self.summary(coverage='partial')
        self.assertEqual(result['records'][1]['verdict'], 'expected-rejection')
        self.assertEqual(result['records'][1]['returncode'], 1)
        self.j.append_event(self.cfg, end(ticket, 1))
        self.summary(coverage='complete')  # Completeness, despite nonzero outcomes.
        self.reject_unchanged(phase(ticket))

    def test_phase_enum_members_are_accepted(self):
        self.j.initialize(self.cfg)
        ticket = self.j.append_event(self.cfg, start())
        for key, values in (('phase_id', self.j.PHASE_IDS), ('variant_id', self.j.VARIANT_IDS),
                            ('verdict', self.j.VERDICTS)):
            for value in sorted(values):
                with self.subTest(key=key, value=value):
                    self.j.append_event(self.cfg, phase(ticket, **{key: value}))
        self.summary(coverage='partial')
        self.j.append_event(self.cfg, end(ticket))
        self.summary(coverage='complete')

    def test_signal_returncode_boundaries(self):
        self.j.initialize(self.cfg)
        for rc in (-255, -15, -9, 0, 255):
            ticket = self.j.append_event(self.cfg, start())
            self.j.append_event(self.cfg, phase(ticket, returncode=rc))
            self.j.append_event(self.cfg, end(ticket, rc))
        self.summary(coverage='complete')

    def test_invalid_events_leave_bytes_unchanged(self):
        self.j.initialize(self.cfg)
        ticket = self.j.append_event(self.cfg, start())
        bad = [None, [], {}, {'kind': True, 'command_id': 'c001'}, start('unknown'),
               start(True), dict(start(), seq=2), dict(start(), ticket=2),
               dict(start(), secret='SANITIZED_CANARY'), end(ticket, command='c002')]
        bad += [end(value) for value in (True, False, 0, -1, 4096, 1.0, '1', None)]
        bad += [end(ticket, value) for value in (True, False, -256, 256, 10**100, 0.0, '0', None)]
        bad += [phase(ticket, **{key: value}) for key, value in
                (('phase_id', 'unknown'), ('variant_id', 'bad-12'), ('verdict', 'success'),
                 ('phase_id', True), ('returncode', 256), ('ticket', True))]
        bad += [dict(phase(ticket), extra=1), {k: v for k, v in phase(ticket).items() if k != 'verdict'}]
        for index, event in enumerate(bad):
            with self.subTest(index=index):
                self.reject_unchanged(event)
        self.j.append_event(self.cfg, end(ticket))
        self.reject_unchanged(end(ticket))
        self.reject_unchanged(phase(ticket))

    def test_initialize_never_resets_existing_file(self):
        self.j.initialize(self.cfg)
        for raw in (self.raw(), b'', b'SANITIZED_CORRUPTION\n'):
            with self.subTest(raw=raw):
                self.put(raw)
                inode = os.stat(self.path).st_ino
                self.refused(self.j.initialize, self.cfg)
                self.assertEqual(self.raw(), raw)
                self.assertEqual(os.stat(self.path).st_ino, inode)

    def test_concurrent_writers_and_snapshot_after_flock(self):
        for count in (2, 4):
            with self.subTest(writers=count):
                self.cfg, self.path = self.fixture(initialize=True)
                fd = os.open(self.path, os.O_RDWR | os.O_APPEND)
                try:
                    fcntl.flock(fd, fcntl.LOCK_EX)
                    children = [self.spawn() for _ in range(count)]
                    for process in children:
                        self.assertEqual(self.line(process), b'LOCK\n')
                        self.assertIsNone(process.poll())
                    # Real waiting contenders have opened the old inode. Advance it
                    # under the real exclusive lock before allowing them to proceed.
                    os.write(fd, encode(dict(start(), seq=1, ticket=1)) + encode(dict(end(1, 7), seq=2)))
                    os.fsync(fd)
                finally:
                    os.close(fd)
                tickets = []
                for process in children:
                    output, errors = process.communicate(timeout=30)
                    self.assertEqual(process.returncode, 0, errors.decode('ascii', 'replace'))
                    self.assertEqual(errors, b'')
                    tickets.extend(json.loads(output))
                result = self.summary(coverage='complete')
                self.assertEqual(len(tickets), count * 3)
                self.assertEqual(len(set(tickets)), count * 3)
                records = result['records']
                self.assertEqual(len(records), count * 6 + 2)
                self.assertEqual([r['seq'] for r in records], list(range(1, len(records) + 1)))
                opened = {r['ticket']: r for r in records if r['kind'] == 'start'}
                closed = {r['ticket']: r for r in records if r['kind'] == 'end'}
                self.assertEqual(set(opened), set(closed))
                self.assertEqual([r['returncode'] for r in records if r['kind'] == 'end'].count(-15), count * 3)

    def test_real_sigterm_leaves_open_ticket_partial(self):
        self.j.initialize(self.cfg)
        process = self.spawn('cancel')
        self.assertEqual(self.line(process), b'OPEN 1\n')
        process.send_signal(signal.SIGTERM)
        output, errors = process.communicate(timeout=10)
        self.assertEqual(process.returncode, -signal.SIGTERM)
        self.assertEqual(output + errors, b'')
        result = self.summary(coverage='partial')
        self.assertEqual(result['unfinished'], [{'ticket': 1, 'command_id': 'c001'}])
        # The API, not the killed writer, can explicitly record cancellation later.
        self.j.append_event(self.cfg, end(1, process.returncode))
        self.summary(coverage='complete')

    def test_import_is_inert_in_sanitized_subprocess(self):
        code = r'''
import importlib.util, os, sys
from unittest import mock
name = sys.argv[1]
root = sys.argv[2]
before = sorted(os.listdir(root))
class NoEnvironment(dict):
    def __getitem__(self, key): raise AssertionError('environment read')
    def get(self, *args): raise AssertionError('environment read')
    def __iter__(self): raise AssertionError('environment read')
    def __contains__(self, key): raise AssertionError('environment read')
    def keys(self): raise AssertionError('environment read')
def audit(event, args):
    if event.startswith(('socket.', 'subprocess.')):
        raise AssertionError('network/process use during import')
    if event == 'open' and isinstance(args[2], int) and args[2] & (os.O_WRONLY | os.O_RDWR | os.O_CREAT | os.O_TRUNC | os.O_APPEND):
        raise AssertionError('write during import')
sys.addaudithook(audit)
with mock.patch.object(os, 'environ', NoEnvironment()):
    for i, path in enumerate(sys.argv[1:2] + sys.argv[3:]):
        spec = importlib.util.spec_from_file_location('inert_' + str(i), path)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
assert before == sorted(os.listdir(root))
assert 'nbp_diagnostic_journal' not in sys.modules
assert 'nbp_diagnostic_registry' not in sys.modules
print('INERT')
'''
        directory = os.path.dirname(os.path.realpath(__file__))
        result = subprocess.run(
            [sys.executable, '-I', '-B', '-c', code, os.path.realpath(__file__), self.base,
             os.path.join(directory, 'nbp_diagnostic_journal.py'),
             os.path.join(directory, 'nbp_diagnostic_registry.py')],
            cwd=self.base, env=self.child_env(), capture_output=True, timeout=20)
        self.assertEqual(result.returncode, 0, result.stderr.decode('ascii', 'replace'))
        self.assertEqual(result.stdout, b'INERT\n')
        self.assertEqual(result.stderr, b'')

    def test_corruption_retains_only_validated_prefix(self):
        self.j.initialize(self.cfg)
        ticket = self.j.append_event(self.cfg, start())
        self.j.append_event(self.cfg, end(ticket))
        prefix = self.raw()
        safe = self.summary()['records']
        invalids = [b'\xff\n', b'{}\n', b'{"kind":"start"', b'\n',
                    b'{"kind":"start","kind":"end"}\n', b'{"x":NaN}\n',
                    encode(dict(start('unknown'), seq=3, ticket=3)),
                    encode(dict(start(), seq=True, ticket=3)),
                    encode(dict(start(), seq=4, ticket=4)),
                    encode(dict(start(), seq=3, ticket=True)),
                    encode(dict(start(), seq=3, ticket=3, extra=1)),
                    encode(dict(end(1), seq=3))]
        later = encode(dict(start(), seq=3, ticket=3))
        for index, suffix in enumerate(invalids):
            with self.subTest(index=index):
                self.put(prefix + suffix + later)
                self.summary(coverage='unavailable', records=safe)
                self.reject_unchanged(start())
        self.put(prefix + b'{')
        self.summary(coverage='unavailable', records=safe)

    def test_duplicate_keys_and_noncanonical_json_are_rejected(self):
        self.j.initialize(self.cfg)
        header = self.raw()
        record = dict(start(), seq=1, ticket=1)
        canonical = encode(record)
        variants = [canonical.replace(b'"seq":1', b'"seq":1,"seq":1'),
                    json.dumps(record).encode('ascii') + b'\n',
                    canonical[:-1] + b'\r\n', b' ' + canonical,
                    canonical.replace(b'c001', b'\\u0063001'),
                    canonical.replace(b'"seq":1', b'"seq":1.0'),
                    canonical.replace(b'"seq":1', b'"seq":1e0')]
        for index, variant in enumerate(variants):
            with self.subTest(index=index):
                self.put(header + variant)
                self.summary(coverage='unavailable', records=[])
                self.reject_unchanged(start())

    def test_bad_header_never_exposes_records(self):
        self.j.initialize(self.cfg)
        good = self.raw()
        header = json.loads(good)
        variants = [good.replace(b'"schema":1', b'"schema":1,"schema":1'),
                    encode(dict(header, schema=True)), encode(dict(header, run_attempt=True)),
                    encode(dict(header, source_commit='b' * 40)),
                    encode(dict(header, run_id='418')), encode(dict(header, extra=1)),
                    json.dumps(header).encode('ascii') + b'\n', b'', good[:-1]]
        for index, variant in enumerate(variants):
            with self.subTest(index=index):
                self.put(variant + encode(dict(start(), seq=1, ticket=1)))
                self.summary(coverage='unavailable', records=[])
                self.reject_unchanged(start())

    def test_corrupt_phase_keeps_open_safe_ticket(self):
        self.j.initialize(self.cfg)
        ticket = self.j.append_event(self.cfg, start())
        raw = self.raw()
        records = self.summary()['records']
        for changes in ({'variant_id': 'bad-12'}, {'verdict': 'mutation-passed'},
                        {'returncode': True}, {'returncode': -256}, {'ticket': 2},
                        {'phase_id': 'fake'}, {'extra': 1}):
            with self.subTest(changes=changes):
                self.put(raw + encode(dict(phase(ticket, **changes), seq=2)))
                result = self.summary(coverage='unavailable', records=records)
                self.assertEqual(result['unfinished'], [{'ticket': 1, 'command_id': 'c001'}])

    def test_invalid_cfg_and_binding_are_refused(self):
        self.j.initialize(self.cfg)
        variants = []
        for section, key, value in (
            ('source', 'commit', 'A' * 40), ('source', 'commit', 'a' * 39),
            ('source', 'commit', True), ('runtime', 'run_id', 417),
            ('runtime', 'run_id', '0'), ('runtime', 'run_id', '0417'),
            ('runtime', 'run_id', '1' * 21), ('runtime', 'run_attempt', True),
            ('runtime', 'run_attempt', 0), ('runtime', 'run_attempt', 2),
            ('runtime', 'private_root', self.base + '/./private-1'),
            ('runtime', 'private_root', 'relative'),
            ('runtime', 'private_root', '//' + self.base.lstrip('/')),
            ('runtime', 'private_root', self.base + '/\x00'),
            ('runtime', 'private_root', '/' + 'x' * 4096),
            ('runtime', 'source_root', self.cfg['runtime']['private_root']),
            ('runtime', 'source_root', self.base),
            ('runtime', 'source_root', self.cfg['runtime']['private_root'] + '-sibling/src')):
            cfg = {k: dict(v) for k, v in self.cfg.items()}
            cfg[section][key] = value
            variants.append(cfg)
        variants += [None, [], {}, {'source': [], 'runtime': {}},
                     {'source': {}, 'runtime': {}}]
        before = self.raw()
        for index, cfg in enumerate(variants):
            with self.subTest(index=index):
                result = self.j.load_summary(cfg)
                self.assertEqual(result['coverage'], 'unavailable')
                self.assertEqual(result['records'], [])
                self.refused(self.j.append_event, cfg, start())
                self.refused(self.j.initialize, cfg)
                self.assertEqual(self.raw(), before)
        for section, key, value in (('source', 'commit', 'b' * 40), ('runtime', 'run_id', '418')):
            cfg = {k: dict(v) for k, v in self.cfg.items()}
            cfg[section][key] = value
            self.summary(cfg, 'unavailable', [])
            self.reject_unchanged(start(), cfg)

    def test_private_and_source_modes_are_enforced(self):
        self.j.initialize(self.cfg)
        for key, mode, restore in (('private_root', 0o755, 0o700),
                                   ('private_root', 0o770, 0o700),
                                   ('source_root', 0o777, 0o755),
                                   ('source_root', 0o775, 0o755)):
            with self.subTest(key=key, mode=oct(mode)):
                path = self.cfg['runtime'][key]
                os.chmod(path, mode)
                try:
                    self.summary(coverage='unavailable', records=[])
                    self.reject_unchanged(start())
                finally:
                    os.chmod(path, restore)

    def test_wrong_file_modes_are_unavailable_and_unchanged(self):
        self.j.initialize(self.cfg)
        self.j.append_event(self.cfg, start())
        for mode in (0o644, 0o660, 0o400, 0o700, 0o1600):
            with self.subTest(mode=oct(mode)):
                os.chmod(self.path, mode)
                try:
                    self.summary(coverage='unavailable', records=[])
                    self.reject_unchanged(start())
                finally:
                    os.chmod(self.path, 0o600)

    def test_wrong_owner_if_permitted(self):
        self.j.initialize(self.cfg)
        uid = os.geteuid()
        wrong = 65534 if uid != 65534 else 65533
        for path in (self.path, self.cfg['runtime']['private_root'], self.cfg['runtime']['source_root']):
            with self.subTest(target=os.path.basename(path)):
                try:
                    os.chown(path, wrong, -1)
                except PermissionError:
                    self.skipTest('OS denies local fixture chown; ownership case not run')
                try:
                    self.summary(coverage='unavailable', records=[])
                    self.refused(self.j.append_event, self.cfg, start())
                finally:
                    os.chown(path, uid, -1)

    def test_symlink_journal_is_unsafe_even_when_target_safe(self):
        self.j.initialize(self.cfg)
        self.j.append_event(self.cfg, start())
        other = os.path.join(self.base, 'safe-target')
        os.rename(self.path, other)
        os.symlink(other, self.path)
        before = self.raw(other)
        self.summary(coverage='unavailable', records=[])
        self.refused(self.j.initialize, self.cfg)
        self.refused(self.j.append_event, self.cfg, start())
        self.assertEqual(self.raw(other), before)
        self.assertTrue(os.path.islink(self.path))

    def test_symlink_private_or_source_directory_is_refused(self):
        for key in ('private_root', 'source_root'):
            with self.subTest(key=key):
                cfg, path = self.fixture(initialize=True)
                original = cfg['runtime'][key]
                renamed = original + '-original'
                os.rename(original, renamed)
                os.symlink(renamed, original)
                self.summary(cfg, 'unavailable', [])
                self.refused(self.j.initialize, cfg)
                self.refused(self.j.append_event, cfg, start())
                self.assertTrue(os.path.islink(original))

    def test_hardlinked_journal_is_refused(self):
        self.j.initialize(self.cfg)
        self.j.append_event(self.cfg, start())
        alias = os.path.join(self.base, 'hardlink')
        os.link(self.path, alias)
        self.summary(coverage='unavailable', records=[])
        self.reject_unchanged(start())
        self.refused(self.j.initialize, self.cfg)
        self.assertEqual(os.stat(self.path).st_nlink, 2)
        self.assertEqual(self.raw(alias), self.raw())

    def test_fifo_and_directory_are_refused_without_blocking(self):
        for kind in ('fifo', 'directory'):
            with self.subTest(kind=kind):
                cfg, path = self.fixture()
                if kind == 'fifo':
                    os.mkfifo(path, 0o600)
                else:
                    os.mkdir(path, 0o700)
                began = time.monotonic()
                self.summary(cfg, 'unavailable', [])
                self.refused(self.j.append_event, cfg, start())
                self.refused(self.j.initialize, cfg)
                self.assertLess(time.monotonic() - began, 5)
                self.assertTrue(os.path.lexists(path))

    def test_real_rename_races_discard_even_safe_prefix(self):
        for target in ('file', 'source_root', 'private_root'):
            with self.subTest(target=target):
                cfg, path = self.fixture(initialize=True)
                self.j.append_event(cfg, start())
                original_bytes = self.raw(path)
                real_read = os.read
                fired = False

                def raced(fd, amount):
                    nonlocal fired
                    block = real_read(fd, amount)
                    if block and not fired:
                        fired = True
                        original = path if target == 'file' else cfg['runtime'][target]
                        os.rename(original, original + '-moved')
                        if target == 'file':
                            self.put(original_bytes, path)
                        else:
                            os.mkdir(original, 0o700 if target == 'private_root' else 0o755)
                            if target == 'private_root':
                                os.mkdir(os.path.join(original, 'src'), 0o755)
                                self.put(original_bytes, path)
                    return block

                with mock.patch.object(self.j.os, 'read', side_effect=raced):
                    self.summary(cfg, 'unavailable', [])
                self.assertTrue(fired)
                self.assertEqual(self.raw(path), original_bytes)

    def test_file_replaced_at_flock_is_refused(self):
        self.j.initialize(self.cfg)
        raw = self.raw()
        real_flock = fcntl.flock
        fired = False

        def raced(fd, operation):
            nonlocal fired
            real_flock(fd, operation)
            if not fired:
                fired = True
                os.rename(self.path, self.path + '-moved')
                self.put(raw)

        with mock.patch.object(self.j.fcntl, 'flock', side_effect=raced):
            self.refused(self.j.append_event, self.cfg, start())
        self.assertTrue(fired)
        self.assertEqual(self.raw(), raw)
        self.assertEqual(self.raw(self.path + '-moved'), raw)

    def test_inplace_mutation_during_read_is_unavailable(self):
        self.j.initialize(self.cfg)
        self.j.append_event(self.cfg, start())
        real_read = os.read
        fired = False

        def raced(fd, amount):
            nonlocal fired
            block = real_read(fd, amount)
            if block and not fired:
                fired = True
                with open(self.path, 'ab') as stream:
                    stream.write(b'SANITIZED_RACE\n')
            return block

        with mock.patch.object(self.j.os, 'read', side_effect=raced):
            self.summary(coverage='unavailable', records=[])
        self.assertTrue(fired)
        self.reject_unchanged(start())

    def test_actual_record_limit_and_overlimit_prefix(self):
        self.assertEqual((self.j.MAX_RECORDS, self.j.MAX_SEQ, self.j.MAX_BYTES), (4096, 4095, 2097152))
        self.j.initialize(self.cfg)
        raw = self.raw() + encode(dict(start(), seq=1, ticket=1))
        raw += b''.join(encode(dict(phase(1), seq=n)) for n in range(2, 4095))
        raw += encode(dict(end(1), seq=4095))
        self.put(raw)
        result = self.summary(coverage='complete')
        self.assertEqual(len(result['records']), 4095)
        self.reject_unchanged(start())
        self.put(raw + encode(dict(start(), seq=4096, ticket=4096)))
        result = self.summary(coverage='unavailable')
        self.assertEqual(len(result['records']), 4095)
        self.reject_unchanged(start())

    def test_actual_byte_limit_and_append_boundary(self):
        self.j.initialize(self.cfg)
        header = self.raw()
        self.put(header + b'x' * (self.j.MAX_BYTES - len(header)))
        self.summary(coverage='unavailable', records=[])
        self.reject_unchanged(start())
        self.put(self.raw() + b'x')
        self.summary(coverage='unavailable', records=[])
        self.reject_unchanged(start())
        self.put(header)
        threshold = len(header) + len(encode(dict(start(), seq=1, ticket=1)))
        with mock.patch.object(self.j, 'MAX_BYTES', threshold - 1):
            self.reject_unchanged(start())
        with mock.patch.object(self.j, 'MAX_BYTES', threshold):
            self.assertEqual(self.j.append_event(self.cfg, start()), 1)
            self.summary(coverage='partial')
            self.reject_unchanged(end(1))

    def test_short_os_write_retries_without_losing_bytes(self):
        self.j.initialize(self.cfg)
        real_write = os.write
        calls = []

        def short(fd, data):
            calls.append(len(data))
            return real_write(fd, data[:3])

        with mock.patch.object(self.j.os, 'write', side_effect=short):
            ticket = self.j.append_event(self.cfg, start())
        self.assertGreater(len(calls), 1)
        self.assertEqual(ticket, 1)
        self.summary(coverage='partial')
        self.j.append_event(self.cfg, end(ticket))
        self.summary(coverage='complete')

    def test_zero_and_boolean_os_write_counts_are_refused(self):
        self.j.initialize(self.cfg)
        for value in (0, False, True, -1, None):
            with self.subTest(value=value):
                before = self.raw()
                with mock.patch.object(self.j.os, 'write', return_value=value):
                    self.refused(self.j.append_event, self.cfg, start())
                self.assertEqual(self.raw(), before)
                self.summary(coverage='partial', records=[])

    def test_partial_end_write_error_preserves_open_prefix(self):
        for fault in (OSError(errno.ENOSPC, 'SANITIZED_FAULT'), InterruptedError(errno.EINTR, 'SANITIZED_FAULT')):
            with self.subTest(fault=type(fault).__name__):
                cfg, path = self.fixture(initialize=True)
                self.j.append_event(cfg, start())
                before = self.raw(path)
                records = self.summary(cfg)['records']
                real_write = os.write
                calls = 0

                def interrupted(fd, data):
                    nonlocal calls
                    calls += 1
                    if calls == 1:
                        return real_write(fd, data[:7])
                    raise fault

                with mock.patch.object(self.j.os, 'write', side_effect=interrupted):
                    self.refused(self.j.append_event, cfg, end(1))
                result = self.summary(cfg, 'unavailable', records)
                self.assertEqual(result['unfinished'], [{'ticket': 1, 'command_id': 'c001'}])
                self.assertEqual(len(self.raw(path)), len(before) + 7)
                self.reject_unchanged(end(1), cfg, path)
                self.refused(self.j.initialize, cfg)

    def test_keyboard_interrupt_during_write_releases_lock(self):
        self.j.initialize(self.cfg)
        self.j.append_event(self.cfg, start())
        before = self.raw()
        real_write = os.write
        calls = 0

        def cancel(fd, data):
            nonlocal calls
            calls += 1
            if calls == 1:
                return real_write(fd, data[:5])
            raise KeyboardInterrupt('SANITIZED_CANCEL')

        with mock.patch.object(self.j.os, 'write', side_effect=cancel):
            with self.assertRaises(KeyboardInterrupt):
                self.j.append_event(self.cfg, end(1))
        self.assertEqual(len(self.raw()), len(before) + 5)
        self.summary(coverage='unavailable')
        fd = os.open(self.path, os.O_RDWR)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        finally:
            os.close(fd)

    def test_interrupted_initial_header_cannot_be_reset(self):
        real_write = os.write
        calls = 0

        def partial(fd, data):
            nonlocal calls
            calls += 1
            if calls == 1:
                return real_write(fd, data[:11])
            raise OSError(errno.EIO, 'SANITIZED_FAULT')

        with mock.patch.object(self.j.os, 'write', side_effect=partial):
            self.refused(self.j.initialize, self.cfg)
        self.assertEqual(len(self.raw()), 11)
        self.summary(coverage='unavailable', records=[])
        self.refused(self.j.initialize, self.cfg)
        self.assertEqual(len(self.raw()), 11)

    def test_start_fsync_error_is_refused_and_stays_partial(self):
        self.j.initialize(self.cfg)
        with mock.patch.object(self.j.os, 'fsync', side_effect=OSError(errno.EIO, 'SANITIZED_FAULT')):
            self.refused(self.j.append_event, self.cfg, start())
        result = self.summary(coverage='partial')
        self.assertEqual(len(result['records']), 1)
        self.assertEqual(result['unfinished'], [{'ticket': 1, 'command_id': 'c001'}])
        self.refused(self.j.initialize, self.cfg)

    def test_initial_fsync_failure_never_claims_complete(self):
        with mock.patch.object(self.j.os, 'fsync', side_effect=OSError(errno.EIO, 'SANITIZED_FAULT')):
            self.refused(self.j.initialize, self.cfg)
        self.summary(coverage='partial', records=[])
        self.refused(self.j.initialize, self.cfg)

    def test_fsync_interruption_after_truncation_is_not_complete(self):
        self.j.initialize(self.cfg)
        self.j.append_event(self.cfg, start())
        records = self.summary()['records']

        def interrupted(fd):
            os.ftruncate(fd, os.fstat(fd).st_size - 1)
            raise InterruptedError(errno.EINTR, 'SANITIZED_FAULT')

        with mock.patch.object(self.j.os, 'fsync', side_effect=interrupted):
            self.refused(self.j.append_event, self.cfg, end(1))
        result = self.summary(coverage='unavailable', records=records)
        self.assertEqual(result['unfinished'], [{'ticket': 1, 'command_id': 'c001'}])
        self.reject_unchanged(end(1))

    def test_full_end_fsync_error_is_not_a_durability_receipt(self):
        self.j.initialize(self.cfg)
        self.j.append_event(self.cfg, start())
        with mock.patch.object(self.j.os, 'fsync', side_effect=OSError(errno.EIO, 'SANITIZED_FAULT')):
            self.refused(self.j.append_event, self.cfg, end(1, 9))
        # A fully written balanced file is content-complete, NOT proof that fsync
        # succeeded. Keep this distinction explicit rather than claim durability.
        result = self.summary(coverage='complete')
        self.assertEqual(result['records'][-1]['returncode'], 9)
        self.assertEqual(result['unfinished'], [])


if __name__ == '__main__':
    if len(sys.argv) == 5 and sys.argv[1] == '--child':
        child_main(sys.argv[2], sys.argv[3], int(sys.argv[4]))
    else:
        unittest.main()
