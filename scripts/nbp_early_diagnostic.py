#!/usr/bin/env python3
"""Best-effort fixed private-stderr observations, never an approval or journal.

EarlyTrace consumes original private log lines independently of sticky redaction.
No paths, environment, cfg, free exception text, file writes or CLI are accepted.
"""
from contextlib import contextmanager
import re
import subprocess
import sys

PHASES = (
    'entry.host', 'entry.context', 'entry.authorize', 'driver.host',
    'driver.head', 'driver.authorize', 'driver.exact_input',
    'driver.journal_initialize', 'driver.environment', 'driver.verify_host',
)
KINDS = frozenset(('validation_refused', 'cancelled', 'command_failed',
                   'os_error', 'process_exit', 'unexpected_error'))
_PATTERN = re.compile(
    r'NBP_EARLY phase=([a-z_.]+) state=(begin|pass|fail) '
    r'kind=([a-z_]+) exit_code=(none|-?[0-9]{1,3}) errno=(none|[0-9]{1,4})')


def _exit(value):
    return type(value) is int and -255 <= value <= 255 and value != 0


def _errno(value):
    return type(value) is int and 1 <= value <= 4095


def _failure(exc):
    """Return a finite tuple; never stringify exception/argv/path/output."""
    try:
        if isinstance(exc, subprocess.CalledProcessError) and _exit(exc.returncode):
            return 'command_failed', exc.returncode, None
        if isinstance(exc, OSError) and _errno(exc.errno):
            return 'os_error', None, exc.errno
        if isinstance(exc, ValueError):
            return 'validation_refused', None, None
        if isinstance(exc, KeyboardInterrupt) or type(exc).__name__ == 'Cancelled':
            return 'cancelled', None, None
        if isinstance(exc, SystemExit) and _exit(exc.code):
            return 'process_exit', exc.code, None
    except BaseException:
        pass
    return 'unexpected_error', None, None


def _emit(name, state, exc=None):
    # Diagnostics must not replace the original failure or skip the next gate.
    try:
        kind, code, number = ('none', None, None) if exc is None else _failure(exc)
        code = 'none' if code is None else str(code)
        number = 'none' if number is None else str(number)
        print('NBP_EARLY phase=' + name + ' state=' + state + ' kind=' + kind +
              ' exit_code=' + code + ' errno=' + number, file=sys.stderr, flush=True)
    except BaseException:
        pass


@contextmanager
def phase(name, enabled=True):
    """Only explicitly enabled fixed phases emit; original exceptions re-raise."""
    active = enabled is True and type(name) is str and name in PHASES
    if active:
        _emit(name, 'begin')
    try:
        yield
    except BaseException as exc:
        if active:
            _emit(name, 'fail', exc)
        raise
    else:
        if active:
            _emit(name, 'pass')


class EarlyTrace:
    """Strict ordered prefix, bounded state, irreversible corruption latch.

    Even a syntactically valid full trace is only private_log_derived. Later
    markers invalidate coverage without replacing captured failure/prefix data.
    """
    def __init__(self):
        self._valid = True
        self._seen = False
        self._index = 0
        self._open = None
        self._terminal = None
        self._failure = None

    def feed(self, text_without_newline):
        if not self._valid:
            return
        if type(text_without_newline) is not str:
            self._valid = False
            return
        text = text_without_newline
        if 'NBP_EARLY' not in text:
            return
        self._seen = True
        if len(text) > 192 or self._terminal is not None:
            self._valid = False
            return
        match = _PATTERN.fullmatch(text)
        if match is None:
            self._valid = False
            return
        name, state, kind, code_text, errno_text = match.groups()
        code = None if code_text == 'none' else int(code_text)
        number = None if errno_text == 'none' else int(errno_text)
        if (name not in PHASES or
                (code is not None and (not _exit(code) or str(code) != code_text)) or
                (number is not None and (not _errno(number) or str(number) != errno_text))):
            self._valid = False
            return
        if state in ('begin', 'pass'):
            fields_ok = kind == 'none' and code is None and number is None
        else:
            fields_ok = kind in KINDS
            if kind in ('command_failed', 'process_exit'):
                fields_ok = fields_ok and code is not None and number is None
            elif kind == 'os_error':
                fields_ok = fields_ok and code is None and number is not None
            else:
                fields_ok = fields_ok and code is None and number is None
        if not fields_ok or self._index >= len(PHASES) or name != PHASES[self._index]:
            self._valid = False
            return
        if state == 'begin':
            if self._open is not None:
                self._valid = False
                return
            self._open = name
        else:
            if self._open != name:
                self._valid = False
                return
            self._open = None
            if state == 'fail':
                self._failure = (name, kind, code, number)
                self._terminal = 'failed'
            else:
                self._index += 1
                if self._index == len(PHASES):
                    self._terminal = 'passed'

    def summary(self):
        coverage, state = 'unavailable', 'unavailable'
        if self._seen and self._valid:
            coverage = 'complete' if self._terminal else 'partial'
            state = self._terminal or 'partial'
        point = self._open or (PHASES[self._index - 1] if self._index else None)
        kind = code = number = None
        if self._failure is not None:
            point, kind, code, number = self._failure
        return dict(schema=1, source='private_log_derived', coverage=coverage,
                    state=state, point=point, kind=kind, exit_code=code,
                    errno=number, completed=self._index, unfinished=self._open)
