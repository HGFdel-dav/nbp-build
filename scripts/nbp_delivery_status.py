"""Pure allowlisted summaries for private delivery-failure notes.

This module performs no I/O, network access, environment reads, or production
work. The reviewed command registry is imported only when a command is
validated. Validators return bool; failure_body raises ValueError on refusal.
"""
import json

SCHEMA = 1
FAILURE_PREFIX = 'Private sanitized delivery failure; not build or device verification.\n'
MAX_BODY_BYTES = 4096
MAX_TICKET = 4095
STEP_IDS = frozenset((
    'context', 'attempt', 'redact', 'journal', 'files', 'precreate_guard',
    'create_intent', 'create_request', 'create_response', 'asset_guard',
    'asset_get', 'asset_intent', 'asset_post', 'asset_response',
    'asset_readback', 'final_guard', 'cleanup', 'result_write',
))
ASSET_IDS = frozenset(('none', 'build.log', 'receipt.json'))
ERROR_KINDS = frozenset(('validation', 'http', 'os', 'timeout', 'process',
                    'unexpected', 'cancelled'))
_COVERAGES = frozenset(('unavailable', 'partial', 'complete'))
_STATES = frozenset(('unavailable', 'no_failure_recorded', 'failed', 'unfinished'))
_PHASE_IDS = frozenset(('compile', 'execute', 'assert', 'tool-discovery'))
_VARIANT_IDS = frozenset(('good-5', 'good-6', *(f'bad-{n}' for n in range(12))))
_VERDICTS = frozenset(('observed', 'passed', 'expected-rejection', 'failed',
                       'timeout', 'cancelled'))
_COMMAND_KEYS = frozenset(('coverage', 'state', 'command_id', 'ticket', 'returncode'))
_DELIVERY_KEYS = frozenset(('schema', 'step', 'asset', 'kind', 'http_status',
                            'errno', 'exit_code'))
_SUMMARY_KEYS = frozenset(('schema', 'coverage', 'records', 'unfinished'))


def _command_ids():
    """Resolve the registry on demand; importing this module stays inert."""
    from nbp_diagnostic_registry import COMMAND_IDS
    if type(COMMAND_IDS) is not frozenset or not COMMAND_IDS:
        raise ValueError('invalid command registry')
    if any(type(item) is not str or not item.isascii() or not item for item in COMMAND_IDS):
        raise ValueError('invalid command registry')
    return COMMAND_IDS


def _exact_keys(value, keys):
    return (type(value) is dict and all(type(key) is str for key in value)
            and frozenset(value) == keys)


def _int_in(value, low, high):
    return type(value) is int and low <= value <= high


def _known_command(value):
    if type(value) is not str or not value.isascii():
        return False
    try:
        return value in _command_ids()
    except Exception:
        return False


def validate_command(value):
    """Validate the exact summarize_commands result (never arbitrary text)."""
    try:
        if not _exact_keys(value, _COMMAND_KEYS):
            return False
        coverage, state = value['coverage'], value['state']
        if type(coverage) is not str or coverage not in _COVERAGES:
            return False
        if type(state) is not str or state not in _STATES:
            return False
        command_id, ticket, returncode = (value['command_id'], value['ticket'],
                                          value['returncode'])
        if state == 'unavailable':
            return (coverage == 'unavailable' and command_id is None
                    and ticket is None and returncode is None)
        if coverage == 'unavailable':
            return False
        if state == 'no_failure_recorded':
            return command_id is None and ticket is None and returncode is None
        if not _known_command(command_id) or not _int_in(ticket, 1, MAX_TICKET):
            return False
        if state == 'unfinished':
            return coverage == 'partial' and returncode is None
        return (state == 'failed' and type(returncode) is int
                and -255 <= returncode <= 255 and returncode != 0)
    except Exception:
        return False


def validate_delivery(value):
    """Validate a delivery-only error tuple with mutually exclusive numbers."""
    try:
        if not _exact_keys(value, _DELIVERY_KEYS):
            return False
        if type(value['schema']) is not int or value['schema'] != SCHEMA:
            return False
        step, asset, kind = value['step'], value['asset'], value['kind']
        if type(step) is not str or step not in STEP_IDS:
            return False
        if type(asset) is not str or asset not in ASSET_IDS:
            return False
        if type(kind) is not str or kind not in ERROR_KINDS:
            return False
        http_status, err_no, exit_code = (value['http_status'], value['errno'],
                                          value['exit_code'])
        if kind == 'http':
            return (_int_in(http_status, 100, 599) and err_no is None
                    and exit_code is None)
        if kind == 'validation':
            return (http_status is None or _int_in(http_status, 100, 599)) and err_no is None and exit_code is None
        if kind == 'os':
            return (http_status is None and _int_in(err_no, 1, 4095)
                    and exit_code is None)
        if kind == 'process':
            return (http_status is None and err_no is None
                    and _int_in(exit_code, -255, 255) and exit_code != 0)
        return (kind in ('validation', 'unexpected', 'timeout', 'cancelled')
                and http_status is None and err_no is None and exit_code is None)
    except Exception:
        return False


def _unavailable():
    return dict(coverage='unavailable', state='unavailable', command_id=None,
                ticket=None, returncode=None)


