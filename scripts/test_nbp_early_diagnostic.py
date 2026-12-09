#!/usr/bin/env python3
"""Offline safety specifications. No real process, network, journal or build.

Authored for parent-controlled serial execution; not executed by the author.
"""
import ast
import contextlib
import io
from pathlib import Path
import subprocess
import unittest
from unittest import mock

import nbp_early_diagnostic as early

SECRET = '/private/canary/token?argv=DO_NOT_LEAK'
FIELDS = {'schema', 'source', 'coverage', 'state', 'point', 'kind', 'exit_code',
          'errno', 'completed', 'unfinished'}


def line(name, state='begin', kind='none', code='none', number='none'):
    return ('NBP_EARLY phase=' + name + ' state=' + state + ' kind=' + kind +
            ' exit_code=' + str(code) + ' errno=' + str(number))


def prefix(count):
    return [line(p, state) for p in early.PHASES[:count] for state in ('begin', 'pass')]


def parse(rows):
    result = early.EarlyTrace()
    for row in rows:
        assert result.feed(row) is None
    return result


class EmitTests(unittest.TestCase):
    def capture(self, exc=None, name='entry.host', enabled=True):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            if exc is None:
                with early.phase(name, enabled=enabled):
                    pass
            else:
                with self.assertRaises(BaseException) as raised:
                    with early.phase(name, enabled=enabled):
                        raise exc
                self.assertIs(raised.exception, exc)
        self.assertEqual(out.getvalue(), '')
        self.assertNotIn(SECRET, err.getvalue())
        return err.getvalue().splitlines()

    def test_begin_and_pass_are_canonical(self):
        self.assertEqual(self.capture(), [line('entry.host'), line('entry.host', 'pass')])

    def test_fixed_categories_and_exact_original_exception(self):
        class Cancelled(BaseException):
            pass
        cases = ((ValueError(SECRET), 'validation_refused', None, None),
                 (KeyboardInterrupt(SECRET), 'cancelled', None, None),
                 (Cancelled(SECRET), 'cancelled', None, None),
                 (subprocess.CalledProcessError(-9, [SECRET], SECRET, SECRET),
                  'command_failed', -9, None),
                 (OSError(13, SECRET, SECRET), 'os_error', None, 13),
                 (SystemExit(-7), 'process_exit', -7, None),
                 (RuntimeError(SECRET), 'unexpected_error', None, None))
        for exc, kind, code, number in cases:
            with self.subTest(kind=kind):
                value = parse(self.capture(exc)).summary()
                self.assertEqual(value['kind'], kind)
                self.assertEqual(value['exit_code'], code)
                self.assertEqual(value['errno'], number)
                self.assertEqual(value['coverage'], 'complete')
                self.assertEqual(value['state'], 'failed')

    def test_exit_numeric_limits_and_bool_refused(self):
        for code in (-255, -1, 1, 255):
            for exc in (SystemExit(code), subprocess.CalledProcessError(code, [SECRET])):
                self.assertEqual(parse(self.capture(exc)).summary()['exit_code'], code)
        for code in (-256, 0, 256, True, False, 1.0, SECRET, None):
            for exc in (SystemExit(code), subprocess.CalledProcessError(code, [SECRET])):
                value = parse(self.capture(exc)).summary()
                self.assertEqual(value['kind'], 'unexpected_error')
                self.assertIsNone(value['exit_code'])

    def test_errno_numeric_limits_and_bool_refused(self):
        for number in (1, 4095):
            self.assertEqual(parse(self.capture(OSError(number, SECRET))).summary()['errno'], number)
        for number in (0, -1, 4096, True, False, 1.0, SECRET, None):
            exc = OSError(SECRET)
            exc.errno = number
            value = parse(self.capture(exc)).summary()
            self.assertEqual(value['kind'], 'unexpected_error')
            self.assertIsNone(value['errno'])

    def test_disabled_or_unknown_phase_never_skips_body(self):
        for name, enabled in (('entry.host', False), ('entry.host', 1),
                              (SECRET, True), (None, True), (True, True)):
            self.assertEqual(self.capture(name=name, enabled=enabled), [])
            self.assertEqual(self.capture(ValueError(SECRET), name, enabled), [])

    def test_exception_string_and_repr_are_not_evaluated(self):
        class Poison(ValueError):
            def __str__(self):
                raise AssertionError('string access')
            def __repr__(self):
                raise AssertionError('repr access')
        self.assertEqual(parse(self.capture(Poison())).summary()['kind'], 'validation_refused')

    def test_stderr_failure_never_replaces_body_or_original_exception(self):
        class Broken:
            def write(self, _):
                raise OSError(5, SECRET)
            def flush(self):
                raise OSError(5, SECRET)
        observed = []
        exc = KeyboardInterrupt(SECRET)
        with mock.patch.object(early.sys, 'stderr', Broken()):
            with early.phase('entry.host'):
                observed.append(True)
            with self.assertRaises(KeyboardInterrupt) as raised:
                with early.phase('entry.host'):
                    raise exc
        self.assertEqual(observed, [True])
        self.assertIs(raised.exception, exc)


