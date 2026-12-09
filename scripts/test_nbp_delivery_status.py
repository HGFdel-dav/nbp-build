"""Offline unit tests for the pure, allowlisted delivery-status schema."""
import ast
import json
from pathlib import Path
import sys
import types
import unittest
from unittest import mock

import nbp_delivery_status as status


def registry_ids_from_source():
    """Read literal allowlist data, never execute production registry code."""
    tree = ast.parse(Path(__file__).with_name('nbp_diagnostic_registry.py').read_text(encoding='ascii'))
    commands = None
    for node in tree.body:
        if (type(node) is ast.Assign and any(type(target) is ast.Name and
                target.id == 'COMMANDS' for target in node.targets)):
            commands = ast.literal_eval(node.value)
        if (type(node) is ast.Expr and type(node.value) is ast.Call
                and type(node.value.func) is ast.Attribute
                and type(node.value.func.value) is ast.Name
                and node.value.func.value.id == 'COMMANDS'
                and node.value.func.attr == 'update'):
            commands.update(ast.literal_eval(node.value.args[0]))
    if type(commands) is not dict:
        raise AssertionError('reviewed registry literals unavailable')
    return frozenset(commands)


def empty_summary(coverage='partial'):
    return {'schema': 1, 'coverage': coverage, 'records': [], 'unfinished': []}


def start(seq, command='c001'):
    return {'seq': seq, 'kind': 'start', 'ticket': seq, 'command_id': command}


def end(seq, ticket, rc=0, command='c001'):
    return {'seq': seq, 'kind': 'end', 'ticket': ticket,
            'command_id': command, 'returncode': rc}


def phase(seq, ticket, rc=1, verdict='expected-rejection'):
    return {'seq': seq, 'kind': 'phase', 'ticket': ticket, 'command_id': 'c001',
            'returncode': rc, 'phase_id': 'execute', 'variant_id': 'bad-0',
            'verdict': verdict}


def summary(records, coverage='complete', unfinished=None):
    return {'schema': 1, 'coverage': coverage, 'records': records,
            'unfinished': [] if unfinished is None else unfinished}


def command(state='failed', coverage='complete', command_id='c001', ticket=1, rc=7):
    if state == 'unavailable':
        return {'coverage': 'unavailable', 'state': 'unavailable', 'command_id': None,
                'ticket': None, 'returncode': None}
    if state == 'no_failure_recorded':
        return {'coverage': coverage, 'state': state, 'command_id': None,
                'ticket': None, 'returncode': None}
    return {'coverage': coverage, 'state': state, 'command_id': command_id,
            'ticket': ticket, 'returncode': rc if state == 'failed' else None}


def delivery(kind='http', step='asset_post', asset='build.log', http=503,
             err_no=None, exit_code=None):
    return {'schema': 1, 'step': step, 'asset': asset, 'kind': kind,
            'http_status': http, 'errno': err_no, 'exit_code': exit_code}


