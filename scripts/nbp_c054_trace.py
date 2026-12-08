"""Pure, fail-closed c054 private-log observations; never build approval.

feed() takes one original line WITHOUT its line terminator. Runtime is first;
one start/result pair per outer test follows, then an optional terminal finish.
Unrelated log lines are ignored, but any malformed NBP_C054 occurrence poisons
this instance permanently. No raw text, exceptions, environment or I/O retained.
"""
import re

from nbp_delivery_status import _validated_summary

CASE_METHODS = (
    'test_check_only_two_gets_even_without_outputs',
    'test_existing_tag_or_draft_on_second_page',
    'test_final_inventory_and_privacy_not_assumed',
    'test_independent_digest_and_metadata_required',
    'test_live_repo_and_ref_required',
    'test_local_context_and_explicit_approval',
    'test_missing_secret_never_reads_fallback_or_connects',
    'test_non_ipa_even_with_consistent_sha_and_size',
    'test_private_changes_mid_upload',
    'test_redirect_failure_timeout_never_repeat_or_follow',
    'test_release_must_remain_same_unpublished_draft',
    'test_strict_receipt',
    'test_sums_and_symlink_and_changed_block',
    'test_transport_has_no_other_write_or_url_route',
    'test_verified_upload_chunked_readback_and_no_resume',
    'test_wrong_sdk_or_deployment_stops_before_any_upload',
)
CASE_IDS = tuple(f't{number:02d}' for number in range(1, 17))
ID_BY_METHOD = dict(zip(CASE_METHODS, CASE_IDS))
_OUTCOMES = frozenset(('pass', 'failure', 'error', 'skip', 'xfail', 'xpass',
                       'interrupted'))
_KINDS = frozenset(('none', 'assertion', 'os', 'timeout', 'type', 'value',
                   'attribute', 'key', 'index', 'import', 'memory', 'overflow',
                   'recursion', 'unicode', 'system', 'process', 'cancelled', 'other'))
_BAD_OUTCOMES = frozenset(('failure', 'error', 'xpass', 'interrupted'))
_KEYS = frozenset(('schema', 'source', 'coverage', 'ticket', 'python', 'cases',
                  'active', 'exit_code'))
_CASE_KEYS = frozenset(('id', 'outcome', 'kind'))
_JOURNAL_KEYS = ('schema', 'coverage', 'records', 'unfinished')
_ID = r't(?:0[1-9]|1[0-6])'
_SMALL = r'(?:0|[1-9][0-9]{0,2})'
_LINE = re.compile(
    r'NBP_C054 v=1 ticket=(?P<ticket>[1-9][0-9]{0,3}) event=(?:'
    r'runtime python=(?P<python>[1-9][0-9]?\.' + _SMALL + r'\.' + _SMALL +
    r'\.[0-3]\.' + _SMALL + r')|start test=(?P<start>' + _ID + r')|'
    r'result test=(?P<result>' + _ID + r') outcome=(?P<outcome>' +
    '|'.join(sorted(_OUTCOMES)) + r') kind=(?P<kind>' +
    '|'.join(sorted(_KINDS)) + r')|finish count=(?P<count>0|[1-9][0-9]?) '
    r'exit=(?P<exit>[01]))')


def _exact(value, keys):
    return (type(value) is dict and all(type(key) is str for key in value)
            and frozenset(value) == keys)


def _integer(value, low, high):
    return type(value) is int and low <= value <= high


def _runtime(value):
    return (type(value) is list and len(value) == 5
            and _integer(value[0], 1, 99)
            and _integer(value[1], 0, 999) and _integer(value[2], 0, 999)
            and _integer(value[3], 0, 3) and _integer(value[4], 0, 999)
            and (value[3] != 3 or value[4] == 0))


def _pair(outcome, kind):
    if type(outcome) is not str or type(kind) is not str:
        return False
    if outcome not in _OUTCOMES or kind not in _KINDS:
        return False
    if outcome in ('pass', 'skip', 'xpass'):
        return kind == 'none'
    if outcome == 'failure':
        return kind == 'assertion'
    if outcome in ('error', 'xfail'):
        return kind != 'none'
    return kind in ('none', 'cancelled')  # interrupted


def _exit(cases):
    return int(any(case['outcome'] in _BAD_OUTCOMES for case in cases))


def _unavailable():
    return dict(schema=1, source='private_log_derived', coverage='unavailable',
                ticket=None, python=None, cases=[], active=None, exit_code=None)


