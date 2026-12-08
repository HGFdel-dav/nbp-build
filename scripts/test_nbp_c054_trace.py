"""Pure offline c054 parser/validator tests; no delivery or emitter execution."""
import ast
import copy
import hashlib
import json
from pathlib import Path
import unittest
from unittest.mock import patch

import nbp_c054_trace as d
import nbp_delivery_status as status

EMPTY = dict(schema=1, source='private_log_derived', coverage='unavailable',
             ticket=None, python=None, cases=[], active=None, exit_code=None)
KINDS = ('none', 'assertion', 'os', 'timeout', 'type', 'value', 'attribute',
         'key', 'index', 'import', 'memory', 'overflow', 'recursion', 'unicode',
         'system', 'process', 'cancelled', 'other')
OUTCOMES = ('pass', 'failure', 'error', 'skip', 'xfail', 'xpass', 'interrupted')
CANARY = 'PRIVATE_CANARY_DO_NOT_RETAIN_0f47'
ROOT = Path(__file__).resolve().parent
JOURNAL_SHA = 'd38012531de3a07a51bd6beee35e7fbd132d8742e2a129145ad40277131e6991'


def marker(event, ticket=1):
    return f'NBP_C054 v=1 ticket={ticket} event={event}'


def journal(end=0, ticket=1):
    # Earlier commands stay open; all seq/ticket identities remain genuine.
    records = [dict(seq=n, kind='start', ticket=n, command_id='c001')
               for n in range(1, ticket)]
    records.append(dict(seq=ticket, kind='start', ticket=ticket, command_id='c054'))
    opened = [dict(ticket=n, command_id='c001') for n in range(1, ticket)]
    if end is None:
        opened.append(dict(ticket=ticket, command_id='c054'))
    else:
        records.append(dict(seq=ticket + 1, kind='end', ticket=ticket,
                            command_id='c054', returncode=end))
    return dict(schema=1, coverage='partial' if opened else 'complete',
                records=records, unfinished=opened)


def trace(ids=d.CASE_IDS, overrides=None, finish=True, ticket=1,
          runtime='3.13.2.3.0'):
    result = d.C054Trace()
    result.feed(marker('runtime python=' + runtime, ticket))
    overrides = overrides or {}
    code = 0
    for case_id in ids:
        outcome, kind = overrides.get(case_id, ('pass', 'none'))
        code |= int(outcome in ('failure', 'error', 'xpass', 'interrupted'))
        result.feed(marker('start test=' + case_id, ticket))
        result.feed(marker(f'result test={case_id} outcome={outcome} kind={kind}', ticket))
    if finish:
        result.feed(marker(f'finish count={len(ids)} exit={code}', ticket))
    return result