class DeliveryStatusTests(unittest.TestCase):
    def setUp(self):
        registry = types.ModuleType('nbp_diagnostic_registry')
        registry.COMMAND_IDS = registry_ids_from_source()
        self.registry = registry
        patcher = mock.patch.dict(sys.modules, {'nbp_diagnostic_registry': registry})
        patcher.start()
        self.addCleanup(patcher.stop)

    def test_registry_is_fixed_and_validation_is_strict(self):
        self.assertTrue(status.validate_command(command()))
        invalid = [True, False, 'c001', None, [],
                   dict(command(), extra='SANITIZED_CANARY'),
                   dict(command(), command_id='unknown'),
                   dict(command(), command_id='TOKEN=secret'),
                   dict(command(), ticket=True), dict(command(), ticket=0),
                   dict(command(), ticket=4096), dict(command(), ticket=1.0),
                   dict(command(), returncode=0), dict(command(), returncode=True),
                   dict(command(), returncode=-256), dict(command(), returncode=256),
                   dict(command(), coverage='success'),
                   command('unfinished', coverage='complete'),
                   command('failed', coverage='unavailable'),
                   dict(command('no_failure_recorded'), command_id='c001')]
        for candidate in invalid:
            with self.subTest(candidate=candidate):
                self.assertFalse(status.validate_command(candidate))
        ids = __import__('nbp_diagnostic_registry').COMMAND_IDS
        self.assertEqual(len(ids), 168)
        self.assertEqual(ids, frozenset('c%03d' % n for n in range(1, 166)) | {'c166', 'c167', 'c168'})

    def test_delivery_allowlist_and_numeric_bounds(self):
        cases = [delivery(), delivery('os', 'cleanup', 'none', None, 2, None),
                 delivery('process', 'result_write', 'receipt.json', None, None, -15),
                 delivery('validation', 'context', 'none', None, None, None),
                 delivery('timeout', 'attempt', 'build.log', None, None, None),
                 delivery('cancelled', 'cleanup', 'none', None, None, None),
                 delivery('unexpected', 'final_guard', 'receipt.json', None, None, None)]
        for item in cases:
            with self.subTest(item=item):
                self.assertTrue(status.validate_delivery(item))
        invalid = [True, None, {}, dict(delivery(), extra='SECRET_CANARY'),
                   dict(delivery(), schema=True), dict(delivery(), schema=2),
                   dict(delivery(), step='create secret path /private'),
                   dict(delivery(), step=True), dict(delivery(), asset='/tmp/build.log'),
                   dict(delivery(), asset='secret'), dict(delivery(), kind='success'),
                   dict(delivery(), http_status=True), dict(delivery(), http_status=99),
                   dict(delivery(), http_status=600),
                   dict(delivery(), errno=5),
                   delivery('os', 'asset_get', 'none', 503, 5, None),
                   delivery('os', 'asset_get', 'none', None, True, None),
                   delivery('os', 'asset_get', 'none', None, 4096, None),
                   delivery('process', 'asset_post', 'none', None, None, 0),
                   delivery('process', 'asset_post', 'none', None, None, True),
                   delivery('process', 'asset_post', 'none', None, None, -256),
                   delivery('timeout', 'attempt', 'none', 408, None, None),
                   delivery('cancelled', 'attempt', 'none', None, None, 1),
                   delivery('unexpected', 'attempt', 'none', None, '5', None)]
        for candidate in invalid:
            with self.subTest(candidate=candidate):
                self.assertFalse(status.validate_delivery(candidate))

    def test_normal_completion_is_not_success_claim(self):
        data = summary([start(1), end(2, 1, 0)])
        self.assertEqual(status.summarize_commands(data), {
            'coverage': 'complete', 'state': 'no_failure_recorded',
            'command_id': None, 'ticket': None, 'returncode': None})
        self.assertTrue(status.validate_command(status.summarize_commands(data)))

    def test_latest_nonzero_end_selected_and_zero_is_not_failure(self):
        data = summary([start(1), end(2, 1, -15), start(3, 'c002'),
                        end(4, 3, 0, 'c002')])
        self.assertEqual(status.summarize_commands(data), {
            'coverage': 'complete', 'state': 'failed', 'command_id': 'c001',
            'ticket': 1, 'returncode': -15})

    def test_phase_expected_rejection_never_becomes_command_failure(self):
        data = summary([start(1), phase(2, 1, 1, 'expected-rejection'), end(3, 1, 0)])
        self.assertEqual(status.summarize_commands(data), {
            'coverage': 'complete', 'state': 'no_failure_recorded',
            'command_id': None, 'ticket': None, 'returncode': None})
        failed_phase = summary([start(1), phase(2, 1, 23, 'failed'), end(3, 1, 0)])
        self.assertEqual(status.summarize_commands(failed_phase)['state'], 'no_failure_recorded')

    def test_unfinished_and_failure_ordering_by_sequence(self):
        open_only = summary([start(1)], 'partial', [{'ticket': 1, 'command_id': 'c001'}])
        self.assertEqual(status.summarize_commands(open_only), {
            'coverage': 'partial', 'state': 'unfinished', 'command_id': 'c001',
            'ticket': 1, 'returncode': None})
        later_open = summary([start(1), end(2, 1, 9), start(3, 'c002')], 'partial',
                             [{'ticket': 3, 'command_id': 'c002'}])
        self.assertEqual(status.summarize_commands(later_open), {
            'coverage': 'partial', 'state': 'unfinished', 'command_id': 'c002',
            'ticket': 3, 'returncode': None})
        older_open = summary([start(1), start(2, 'c002'), end(3, 2, 9, 'c002')],
                             'partial', [{'ticket': 1, 'command_id': 'c001'}])
        self.assertEqual(status.summarize_commands(older_open), {
            'coverage': 'partial', 'state': 'failed', 'command_id': 'c002',
            'ticket': 2, 'returncode': 9})

    def test_header_only_partial_and_unavailable(self):
        self.assertEqual(status.summarize_commands(empty_summary()), {
            'coverage': 'partial', 'state': 'no_failure_recorded',
            'command_id': None, 'ticket': None, 'returncode': None})
        unavailable = empty_summary('unavailable')
        self.assertEqual(status.summarize_commands(unavailable), {
            'coverage': 'unavailable', 'state': 'unavailable',
            'command_id': None, 'ticket': None, 'returncode': None})
        self.assertEqual(status.summarize_commands(None)['state'], 'unavailable')

    def test_malformed_journal_always_explicit_unavailable(self):
        valid = summary([start(1), end(2, 1, 3)])
        bad = [None, [], True, {}, dict(valid, secret='ENV_SECRET_CANARY'),
               dict(valid, schema=True), dict(valid, schema=2),
               dict(valid, coverage='success'),
               summary([dict(start(1), command_id='unknown'), end(2, 1, 3)]),
               summary([dict(start(1), ticket=True), end(2, 1, 3)]),
               summary([start(2), end(3, 2, 3)]),
               summary([start(1), dict(end(2, 1, 3), extra='raw exception')]),
               summary([start(1), end(2, 1, True)]),
               summary([start(1), end(2, 1, 3)], 'partial'),
               summary([start(1), end(2, 1, 3)], 'complete',
                       [{'ticket': 99, 'command_id': 'c001'}]),
               summary([start(1)], 'complete', [{'ticket': 1, 'command_id': 'c001'}]),
               summary([], 'unavailable', [{'ticket': 1, 'command_id': 'c001'}])]
        for candidate in bad:
            with self.subTest(candidate=candidate):
                self.assertEqual(status.summarize_commands(candidate), {
                    'coverage': 'unavailable', 'state': 'unavailable',
                    'command_id': None, 'ticket': None, 'returncode': None})

    def test_failure_body_is_canonical_ascii_and_allowlisted(self):
        body = status.failure_body(command(), delivery())
        self.assertTrue(body.startswith(status.FAILURE_PREFIX))
        self.assertLessEqual(len(body.encode('ascii')), 4096)
        self.assertTrue(status.validate_failure_body(body))
        payload = json.loads(body[len(status.FAILURE_PREFIX):])
        self.assertEqual(set(payload), {'schema', 'command', 'delivery'})
        self.assertNotIn('SECRET_CANARY', body)
        self.assertNotIn('ENV_SECRET_CANARY', body)
        self.assertFalse(status.validate_failure_body(body + ' '))
        self.assertFalse(status.validate_failure_body(body.replace(status.FAILURE_PREFIX, '')))

    def test_failure_body_rejects_raw_text_extras_and_success_claims(self):
        with self.assertRaises(ValueError):
            status.failure_body(dict(command(), detail='exception SECRET_CANARY'), delivery())
        with self.assertRaises(ValueError):
            status.failure_body(command(command_id='/private/path'), delivery())
        with self.assertRaises(ValueError):
            status.failure_body(command(), dict(delivery(), raw='TOKEN_CANARY'))
        for suffix in (
                '{"schema":1,"command":{},"command":{},"delivery":{}}',
                '{"command":{},"delivery":{},"schema":1,"success":true}',
                '{"command":{"state":"success"},"delivery":{},"schema":1}',
                '{"command":{},"delivery":{"error":"secret"},"schema":1}',
                '{"command":{},"delivery":{},"schema":true}'):
            self.assertFalse(status.validate_failure_body(status.FAILURE_PREFIX + suffix))

    def test_all_delivery_steps_assets_kinds_and_boundaries(self):
        expected_steps = frozenset(('context', 'attempt', 'redact', 'journal', 'files',
            'precreate_guard', 'create_intent', 'create_request', 'create_response',
            'asset_guard', 'asset_get', 'asset_intent', 'asset_post', 'asset_response',
            'asset_readback', 'final_guard', 'cleanup', 'result_write'))
        self.assertEqual(status.STEP_IDS, expected_steps)
        self.assertEqual(status.ASSET_IDS, frozenset(('none', 'build.log', 'receipt.json')))
        self.assertEqual(status.ERROR_KINDS, frozenset(('validation', 'http', 'os',
                                                      'timeout', 'process', 'unexpected', 'cancelled')))
        for step in sorted(expected_steps):
            for asset in sorted(status.ASSET_IDS):
                self.assertTrue(status.validate_delivery(delivery(step=step, asset=asset)))
        for code in (100, 599):
            self.assertTrue(status.validate_delivery(delivery(http=code)))
        for code in (1, 4095):
            self.assertTrue(status.validate_delivery(delivery('os', http=None, err_no=code)))
        for code in (-255, -1, 1, 255):
            self.assertTrue(status.validate_delivery(delivery('process', http=None, exit_code=code)))
            self.assertTrue(status.validate_command(command(ticket=4095, rc=code)))
        for kind in ('validation', 'unexpected', 'timeout', 'cancelled'):
            for field in ('http_status', 'errno', 'exit_code'):
                self.assertFalse(status.validate_delivery(dict(delivery(kind, http=None), **{field: 1})))
        for kind, field in (('http', 'http_status'), ('os', 'errno'), ('process', 'exit_code')):
            for number in (True, False, 0, -256, 4096, '1', 1.0, None, [], {}):
                item = delivery(kind, http=None)
                item[field] = number
                self.assertFalse(status.validate_delivery(item))

    def test_field_deletion_extras_and_types(self):
        for validator, base in ((status.validate_command, command()),
                                (status.validate_delivery, delivery())):
            for key in base:
                missing = dict(base)
                del missing[key]
                self.assertFalse(validator(missing))
            for raw in ('RAW_EXCEPTION_CANARY', '/private/secret', 'TOKEN_CANARY', '\u96ea'):
                for key in base:
                    self.assertFalse(validator(dict(base, **{key: raw})))
            self.assertFalse(validator(dict(base, raw='CANARY')))
            self.assertFalse(validator(dict(base, **{'success': True})))

    def test_journal_transitions_phases_and_bounds_are_strict(self):
        invalid_records = [
            [end(1, 1, 7)], [start(1), end(2, 1, 0), end(3, 1, 7)],
            [start(1), end(2, 1, 7, 'c002')],
            [dict(start(1), seq=True)], [dict(start(1), ticket=4096)],
            [start(1), dict(phase(2, 1), verdict='success')],
            [start(1), dict(phase(2, 1), phase_id='raw')],
            [start(1), dict(phase(2, 1), variant_id='bad-12')],
            [start(1), dict(phase(2, 1), returncode=True)],
            [start(1), dict(phase(2, 1), returncode=-256)],
            [start(1), dict(phase(2, 1), extra='CANARY')],
            [start(1), end(2, 1, 256)],
        ]
        for records in invalid_records:
            result = status.summarize_commands(summary(records))
            self.assertEqual(result, command('unavailable'))
            self.assertTrue(status.validate_command(result))
        opened = [start(1)]
        for items in ([{'ticket': True, 'command_id': 'c001'}],
                      [{'ticket': 1, 'command_id': 'c001', 'extra': 'CANARY'}],
                      [{'ticket': 1, 'command_id': 'c002'}], []):
            self.assertEqual(status.summarize_commands(summary(opened, 'partial', items)),
                             command('unavailable'))
        self.assertEqual(status.summarize_commands(summary([start(1)] * 4096)),
                         command('unavailable'))
        data = summary([start(1), end(2, 1, 3)], 'unavailable')
        self.assertEqual(status.summarize_commands(data), command('unavailable'))

    def test_latest_end_not_largest_ticket_and_latest_open(self):
        data = summary([start(1), start(2, 'c002'), end(3, 2, 7, 'c002'), end(4, 1, -9)])
        self.assertEqual(status.summarize_commands(data), command(ticket=1, rc=-9))
        data = summary([start(1), start(2, 'c002')], 'partial',
                       [{'ticket': 1, 'command_id': 'c001'}, {'ticket': 2, 'command_id': 'c002'}])
        self.assertEqual(status.summarize_commands(data),
                         command('unfinished', 'partial', 'c002', 2))

    def test_json_duplicates_noncanonical_and_nonfinite_are_rejected(self):
        good = status.failure_body(command(), delivery())
        variants = [
            good.replace('"schema":1}', '"schema":1,"schema":1}'),
            good.replace('"ticket":1', '"ticket":1,"ticket":1'),
            good.replace('"kind":"http"', '"kind":"http","kind":"http"'),
            good.replace('"ticket":1', '"ticket":true'),
            good.replace('"ticket":1', '"ticket":1.0'),
            good.replace('"ticket":1', '"ticket":1e0'),
            good.replace('"ticket":1', '"ticket":NaN'),
            good.replace('"ticket":1', '"ticket":Infinity'),
            good.replace('"ticket":1', '"ticket":-Infinity'),
            good.replace('"c001"', '"\\u0063001"'),
            good.replace('"c001"', '"/private/RAW_SECRET_CANARY"'),
            good.replace('"state":"failed"', '"state":"success"'),
            good.replace('"http_status":503', '"http_status":503,"raw":"TOKEN_CANARY"'),
            status.FAILURE_PREFIX + json.dumps(json.loads(good[len(status.FAILURE_PREFIX):])),
            good + '\n', good + '{}', '\u96ea' + good, good.encode('ascii'),
            status.FAILURE_PREFIX + ' ' * 4097,
        ]
        for item in variants:
            with self.subTest(item=item):
                self.assertFalse(status.validate_failure_body(item))
        self.assertTrue(status.validate_failure_body(good))

    def test_registry_is_lazy_and_module_top_level_is_inert(self):
        text = Path(status.__file__).read_text(encoding='ascii')
        tree = ast.parse(text)
        self.assertEqual([node.names[0].name for node in tree.body
                          if type(node) is ast.Import], ['json'])
        self.assertFalse(any(type(node) is ast.ImportFrom for node in tree.body))
        namespace = {'__name__': 'offline_status_copy'}
        registry_reads = []
        real_import = __import__

        def guarded_import(name, *args, **kwargs):
            if name == 'nbp_diagnostic_registry':
                registry_reads.append(name)
            return real_import(name, *args, **kwargs)

        with mock.patch('builtins.__import__', side_effect=guarded_import):
            with mock.patch('builtins.open', side_effect=AssertionError('I/O forbidden')):
                exec(compile(text, '<new-pure-status-module>', 'exec'), namespace)
                self.assertEqual(registry_reads, [])
                self.assertTrue(namespace['validate_command'](command()))
                self.assertEqual(registry_reads, ['nbp_diagnostic_registry'])
        with mock.patch.object(self.registry, 'COMMAND_IDS', []):
            self.assertFalse(status.validate_command(command()))
            self.assertEqual(status.summarize_commands(empty_summary()), command('unavailable'))

    def test_inputs_are_not_mutated(self):
        data = summary([start(1), end(2, 1, -255)])
        before = json.dumps(data, sort_keys=True)
        cmd = status.summarize_commands(data)
        self.assertEqual(json.dumps(data, sort_keys=True), before)
        err = delivery()
        snapshot = json.dumps([cmd, err], sort_keys=True)
        status.failure_body(cmd, err)
        self.assertEqual(json.dumps([cmd, err], sort_keys=True), snapshot)


if __name__ == '__main__':
    unittest.main()