def _valid_record(record, seq, opened, ids):
    if type(record) is not dict or any(type(key) is not str for key in record):
        return False
    kind = record.get('kind')
    if type(record.get('seq')) is not int or record['seq'] != seq:
        return False
    if type(kind) is not str or kind not in ('start', 'end', 'phase'):
        return False
    command_id = record.get('command_id')
    if type(command_id) is not str or command_id not in ids:
        return False
    if kind == 'start':
        if frozenset(record) != frozenset(('seq', 'kind', 'ticket', 'command_id')):
            return False
        ticket = record['ticket']
        if type(ticket) is not int or ticket != seq or not 1 <= ticket <= MAX_TICKET:
            return False
        if ticket in opened:
            return False
        opened[ticket] = command_id
        return True

    ticket, returncode = record.get('ticket'), record.get('returncode')
    if type(ticket) is not int or not 1 <= ticket <= MAX_TICKET:
        return False
    if opened.get(ticket) != command_id or type(returncode) is not int or not -255 <= returncode <= 255:
        return False
    if kind == 'end':
        if frozenset(record) != frozenset(('seq', 'kind', 'ticket', 'command_id', 'returncode')):
            return False
        del opened[ticket]
        return True
    if frozenset(record) != frozenset((
            'seq', 'kind', 'ticket', 'command_id', 'returncode',
            'phase_id', 'variant_id', 'verdict')):
        return False
    phase, variant, verdict = (record['phase_id'], record['variant_id'], record['verdict'])
    return (type(phase) is str and phase in _PHASE_IDS
            and type(variant) is str and variant in _VARIANT_IDS
            and type(verdict) is str and verdict in _VERDICTS)


def _validated_summary(summary):
    """Validate load_summary output independently, without its header."""
    if not _exact_keys(summary, _SUMMARY_KEYS):
        return None
    if type(summary['schema']) is not int or summary['schema'] != SCHEMA:
        return None
    coverage, records, unfinished = (summary['coverage'], summary['records'],
                                     summary['unfinished'])
    if type(coverage) is not str or coverage not in _COVERAGES:
        return None
    if type(records) is not list or type(unfinished) is not list:
        return None
    if coverage == 'unavailable':
        return ([], {}, []) if not records and not unfinished else None
    if len(records) > MAX_TICKET:
        return None
    try:
        ids = _command_ids()
    except Exception:
        return None
    opened = {}
    for index, record in enumerate(records, 1):
        if not _valid_record(record, index, opened, ids):
            return None
    expected = [dict(ticket=ticket, command_id=opened[ticket]) for ticket in sorted(opened)]
    if len(unfinished) != len(expected):
        return None
    for item, want in zip(unfinished, expected):
        if not _exact_keys(item, frozenset(('ticket', 'command_id'))):
            return None
        if (type(item['ticket']) is not int or item['ticket'] != want['ticket']
                or type(item['command_id']) is not str
                or item['command_id'] != want['command_id']):
            return None
    if coverage == 'complete' and (not records or expected):
        return None
    if coverage == 'partial' and records and not expected:
        return None
    return records, opened, expected


def summarize_commands(journal_summary):
    """Return the latest allowlisted nonzero end, or an unfinished ticket.

    Invalid, unavailable, or contradictory journal summaries become an
    explicit unavailable result. Nonzero phase records (including expected
    native rejections) are deliberately not command failures.
    """
    valid = _validated_summary(journal_summary)
    if valid is None:
        return _unavailable()
    records, _opened, unfinished = valid
    coverage = journal_summary['coverage']
    if coverage == 'unavailable':
        return _unavailable()

    failed = None
    for record in records:
        if record['kind'] == 'end' and record['returncode'] != 0:
            if failed is None or record['seq'] > failed['seq']:
                failed = record
    latest_open = max(unfinished, key=lambda item: item['ticket']) if unfinished else None
    if latest_open is not None and (failed is None or latest_open['ticket'] > failed['seq']):
        return dict(coverage=coverage, state='unfinished',
                    command_id=latest_open['command_id'], ticket=latest_open['ticket'],
                    returncode=None)
    if failed is not None:
        return dict(coverage=coverage, state='failed', command_id=failed['command_id'],
                    ticket=failed['ticket'], returncode=failed['returncode'])
    return dict(coverage=coverage, state='no_failure_recorded', command_id=None,
                ticket=None, returncode=None)


def failure_body(command, delivery):
    """Build canonical ASCII private failure text, refusing all extra data."""
    if not validate_command(command):
        raise ValueError('invalid command summary')
    if not validate_delivery(delivery):
        raise ValueError('invalid delivery summary')
    payload = dict(schema=SCHEMA, command=command, delivery=delivery)
    text = FAILURE_PREFIX + json.dumps(payload, sort_keys=True, separators=(',', ':'),
                                       ensure_ascii=True)
    try:
        encoded = text.encode('ascii')
    except UnicodeError as exc:
        raise ValueError('non-ASCII failure body') from exc
    if len(encoded) > MAX_BODY_BYTES:
        raise ValueError('failure body too large')
    return text


def validate_failure_body(body):
    """Accept only the exact prefix and canonical, duplicate-free allowlist JSON."""
    try:
        if type(body) is not str or not body.startswith(FAILURE_PREFIX):
            return False
        encoded = body.encode('ascii')
        if len(encoded) > MAX_BODY_BYTES:
            return False
        raw = body[len(FAILURE_PREFIX):]

        def pairs(items):
            result = {}
            for key, value in items:
                if key in result:
                    raise ValueError('duplicate key')
                result[key] = value
            return result

        def reject_constant(_value):
            raise ValueError('non-finite number')

        payload = json.loads(raw, object_pairs_hook=pairs, parse_constant=reject_constant)
        if not _exact_keys(payload, frozenset(('schema', 'command', 'delivery'))):
            return False
        if type(payload['schema']) is not int or payload['schema'] != SCHEMA:
            return False
        if not validate_command(payload['command']) or not validate_delivery(payload['delivery']):
            return False
        canonical = json.dumps(payload, sort_keys=True, separators=(',', ':'),
                               ensure_ascii=True)
        return raw == canonical
    except Exception:
        return False