def validate_c054(value):
    """Strict structural validator, with no journal lookup or other I/O.

    Available summaries require runtime evidence. exit_code=None means no
    finish observed, regardless of a journal end. A complete observation can
    contain failed tests: coverage is NOT success, authorization or provenance.
    """
    if not _exact(value, _KEYS):
        return False
    if not _integer(value['schema'], 1, 1):
        return False
    if type(value['source']) is not str or value['source'] != 'private_log_derived':
        return False
    coverage = value['coverage']
    if type(coverage) is not str or coverage not in ('unavailable', 'partial', 'complete'):
        return False
    cases = value['cases']
    if type(cases) is not list or len(cases) > 16:
        return False
    if coverage == 'unavailable':
        return (value['ticket'] is None and value['python'] is None and not cases
                and value['active'] is None and value['exit_code'] is None)
    if not _integer(value['ticket'], 1, 4095) or not _runtime(value['python']):
        return False
    seen = set()
    for case in cases:
        if not _exact(case, _CASE_KEYS):
            return False
        case_id = case['id']
        if type(case_id) is not str or case_id not in CASE_IDS or case_id in seen:
            return False
        if not _pair(case['outcome'], case['kind']):
            return False
        seen.add(case_id)
    active, code = value['active'], value['exit_code']
    if active is not None:
        if type(active) is not str or active not in CASE_IDS or active in seen:
            return False
    if code is None:
        return coverage == 'partial'
    if not _integer(code, 0, 1) or code != _exit(cases) or active is not None:
        return False
    complete = len(seen) == 16 and all(case['outcome'] != 'interrupted' for case in cases)
    return coverage == ('complete' if complete else 'partial')


class C054Trace:
    """Bounded one-invocation parser; corruption erases all observations."""

    def __init__(self):
        self._valid = True
        self._ticket = None
        self._python = None
        self._cases = []
        self._active = None
        self._exit_code = None

    def _invalidate(self):
        self._valid = False
        self._ticket = self._python = self._active = self._exit_code = None
        self._cases.clear()

    def feed(self, line):
        """Consume an exact ASCII marker or ignore a non-marker line; return None."""
        if not self._valid:
            return
        if type(line) is not str:
            self._invalidate()
            return
        if 'NBP_C054' not in line:
            return
        if len(line) > 256 or not line.isascii() or self._exit_code is not None:
            self._invalidate()
            return
        match = _LINE.fullmatch(line)
        if match is None:
            self._invalidate()
            return
        ticket = int(match['ticket'])
        if ticket > 4095 or (self._ticket is not None and ticket != self._ticket):
            self._invalidate()
            return
        if match['python'] is not None:
            runtime = [int(part) for part in match['python'].split('.')]
            if self._python is not None or not _runtime(runtime):
                self._invalidate()
                return
            self._ticket, self._python = ticket, tuple(runtime)
            return
        if self._python is None:
            self._invalidate()
            return
        if match['start'] is not None:
            case_id = match['start']
            if self._active is not None or any(case['id'] == case_id for case in self._cases):
                self._invalidate()
                return
            self._active = case_id
        elif match['result'] is not None:
            case_id, outcome, kind = match['result'], match['outcome'], match['kind']
            if self._active != case_id or not _pair(outcome, kind):
                self._invalidate()
                return
            self._cases.append(dict(id=case_id, outcome=outcome, kind=kind))
            self._active = None
        else:
            count, code = int(match['count']), int(match['exit'])
            if self._active is not None or count != len(self._cases) or code != _exit(self._cases):
                self._invalidate()
                return
            self._exit_code = code

    def summary(self, journal):
        """Bind to the validated four-key journal projection, without mutation.

        Extra top-level journal enrichments are ignored, not copied. Exactly
        one c054 start must match this ticket. A finish needs its matching end
        and exit; an unfinished trace may bind to any valid end or an open start.
        Missing/invalid journal evidence returns the canonical empty object.
        """
        if not self._valid or self._python is None or type(journal) is not dict:
            return _unavailable()
        try:
            projection = {key: journal[key] for key in _JOURNAL_KEYS}
            valid = _validated_summary(projection)
            if valid is None or projection['coverage'] == 'unavailable':
                return _unavailable()
            records, _opened, _unfinished = valid
            starts = [record for record in records
                      if record['command_id'] == 'c054' and record['kind'] == 'start']
            if len(starts) != 1 or starts[0]['ticket'] != self._ticket:
                return _unavailable()
            if self._exit_code is not None:
                ends = [record for record in records
                        if record['command_id'] == 'c054' and record['kind'] == 'end'
                        and record['ticket'] == self._ticket]
                if len(ends) != 1 or ends[0]['returncode'] != self._exit_code:
                    return _unavailable()
        except Exception:
            return _unavailable()
        complete = (self._exit_code is not None and len(self._cases) == 16
                    and all(case['outcome'] != 'interrupted' for case in self._cases))
        result = dict(schema=1, source='private_log_derived',
                      coverage='complete' if complete else 'partial',
                      ticket=self._ticket, python=list(self._python),
                      cases=[dict(case) for case in self._cases],
                      active=self._active, exit_code=self._exit_code)
        return result if validate_c054(result) else _unavailable()