class TraceTests(unittest.TestCase):
    def assertUnavailable(self, value):
        self.assertEqual(value, EMPTY)
        self.assertIs(d.validate_c054(value), True)
        self.assertNotIn(CANARY, json.dumps(value))

    def test_fixed_mapping_matches_original_methods_without_importing_product(self):
        tree = ast.parse((ROOT / 'test_cm406_private_delivery.py').read_text())
        cls = next(node for node in tree.body if isinstance(node, ast.ClassDef)
                   and node.name == 'DeliveryTests')
        methods = tuple(sorted(node.name for node in cls.body
                               if isinstance(node, ast.FunctionDef)
                               and node.name.startswith('test_')))
        self.assertEqual(len(methods), 16)
        self.assertIs(type(d.CASE_METHODS), tuple)
        self.assertEqual(d.CASE_METHODS, methods)
        self.assertEqual(d.CASE_IDS, tuple(f't{n:02d}' for n in range(1, 17)))
        self.assertEqual(d.ID_BY_METHOD, dict(zip(methods, d.CASE_IDS)))

    def test_full16_observation_not_build_success(self):
        value = trace().summary(journal())
        self.assertEqual(value, dict(schema=1, source='private_log_derived',
                                    coverage='complete', ticket=1,
                                    python=[3, 13, 2, 3, 0], active=None,
                                    exit_code=0, cases=[dict(id=x, outcome='pass', kind='none')
                                                        for x in d.CASE_IDS]))
        self.assertTrue(d.validate_c054(value))
        self.assertNotIn('success', value)

    def test_subset_arbitrary_order_and_empty_finish(self):
        for ids in ((), ('t16',), ('t10', 't02', 't16')):
            with self.subTest(ids=ids):
                value = trace(ids).summary(journal())
                self.assertEqual(value['coverage'], 'partial')
                self.assertEqual([case['id'] for case in value['cases']], list(ids))
                self.assertEqual(value['exit_code'], 0)
                self.assertTrue(d.validate_c054(value))

    def test_first_failure_and_direct_error_are_retained_without_text(self):
        for pair in (('failure', 'assertion'), ('error', 'os'), ('error', 'assertion')):
            with self.subTest(pair=pair):
                value = trace(overrides={'t01': pair}).summary(journal(end=1))
                self.assertEqual(value['coverage'], 'complete')
                self.assertEqual(value['exit_code'], 1)
                self.assertEqual(value['cases'][0], dict(id='t01', outcome=pair[0], kind=pair[1]))
                self.assertTrue(d.validate_c054(value))

    def test_skip_xfail_xpass_and_interrupted_exit(self):
        for outcome, kind, code, coverage in (
                ('skip', 'none', 0, 'complete'), ('xfail', 'assertion', 0, 'complete'),
                ('xfail', 'type', 0, 'complete'), ('xpass', 'none', 1, 'complete'),
                ('interrupted', 'cancelled', 1, 'partial'),
                ('interrupted', 'none', 1, 'partial')):
            value = trace(overrides={'t01': (outcome, kind)}).summary(journal(end=code))
            self.assertEqual((value['coverage'], value['exit_code']), (coverage, code))
            self.assertTrue(d.validate_c054(value))

    def test_unfinished_active_and_ended_command_never_invent_pass(self):
        for end in (None, 0, 1, -9, 130, 255):
            value = trace(('t01',), finish=False)
            value.feed(marker('start test=t02'))
            result = value.summary(journal(end=end))
            self.assertEqual((result['coverage'], result['active'], result['exit_code']),
                             ('partial', 't02', None))
            self.assertTrue(d.validate_c054(result))
        result = trace(finish=False).summary(journal())
        self.assertEqual((result['coverage'], len(result['cases']), result['exit_code']),
                         ('partial', 16, None))

    def test_runtime_only_is_partial(self):
        value = trace((), finish=False).summary(journal(end=None))
        self.assertEqual((value['coverage'], value['cases'], value['active'], value['exit_code']),
                         ('partial', [], None, None))
        self.assertTrue(d.validate_c054(value))

    def test_cancelled_without_finish_is_partial(self):
        value = trace(('t01',), {'t01': ('interrupted', 'cancelled')}, finish=False)
        result = value.summary(journal(end=130))
        self.assertEqual(result['cases'], [dict(id='t01', outcome='interrupted', kind='cancelled')])
        self.assertEqual((result['coverage'], result['exit_code']), ('partial', None))

    def test_outcome_kind_cross_product(self):
        for outcome in OUTCOMES:
            for kind in KINDS:
                allowed = (kind == 'none' if outcome in ('pass', 'skip', 'xpass') else
                           kind == 'assertion' if outcome == 'failure' else
                           kind != 'none' if outcome in ('error', 'xfail') else
                           kind in ('none', 'cancelled'))
                with self.subTest(outcome=outcome, kind=kind):
                    code = int(outcome in ('failure', 'error', 'xpass', 'interrupted'))
                    value = trace(('t01',), {'t01': (outcome, kind)}).summary(journal(end=code))
                    if allowed:
                        self.assertEqual(value['coverage'], 'partial')
                        self.assertTrue(d.validate_c054(value))
                    else:
                        self.assertUnavailable(value)

    def test_runtime_tuple_bounds_and_final_serial(self):
        for runtime in ('1.0.0.0.0', '99.999.999.0.999', '3.13.0.1.2',
                        '3.13.0.2.999', '99.999.999.3.0'):
            value = trace((), runtime=runtime).summary(journal())
            self.assertEqual(value['python'], list(map(int, runtime.split('.'))))
            self.assertTrue(d.validate_c054(value))
        for runtime in ('0.0.0.3.0', '100.0.0.3.0', '3.1000.0.3.0',
                        '3.0.1000.3.0', '3.0.0.4.0', '3.0.0.0.1000',
                        '3.0.0.3.1', '03.1.2.3.0', '3.01.2.3.0',
                        '3.1.02.3.0', '3.1.2.03.0', '3.1.2.0.00',
                        '3.1.2.final.0', '3.1.2.3', '3.1.2.3.0.0',
                        '3.-1.2.3.0', '3.1.2.0.+1', '3.1.2.3.\u0660'):
            with self.subTest(runtime=runtime):
                self.assertUnavailable(trace((), runtime=runtime).summary(journal()))

    def test_ticket_boundaries_and_noncanonical_values(self):
        for ticket in (1, 4094, 4095):
            value = trace((), finish=False, ticket=ticket).summary(journal(end=None, ticket=ticket))
            self.assertEqual(value['ticket'], ticket)
            self.assertTrue(d.validate_c054(value))
        for ticket in (0, -1, 4096, 10000, '01', '+1', '1.0', 'true', '\u0661'):
            self.assertUnavailable(trace((), ticket=ticket).summary(journal()))

    def test_no_evidence_and_unbound_are_canonical_empty(self):
        parser = d.C054Trace()
        for line in ('', 'ordinary log ' + CANARY, '\u4e2d\u6587', 'X' * 10000):
            parser.feed(line)
        self.assertUnavailable(parser.summary(journal()))
        self.assertUnavailable(trace().summary(None))
        self.assertUnavailable(trace().summary({}))

    def test_fake_malformed_nonascii_and_secret_markers_latch(self):
        good = marker('runtime python=3.13.2.3.0')
        for bad in ('prefix ' + good, good + ' trailing', good + '\n', good + '\r',
                    good + '\x00', good + '\u200b', '\u4e2d' + good,
                    good.replace(' v=1 ', ' v=01 '), good.replace(' v=1 ', ' v=2 '),
                    good.replace(' ticket=', '  ticket='), good.replace(' event=', '\tevent='),
                    good.replace('ticket=1 event=', 'event='),
                    'NBP_C054', 'NBP_C054_' + CANARY, good + ' secret=' + CANARY,
                    'X' * 248 + 'NBP_C054', 'X' * 249 + 'NBP_C054',
                    'X' * 10000 + 'NBP_C054'):
            with self.subTest(bad=bad[:80]):
                parser = trace(('t01',), finish=False)
                parser.feed(bad)
                parser.feed(marker('finish count=1 exit=0'))
                self.assertUnavailable(parser.summary(journal()))
                parser.feed(good)
                self.assertUnavailable(parser.summary(journal()))
                self.assertNotIn(CANARY, repr(vars(parser)))
                self.assertEqual(parser._cases, [])

    def test_non_string_inputs_fail_closed_without_coercion(self):
        class Text(str):
            pass
        for bad in (None, True, 1, b'NBP_C054', [], {}, Text('unrelated')):
            parser = trace((), finish=False)
            parser.feed(bad)
            self.assertUnavailable(parser.summary(journal()))

    def test_missing_runtime_bad_order_and_duplicate_markers(self):
        runtime = marker('runtime python=3.13.2.3.0')
        start = marker('start test=t01')
        result = marker('result test=t01 outcome=pass kind=none')
        finish = marker('finish count=1 exit=0')
        sequences = (
            [start], [result], [marker('finish count=0 exit=0')],
            [runtime, runtime], [runtime, start, runtime],
            [runtime, result], [runtime, start, start],
            [runtime, start, marker('start test=t02')],
            [runtime, start, marker('result test=t02 outcome=pass kind=none')],
            [runtime, start, finish], [runtime, start, result, result],
            [runtime, start, result, start],
            [runtime, marker('start test=t01', ticket=2)],
            [runtime, start, marker('result test=t01 outcome=pass kind=none', ticket=2)],
            [runtime, marker('finish count=0 exit=0', ticket=2)],
        )
        for lines in sequences:
            with self.subTest(lines=lines):
                parser = d.C054Trace()
                for line in lines:
                    parser.feed(line)
                self.assertUnavailable(parser.summary(journal()))

    def test_unknown_ids_enums_and_arbitrary_fields(self):
        events = ['start test=' + case_id for case_id in
                  ('t00', 't17', 't1', 't001', 'T01', 'test_check', CANARY)]
        events += ['result test=t01 outcome=' + outcome + ' kind=none'
                   for outcome in ('PASS', 'passed', CANARY)]
        events += ['result test=t01 outcome=error kind=' + kind
                   for kind in ('unknown', 'ValueError', CANARY)]
        events += ['start test=t01 extra=1', 'start ticket=1 test=t01',
                   'result test=t01 outcome=pass kind=none reason=' + CANARY,
                   'finish count=1 exit=0 extra=1']
        for event in events:
            parser = trace((), finish=False)
            if event.startswith('result'):
                parser.feed(marker('start test=t01'))
            parser.feed(marker(event))
            self.assertUnavailable(parser.summary(journal()))

    def test_finish_count_and_outcome_exit_must_match(self):
        for suffix in ('count=0 exit=0', 'count=2 exit=0', 'count=17 exit=0',
                       'count=01 exit=0', 'count=-1 exit=0', 'count=1 exit=00',
                       'count=1 exit=2', 'count=1 exit=-1', 'count=1 exit=1'):
            parser = trace(('t01',), finish=False)
            parser.feed(marker('finish ' + suffix))
            self.assertUnavailable(parser.summary(journal()))
        parser = trace(('t01',), {'t01': ('failure', 'assertion')}, finish=False)
        parser.feed(marker('finish count=1 exit=0'))
        self.assertUnavailable(parser.summary(journal()))

    def test_any_marker_after_finish_invalid_even_previously_complete(self):
        for event in ('runtime python=3.13.2.3.0', 'start test=t01',
                      'result test=t01 outcome=pass kind=none',
                      'finish count=16 exit=0', CANARY):
            parser = trace()
            old = parser.summary(journal())
            self.assertEqual(old['coverage'], 'complete')
            parser.feed(marker(event))
            self.assertUnavailable(parser.summary(journal()))
            self.assertEqual(old['coverage'], 'complete')
        parser = trace()
        parser.feed('unrelated after finish ' + CANARY)
        self.assertEqual(parser.summary(journal())['coverage'], 'complete')

    def test_unfinished_trace_must_match_exact_journal_ticket(self):
        parser = trace(('t01',), finish=False, ticket=1)
        self.assertUnavailable(parser.summary(journal(end=None, ticket=2)))
        self.assertEqual(parser.summary(journal(end=None, ticket=1))['coverage'], 'partial')

    def test_missing_wrong_unavailable_or_malformed_journal(self):
        bad = [None, [], {}, dict(schema=1, coverage='partial', records=[], unfinished=[]),
               dict(schema=1, coverage='unavailable', records=[], unfinished=[]),
               journal(ticket=2)]
        missing_start = journal()
        missing_start['records'][0]['command_id'] = 'c001'
        missing_start['records'][1]['command_id'] = 'c001'
        bad.append(missing_start)
        for key, value in (('schema', True), ('schema', 2), ('coverage', 'unavailable'),
                           ('coverage', 'partial'), ('records', ()), ('unfinished', [True])):
            changed = journal()
            changed[key] = value
            bad.append(changed)
        for key in ('schema', 'coverage', 'records', 'unfinished'):
            changed = journal()
            del changed[key]
            bad.append(changed)
        for bad_journal in bad:
            with self.subTest(journal=bad_journal):
                self.assertUnavailable(trace().summary(bad_journal))
        for key, value in (('ticket', True), ('ticket', 2), ('seq', True),
                           ('command_id', CANARY), ('returncode', True), ('extra', CANARY)):
            changed = journal()
            changed['records'][1][key] = value
            self.assertUnavailable(trace().summary(changed))

    def test_finished_needs_matching_journal_end_and_returncode(self):
        for end in (None, 1, -1, 2, 130):
            self.assertUnavailable(trace().summary(journal(end=end)))
        self.assertUnavailable(trace(overrides={'t01': ('error', 'os')}).summary(journal()))
        self.assertUnavailable(trace((), ticket=2).summary(journal(end=0)))
        self.assertEqual(trace(ticket=2).summary(journal(ticket=2))['coverage'], 'complete')

    def test_multiple_c054_invocations_rejected_even_other_ticket(self):
        for last_end in (False, True):
            value = journal()
            value['records'].append(dict(seq=3, kind='start', ticket=3, command_id='c054'))
            value['coverage'] = 'partial'
            value['unfinished'] = [dict(ticket=3, command_id='c054')]
            if last_end:
                value['records'].append(dict(seq=4, kind='end', ticket=3,
                                             command_id='c054', returncode=0))
                value['coverage'], value['unfinished'] = 'complete', []
            self.assertIsNotNone(status._validated_summary(value))
            self.assertUnavailable(trace().summary(value))
            self.assertUnavailable(trace((), finish=False, ticket=3).summary(value))

    def test_existing_validator_called_on_exact_projection(self):
        value = journal()
        value['private_extra'] = {'secret': CANARY}
        before = copy.deepcopy(value)
        with patch.object(d, '_validated_summary', wraps=status._validated_summary) as checked:
            result = trace().summary(value)
        checked.assert_called_once_with(journal())
        self.assertEqual(value, before)
        self.assertEqual(result['coverage'], 'complete')
        self.assertNotIn(CANARY, json.dumps(result))
        with patch.object(d, '_validated_summary', side_effect=ValueError(CANARY)):
            self.assertUnavailable(trace().summary(value))

    def test_journal_phases_are_not_extra_invocations_or_test_results(self):
        value = journal()
        value['records'].insert(1, dict(seq=2, kind='phase', ticket=1, command_id='c054',
                                       returncode=1, phase_id='assert', variant_id='bad-0',
                                       verdict='expected-rejection'))
        value['records'][-1]['seq'] = 3
        self.assertIsNotNone(status._validated_summary(value))
        self.assertEqual(trace().summary(value)['coverage'], 'complete')
        value['records'][1]['verdict'] = CANARY
        self.assertUnavailable(trace().summary(value))

    def test_no_input_mutation_and_returned_objects_do_not_alias(self):
        parser = trace()
        evidence = journal()
        before = copy.deepcopy(evidence)
        first = parser.summary(evidence)
        saved = copy.deepcopy(first)
        self.assertTrue(d.validate_c054(first))
        self.assertEqual(first, saved)
        self.assertEqual(evidence, before)
        first['python'][0] = 99
        first['cases'][0]['kind'] = CANARY
        first['cases'].clear()
        self.assertEqual(parser.summary(evidence), saved)
        unavailable = d.C054Trace()
        value = unavailable.summary(None)
        value['cases'].append(CANARY)
        self.assertUnavailable(unavailable.summary(None))
        invalid = copy.deepcopy(saved)
        invalid['cases'][0]['outcome'] = CANARY
        before_invalid = copy.deepcopy(invalid)
        self.assertFalse(d.validate_c054(invalid))
        self.assertEqual(invalid, before_invalid)

    def test_old_journal_module_unchanged(self):
        self.assertEqual(hashlib.sha256((ROOT / 'nbp_diagnostic_journal.py').read_bytes()).hexdigest(),
                         JOURNAL_SHA)