class TraceTests(unittest.TestCase):
    def test_fixed_empty_schema_and_nonmarkers(self):
        value = parse(['START private text ' + SECRET, 'NBP_FAILURE kind=anything', '']).summary()
        self.assertEqual(set(value), FIELDS)
        self.assertEqual(value, dict(schema=1, source='private_log_derived',
            coverage='unavailable', state='unavailable', point=None, kind=None,
            exit_code=None, errno=None, completed=0, unfinished=None))

    def test_ordered_complete_and_bounded_summary(self):
        import json
        value = parse(prefix(len(early.PHASES))).summary()
        self.assertEqual(value['coverage'], 'complete')
        self.assertEqual(value['state'], 'passed')
        self.assertEqual(value['completed'], 10)
        self.assertEqual(value['point'], 'driver.verify_host')
        self.assertLess(len(json.dumps(value)), 512)
        self.assertNotIn(SECRET, json.dumps(value))

    def test_every_interrupted_prefix_is_partial(self):
        rows = prefix(len(early.PHASES))
        for n in range(1, len(rows)):
            with self.subTest(length=n):
                value = parse(rows[:n]).summary()
                self.assertEqual(value['coverage'], 'partial')
                self.assertEqual(value['state'], 'partial')
                self.assertEqual(value['completed'], n // 2)
                self.assertEqual(value['unfinished'], early.PHASES[n // 2] if n % 2 else None)

    def test_every_phase_failure_has_exact_point(self):
        for index, name in enumerate(early.PHASES):
            value = parse(prefix(index) + [line(name), line(name, 'fail', 'process_exit', -9)]).summary()
            self.assertEqual(value['point'], name)
            self.assertEqual(value['completed'], index)
            self.assertEqual(value['exit_code'], -9)
            self.assertEqual(value['state'], 'failed')
            self.assertIsNone(value['unfinished'])

    def test_malformed_reserved_prefixes_irreversibly_fail_closed(self):
        good = line('entry.host')
        bad = [good + '\n', good + '\r', good + ' extra=' + SECRET,
               good.replace('entry.host', SECRET), 'NBP_EARLY_OTHER arbitrary',
               ' ' + good, '\x1b[0m' + good, 'noise ' + good,
               good.replace('begin', 'unknown'), good.replace('kind=none', 'kind=' + SECRET),
               'NBP_EARLY ' + 'x' * 1024, good.replace(' ', '  ', 1),
               good.replace('errno=none', 'errno=0'), good.replace('exit_code=none', 'exit_code=True')]
        for row in bad:
            with self.subTest(row=bad.index(row)):
                value = parse([row] + prefix(10)).summary()
                self.assertEqual(value['coverage'], 'unavailable')
                self.assertEqual(value['completed'], 0)
                self.assertNotIn(SECRET, str(value))

    def test_malformed_failure_numbers_and_field_combinations(self):
        for code in ('0', '-0', '+1', '01', '-01', '-256', '256', 'True', '1.0', 'none'):
            value = parse([line('entry.host'), line('entry.host', 'fail', 'process_exit', code)]).summary()
            self.assertEqual(value['coverage'], 'unavailable')
        for number in ('0', '-1', '4096', '01', 'True', 'none'):
            value = parse([line('entry.host'), line('entry.host', 'fail', 'os_error', number=number)]).summary()
            self.assertEqual(value['coverage'], 'unavailable')
        for row in (line('entry.host', 'pass', 'cancelled'),
                    line('entry.host', 'fail', 'none'),
                    line('entry.host', 'fail', 'validation_refused', 2),
                    line('entry.host', 'fail', 'process_exit', 2, 13),
                    line('entry.host', 'fail', 'os_error', 2, 13)):
            self.assertEqual(parse([line('entry.host'), row]).summary()['coverage'], 'unavailable')

    def test_reordering_missing_begin_duplicate_and_driver_only_refused(self):
        for rows in ([line('entry.host', 'pass')], [line('driver.host')],
                     [line('entry.host'), line('entry.context')],
                     [line('entry.host'), line('entry.host')],
                     prefix(1) + [line('entry.host')],
                     [line('entry.host'), line('entry.context', 'fail', 'cancelled')]):
            value = parse(rows + prefix(10)).summary()
            self.assertEqual(value['coverage'], 'unavailable')
            self.assertEqual(value['state'], 'unavailable')

    def test_failure_cannot_be_overwritten_by_later_fake_success(self):
        value = parse([line('entry.host'), line('entry.host', 'fail', 'process_exit', -9)] + prefix(10)).summary()
        self.assertEqual(value['coverage'], 'unavailable')
        self.assertEqual(value['point'], 'entry.host')
        self.assertEqual(value['kind'], 'process_exit')
        self.assertEqual(value['exit_code'], -9)
        self.assertEqual(value['completed'], 0)

    def test_complete_cannot_be_overwritten_by_later_fake_failure(self):
        value = parse(prefix(10) + [line('entry.host'), line('entry.host', 'fail', 'cancelled')]).summary()
        self.assertEqual(value['coverage'], 'unavailable')
        self.assertEqual(value['completed'], 10)
        self.assertEqual(value['point'], 'driver.verify_host')
        self.assertIsNone(value['kind'])

    def test_free_text_does_not_override_failure_or_mean_approval(self):
        rows = [line('entry.host'), SECRET, line('entry.host', 'fail', 'cancelled'), SECRET]
        value = parse(rows).summary()
        self.assertEqual(value['state'], 'failed')
        self.assertEqual(value['source'], 'private_log_derived')
        self.assertNotIn(SECRET, str(value))

    def test_summary_is_a_copy_and_bad_types_fail_closed(self):
        trace = parse(prefix(1))
        trace.summary()['completed'] = 10
        self.assertEqual(trace.summary()['completed'], 1)
        for bad in (None, b'NBP_EARLY', True, 1):
            self.assertEqual(parse([bad] + prefix(10)).summary()['coverage'], 'unavailable')


class EntryDriverTests(unittest.TestCase):
    def invoke(self, failed=None, exc=None):
        import os
        from types import SimpleNamespace
        import cm406_driver as driver
        import nbp_private_entry as entry
        import nbp_ci_context as ci
        import nbp_diagnostic_journal as journal
        import verify_gecko_build_inputs_20261205 as exact
        import gecko_compat_ipa_profile as profile

        class StopAfterHost(BaseException):
            pass
        seen = []
        sha = 'a' * 40
        def gate(name, value=None):
            seen.append(name)
            if name == failed:
                raise exc
            return value
        host_count = 0
        auth_count = 0
        def system():
            nonlocal host_count
            host_count += 1
            return gate('entry.host' if host_count == 1 else 'driver.host', 'Darwin')
        def authorize(root, env, head):
            nonlocal auth_count
            self.assertEqual(head, sha)
            auth_count += 1
            return gate('entry.authorize' if auth_count == 1 else 'driver.authorize')
        ctx = SimpleNamespace(cfg={'source': {'commit': sha}}, authorize=authorize,
                              verify_host=lambda env: gate('driver.verify_host'),
                              complete=mock.Mock(), work=mock.Mock())
        env = {driver.TOKEN: SECRET, driver.APPROVE: 'static-only:' + sha,
               'MINIS_GECKO_COMPAT_BUILD': '1', 'MINIS_GECKO_COMPAT_APPROVAL': 'build:' + sha}
        out, err = io.StringIO(), io.StringIO()
        patches = (
            mock.patch.dict(os.environ, env, clear=True),
            mock.patch.object(entry.platform, 'system', side_effect=system),
            mock.patch.object(entry.platform, 'machine', return_value='x86_64'),
            mock.patch.object(ci, 'from_environment', side_effect=lambda *a: gate('entry.context', ctx)),
            mock.patch.object(ci, 'git', side_effect=lambda *a: gate('driver.head', sha)),
            mock.patch.object(exact, 'verify', side_effect=lambda *a: gate('driver.exact_input')),
            mock.patch.object(journal, 'initialize', side_effect=lambda cfg: gate('driver.journal_initialize')),
            mock.patch.object(ci, 'build_environment', side_effect=lambda e: gate('driver.environment', e)),
            mock.patch.object(profile, 'enabled', return_value=True),
            mock.patch.object(driver.subprocess, 'check_output', return_value='Xcode 26.0.1\nBuild version 17A400\n'),
            mock.patch.object(driver.subprocess, 'run', side_effect=AssertionError('real process forbidden')),
            mock.patch.object(driver.subprocess, 'Popen', side_effect=AssertionError('real process forbidden')),
            mock.patch.object(driver.Path, 'home', side_effect=StopAfterHost()),
            mock.patch.object(driver, 'run', side_effect=AssertionError('build step forbidden')),
        )
        with contextlib.ExitStack() as stack:
            for patch in patches:
                stack.enter_context(patch)
            stack.enter_context(contextlib.redirect_stdout(out))
            stack.enter_context(contextlib.redirect_stderr(err))
            with self.assertRaises(BaseException) as raised:
                entry.main()
        ctx.complete.assert_not_called()
        ctx.work.assert_not_called()
        self.assertEqual(out.getvalue(), '')
        self.assertNotIn(SECRET, err.getvalue())
        rows = [row for row in err.getvalue().splitlines() if row.startswith('NBP_EARLY')]
        return parse(rows).summary(), seen, raised.exception, err.getvalue()

    def test_exact_order_and_complete_early_does_not_mean_build_success(self):
        value, seen, exc, _ = self.invoke()
        self.assertEqual(seen, list(early.PHASES))
        self.assertEqual(value['state'], 'passed')
        self.assertIsInstance(exc, SystemExit)
        self.assertEqual(exc.code, 1)

    def test_each_early_gate_stops_next_gate_preserving_entry_exit_semantics(self):
        for index, name in enumerate(early.PHASES):
            for exc, kind, code in ((ValueError(SECRET), 'validation_refused', 1),
                                    (KeyboardInterrupt(SECRET), 'cancelled', 130),
                                    (SystemExit(9), 'process_exit', 9)):
                with self.subTest(point=name, kind=kind):
                    value, seen, caught, text = self.invoke(name, exc)
                    self.assertEqual(seen, list(early.PHASES[:index + 1]))
                    self.assertEqual(value['state'], 'failed')
                    self.assertEqual(value['point'], name)
                    self.assertEqual(value['kind'], kind)
                    self.assertEqual(value['completed'], index)
                    if index < 3:
                        self.assertIs(caught, exc)
                        self.assertNotIn('NBP_FAILURE', text)
                    else:
                        self.assertIsInstance(caught, SystemExit)
                        self.assertEqual(caught.code, code)
                        self.assertIn('NBP_FAILURE no_retry=true stage=preflight kind=', text)

    def test_default_driver_producer_has_no_early_markers_or_journal(self):
        import cm406_driver as driver
        import nbp_diagnostic_journal as journal
        err = io.StringIO()
        with mock.patch.object(driver.platform, 'system', return_value='Linux'), \
                mock.patch.object(journal, 'initialize') as initialize, \
                contextlib.redirect_stderr(err), self.assertRaises(ValueError):
            driver.main()
        self.assertEqual(err.getvalue(), '')
        initialize.assert_not_called()


class StaticBoundaryTests(unittest.TestCase):
    def test_diagnostic_has_only_stdlib_imports_and_no_environment_or_file_io(self):
        tree = ast.parse(Path(early.__file__).read_text())
        imports = set()
        forbidden = {'open', 'exec', 'eval', 'getenv', 'initialize', 'append_event',
                     'run', 'Popen', 'check_output', 'write_text', 'write_bytes'}
        for node in ast.walk(tree):
            if isinstance(node, ast.Import):
                imports.update(alias.name for alias in node.names)
            if isinstance(node, ast.ImportFrom):
                imports.add(node.module)
            if isinstance(node, ast.Attribute):
                self.assertNotEqual(node.attr, 'environ')
            if isinstance(node, ast.Call):
                name = node.func.id if isinstance(node.func, ast.Name) else (
                    node.func.attr if isinstance(node.func, ast.Attribute) else '')
                self.assertNotIn(name, forbidden)
                if name == 'print':
                    self.assertTrue(any(k.arg == 'file' and isinstance(k.value, ast.Attribute)
                                        and k.value.attr == 'stderr' for k in node.keywords))
        self.assertEqual(imports, {'contextlib', 're', 'subprocess', 'sys'})

    def test_old_failure_format_and_negative_exit_policy_not_changed(self):
        import cm406_driver as driver
        with mock.patch.object(driver, 'FAILED_STAGE', None):
            self.assertEqual(driver.failure_line(subprocess.CalledProcessError(17, [SECRET])),
                'NBP_FAILURE no_retry=true stage=preflight kind=command_failed exit_code=17')
            self.assertEqual(driver.failure_line(subprocess.CalledProcessError(-9, [SECRET])),
                'NBP_FAILURE no_retry=true stage=preflight kind=unexpected_error')
            self.assertEqual(driver.failure_line(SystemExit(0)),
                'NBP_FAILURE no_retry=true stage=preflight kind=unexpected_error')


if __name__ == '__main__':
    unittest.main(verbosity=2)