class ValidatorTests(unittest.TestCase):
    def test_exact_top_level_types_and_keys(self):
        value = trace().summary(journal())
        for bad in (None, False, [], '', 1):
            self.assertIs(d.validate_c054(bad), False)
        for key in value:
            bad = copy.deepcopy(value)
            del bad[key]
            self.assertFalse(d.validate_c054(bad))
        for key, item in (('extra', CANARY), ('schema', True), ('schema', 1.0),
                          ('source', 'public'), ('source', []), ('coverage', 'COMPLETE'),
                          ('coverage', []), ('ticket', True), ('ticket', 0),
                          ('ticket', 4096), ('ticket', 1.0), ('ticket', '1'),
                          ('python', None), ('python', (3, 13, 2, 3, 0)),
                          ('cases', ()), ('cases', value['cases'] + [value['cases'][0]]),
                          ('exit_code', False), ('exit_code', 0.0), ('exit_code', 2),
                          ('active', False), ('active', []), ('active', 't17')):
            with self.subTest(key=key, item=item):
                bad = copy.deepcopy(value)
                bad[key] = item
                self.assertFalse(d.validate_c054(bad))

    def test_unavailable_must_be_canonical_empty(self):
        self.assertTrue(d.validate_c054(copy.deepcopy(EMPTY)))
        for key, item in (('ticket', 1), ('python', [3, 13, 2, 3, 0]),
                          ('cases', [dict(id='t01', outcome='pass', kind='none')]),
                          ('cases', ()), ('active', 't01'), ('exit_code', 0)):
            bad = copy.deepcopy(EMPTY)
            bad[key] = item
            self.assertFalse(d.validate_c054(bad))

    def test_runtime_structure_and_bool_bounds(self):
        value = trace().summary(journal())
        bad_runtimes = ([], [3] * 4, [3] * 6, [0, 1, 2, 3, 0], [100, 1, 2, 3, 0],
                        [3, -1, 2, 3, 0], [3, 1000, 2, 3, 0], [3, 1, 1000, 3, 0],
                        [3, 1, 2, -1, 0], [3, 1, 2, 4, 0], [3, 1, 2, 0, 1000],
                        [3, 1, 2, 3, 1])
        for runtime in bad_runtimes:
            self.assertFalse(d.validate_c054(dict(value, python=runtime)))
        for index in range(5):
            for item in (True, False, 0.0, '0', [], None):
                runtime = [3, 13, 2, 0, 0]
                runtime[index] = item
                self.assertFalse(d.validate_c054(dict(value, python=runtime)))

    def test_case_keys_ids_uniqueness_enums_and_pairs(self):
        value = trace(('t01',)).summary(journal())
        for key, item in (('id', True), ('id', []), ('id', 't00'), ('id', 't17'),
                          ('id', 't1'), ('id', '\uFF54' + '01'), ('extra', CANARY),
                          ('outcome', []), ('outcome', 'passed'), ('outcome', True),
                          ('kind', []), ('kind', 'ValueError'), ('kind', False)):
            bad = copy.deepcopy(value)
            bad['cases'][0][key] = item
            self.assertFalse(d.validate_c054(bad))
        for key in ('id', 'outcome', 'kind'):
            bad = copy.deepcopy(value)
            del bad['cases'][0][key]
            self.assertFalse(d.validate_c054(bad))
        self.assertFalse(d.validate_c054(dict(value, cases=value['cases'] * 2)))
        for bad_case in ([], None, True):
            self.assertFalse(d.validate_c054(dict(value, cases=[bad_case])))
        for outcome in OUTCOMES:
            for kind in KINDS:
                allowed = (kind == 'none' if outcome in ('pass', 'skip', 'xpass') else
                           kind == 'assertion' if outcome == 'failure' else
                           kind != 'none' if outcome in ('error', 'xfail') else
                           kind in ('none', 'cancelled'))
                bad = dict(value, cases=[dict(id='t01', outcome=outcome, kind=kind)],
                           exit_code=int(outcome in ('failure', 'error', 'xpass', 'interrupted')))
                self.assertIs(d.validate_c054(bad), allowed)

    def test_complete_and_partial_consistency(self):
        full = trace().summary(journal())
        for changed in (dict(full, coverage='partial'), dict(full, exit_code=None),
                        dict(full, exit_code=1), dict(full, active='t01'),
                        dict(full, cases=full['cases'][:-1])):
            self.assertFalse(d.validate_c054(changed))
        incomplete = dict(full, coverage='partial', exit_code=None)
        self.assertTrue(d.validate_c054(incomplete))
        self.assertFalse(d.validate_c054(dict(incomplete, active='t16')))
        partial = trace(('t01',)).summary(journal())
        self.assertTrue(d.validate_c054(partial))
        self.assertFalse(d.validate_c054(dict(partial, coverage='complete')))
        self.assertFalse(d.validate_c054(dict(partial, active='t02')))
        self.assertTrue(d.validate_c054(dict(partial, exit_code=None, active='t02')))
        self.assertFalse(d.validate_c054(dict(partial, exit_code=None, active='t01')))
        for outcome, kind in (('failure', 'assertion'), ('error', 'type'),
                              ('xpass', 'none'), ('interrupted', 'cancelled')):
            changed = copy.deepcopy(full)
            changed['cases'][0].update(outcome=outcome, kind=kind)
            self.assertFalse(d.validate_c054(changed))
            changed['exit_code'] = 1
            self.assertIs(d.validate_c054(changed), outcome != 'interrupted')
            if outcome == 'interrupted':
                changed['coverage'] = 'partial'
                self.assertTrue(d.validate_c054(changed))

    def test_exact_types_reject_subclasses_including_keys(self):
        class Text(str):
            pass
        class Number(int):
            pass
        class Mapping(dict):
            pass
        class Sequence(list):
            pass
        value = trace().summary(journal())
        for changed in (Mapping(value), dict(value, schema=Number(1)),
                        dict(value, source=Text('private_log_derived')),
                        dict(value, coverage=Text('complete')), dict(value, ticket=Number(1)),
                        dict(value, python=Sequence(value['python'])),
                        dict(value, cases=Sequence(value['cases'])), dict(value, exit_code=Number(0))):
            self.assertFalse(d.validate_c054(changed))
        changed = copy.deepcopy(value)
        changed[Text('source')] = changed.pop('source')
        self.assertFalse(d.validate_c054(changed))
        for key in ('id', 'outcome', 'kind'):
            changed = copy.deepcopy(value)
            changed['cases'][0][key] = Text(changed['cases'][0][key])
            self.assertFalse(d.validate_c054(changed))

    def test_canonical_json_roundtrip_and_no_free_text_surface(self):
        for value in (EMPTY, trace().summary(journal()),
                      trace(('t16',), {'t16': ('error', 'other')}).summary(journal(end=1))):
            text = json.dumps(value, sort_keys=True, separators=(',', ':'), ensure_ascii=True)
            self.assertTrue(text.isascii())
            self.assertTrue(d.validate_c054(json.loads(text)))
            self.assertLess(len(text), 2048)
            self.assertNotIn(CANARY, text)


if __name__ == '__main__':
    unittest.main()
