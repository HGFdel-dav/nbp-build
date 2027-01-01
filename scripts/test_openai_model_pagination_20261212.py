#!/usr/bin/env python3
"""Offline reference + source contracts; NOT Swift runtime proof.

Default also runs a native Foundation-only test if swiftc is present. --swift-only
exits 77 (NOTRUN) when absent. No requests, credentials, device or iOS build.
The native runner compiles the real ModelPagination.swift with the standalone
harness; this Python reference is deliberately labelled a separate evidence tier.
"""
from pathlib import Path
import json
import shutil
import subprocess
import sys
import tempfile
import unittest
from urllib.parse import urlsplit, urlunsplit, parse_qsl, urlencode, urljoin

ROOT = Path(__file__).resolve().parents[1]
EXPECTED_RELEASE_BUILD = 439
PRODUCTION = ROOT / 'src/ios/Providers/ModelPagination.swift'
API = ROOT / 'src/ios/Providers/OpenAI/OpenAIModelsAPI.swift'
NATIVE = ROOT / 'src/ios/MinisTests/Standalone/OpenAIModelPaginationTests.swift'
BASE = '50bd2e6753707d8bf1be0427f039aa2eead12fc9'
START = 'https://offline.invalid/v1/models?limit=100&page_size=100'
IDS = [f'relay/model-{n}' for n in range(32)] + ['omin2/gpt-5.2']


def reference_page(payload, items=None, base=START, enabled=True):
    """Independent Python specification, not execution of the Swift helper."""
    flag = next((payload[k] for k in ('has_more', 'hasMore')
                 if type(payload.get(k)) is bool), None)
    rows = IDS if items is None else items
    if not enabled or flag is False:
        return rows, None, False
    def token(value):
        return value.strip() or None if isinstance(value, str) else None
    cursor = next((value for key in ('next_cursor', 'next_page_token', 'next')
                   if (value := token(payload.get(key))) is not None), None)
    if cursor is None and flag is True:
        cursor = token(payload.get('last_id'))
    target = None
    if cursor is not None:
        absolute = urljoin(base, cursor)
        if absolute != base and urlsplit(absolute).query:
            target = absolute
        else:
            parts = urlsplit(base)
            query = parse_qsl(parts.query, keep_blank_values=True)
            for i, (key, _) in enumerate(query):
                if key in ('after', 'before', 'page', 'offset', 'page_token', 'cursor'):
                    query[i] = (key, cursor)
                    break
            else:
                query.append(('after', cursor))
            target = urlunsplit(parts._replace(query=urlencode(query)))
    return rows, target, flag is True or target is not None


def reference_collect(fetch):
    url, visited, result = START, set(), []
    for _ in range(100):
        visited.add(url)
        rows, target, more = fetch(url)
        if more:
            if not rows:
                raise ValueError('empty continuation')
            if target is None:
                raise ValueError('missing cursor')
            if target in visited:
                raise ValueError('loop')
            url = target
            result.extend(rows)
        else:
            return result + rows
    raise ValueError('page cap')


class ReferenceSpecification(unittest.TestCase):
    def test_false_overrides_all_cursors_33_slash_ids(self):
        for flag in ('has_more', 'hasMore'):
            for cursor in ('last_id', 'next_cursor', 'next_page_token', 'next'):
                with self.subTest(flag=flag, cursor=cursor):
                    self.assertEqual(reference_page({flag: False, cursor: IDS[-1]}), (IDS, None, False))

    def test_false_precedence_matches_existing_snake_first_alias(self):
        self.assertFalse(reference_page({'has_more': False, 'hasMore': True, 'next': 'x'})[2])

    def test_last_id_without_boolean_is_not_next(self):
        for flag in ({}, {'has_more': None}, {'hasMore': None}):
            self.assertFalse(reference_page(dict(flag, last_id=IDS[-1]))[2])

    def test_true_last_id_and_slash_roundtrip(self):
        for flag in ('has_more', 'hasMore'):
            rows, url, more = reference_page({flag: True, 'last_id': IDS[-1]})
            self.assertTrue(more)
            self.assertEqual(rows, IDS)
            self.assertEqual(urlsplit(url).path, '/v1/models')
            self.assertEqual(dict(parse_qsl(urlsplit(url).query)),
                             {'limit': '100', 'page_size': '100', 'after': IDS[-1]})

    def test_true_missing_null_empty_and_blank_cursor_fail(self):
        for raw in ({}, {'last_id': None}, {'last_id': ''}, {'next': '  '}):
            with self.assertRaisesRegex(ValueError, 'missing cursor'):
                reference_collect(lambda url: reference_page(dict(raw, has_more=True), base=url))

    def test_null_blank_next_fields_stop(self):
        for value in (None, '', ' \n '):
            self.assertFalse(reference_page({'next_cursor': value})[2])

    def test_explicit_fields_without_flag_and_with_true(self):
        for key in ('next_cursor', 'next_page_token', 'next'):
            for flag in ({}, {'has_more': True}, {'has_more': None}):
                _, url, more = reference_page(dict(flag, **{key: 'actual', 'last_id': 'tail'}))
                self.assertTrue(more)
                self.assertEqual(dict(parse_qsl(urlsplit(url).query))['after'], 'actual')

    def test_null_earlier_cursor_does_not_mask_later(self):
        _, url, _ = reference_page({'next_cursor': None, 'next_page_token': '', 'next': 'actual'})
        self.assertEqual(dict(parse_qsl(urlsplit(url).query))['after'], 'actual')

    def test_existing_cursor_and_query_preserved(self):
        _, url, _ = reference_page({'next': 'new'}, base=START + '&cursor=old')
        self.assertEqual(dict(parse_qsl(urlsplit(url).query)), {'limit': '100', 'page_size': '100', 'cursor': 'new'})

    def test_explicit_absolute_and_relative_next_urls(self):
        for cursor in ('https://offline.invalid/v1/models?cursor=x', '?cursor=y'):
            self.assertEqual(reference_page({'next': cursor})[1], urljoin(START, cursor))

    def test_nonpaging_gate_unchanged(self):
        self.assertEqual(reference_page({'has_more': True, 'next': 'x'}, enabled=False), (IDS, None, False))

    def test_nonpaginated_empty_and_33_valid(self):
        self.assertEqual(reference_collect(lambda u: reference_page({}, base=u)), IDS)
        self.assertEqual(reference_collect(lambda u: reference_page({}, [], u)), [])

    def test_two_pages_exact_and_terminal_no_extra_fetch(self):
        calls = []
        def fetch(url):
            calls.append(url)
            payload = {'has_more': True, 'last_id': IDS[-1]} if len(calls) == 1 else {'has_more': False, 'last_id': 'relay/final'}
            return reference_page(payload, IDS if len(calls) == 1 else ['relay/final'], url)
        self.assertEqual(reference_collect(fetch), IDS + ['relay/final'])
        self.assertEqual(len(calls), 2)

    def test_page_two_exception_never_returns_partial_success(self):
        calls = []
        def fetch(url):
            calls.append(url)
            if len(calls) == 2:
                raise RuntimeError('offline page two failure')
            return reference_page({'next': 'p2'}, base=url)
        with self.assertRaisesRegex(RuntimeError, 'page two failure'):
            reference_collect(fetch)
        self.assertEqual(len(calls), 2)

    def test_repeated_cursor_still_fails(self):
        with self.assertRaisesRegex(ValueError, 'loop'):
            reference_collect(lambda u: reference_page({'next_cursor': 'repeat'}, base=u))

    def test_empty_continuation_still_fails(self):
        with self.assertRaisesRegex(ValueError, 'empty continuation'):
            reference_collect(lambda u: reference_page({'next': 'more'}, [], u))

    def test_page_cap_still_fails(self):
        calls = []
        def fetch(url):
            calls.append(url)
            return reference_page({'next': str(len(calls))}, base=url)
        with self.assertRaisesRegex(ValueError, 'page cap'):
            reference_collect(fetch)
        self.assertEqual(len(calls), 100)


def reviewed_release_identity(config, mode, manifest):
    build = config.get('build')
    mode_build = mode.get('build')
    manifest_build = manifest.get('build')
    return (type(build) is int and build == EXPECTED_RELEASE_BUILD
            and type(mode_build) is int and mode_build == build
            and type(manifest_build) is int and manifest_build == EXPECTED_RELEASE_BUILD)


class SourceContracts(unittest.TestCase):
    def test_actual_api_calls_production_helper(self):
        source = API.read_text()
        self.assertIn('OpenAIModelPagination.page(items: rows, json: json, base: url,', source)
        self.assertIn('pagingEnabled: askedForPaging)', source)
        self.assertNotIn('hasMore || next != nil', source)
        self.assertNotIn('private static func nextPageURL', source)

    def test_original_collector_and_absolute_are_byte_identical(self):
        original = subprocess.check_output(['git', 'show', f'{BASE}:src/ios/Providers/ModelPagination.swift'], cwd=ROOT).decode()
        self.assertEqual(PRODUCTION.read_text().split('\n\n/// OpenAI-compatible relays')[0] + '\n', original)

    def test_other_providers_unchanged_and_release_identity(self):
        # This test now runs in the integrated release, not an isolated patch.
        # Keep the provider baseline exact while allowing the reviewed build bump.
        paths = ['src/ios/Providers/Gemini/GeminiModelsAPI.swift']
        for name in paths:
            original = subprocess.check_output(['git', 'show', f'{BASE}:{name}'], cwd=ROOT)
            self.assertEqual((ROOT / name).read_bytes(), original)
        # 428 also repairs the Anthropic cursor. Accept only its exact reviewed
        # file hash, then preserve this older provider-baseline comparison.
        sys.path.insert(0, str(ROOT / 'scripts'))
        from test_anthropic_model_pagination_20261214 import reviewed_anthropic_base
        original = subprocess.check_output(['git', 'show',
            f'{BASE}:src/ios/Providers/Anthropic/AnthropicModelsAPI.swift'], cwd=ROOT)
        self.assertEqual(reviewed_anthropic_base(ROOT), original)
        config = json.loads((ROOT / 'scripts/app-release.json').read_text())
        mode = json.loads((ROOT / 'scripts/app-release-validation-only.json').read_text())
        release_manifest = ROOT / f"scripts/app-build-inputs-{EXPECTED_RELEASE_BUILD}.json"
        release = json.loads(release_manifest.read_text())
        self.assertTrue(reviewed_release_identity(config, mode, release))
        for candidate in (432, 433, 434, 435, 436, 437, 438, 440, True, 439.0, '0439', '439'):
            with self.subTest(build=candidate):
                bad_config = dict(config, build=candidate)
                self.assertFalse(reviewed_release_identity(bad_config, mode, release))
        self.assertFalse(reviewed_release_identity(config, dict(mode, build=432), release))
        self.assertFalse(reviewed_release_identity(config, mode, dict(release, build=432)))
        self.assertEqual(config['version'], '1.16')
        self.assertIs(mode['publication_allowed'], False)

    def test_end_guard_before_cursor_and_native_uses_production(self):
        source = PRODUCTION.read_text()
        helper = source.split('enum OpenAIModelPagination {')[1]
        self.assertLess(helper.index('hasMore != false'), helper.index('var cursor'))
        self.assertIn('if cursor == nil, hasMore == true', helper)
        self.assertIn('OpenAIModelPagination.page', NATIVE.read_text())
        self.assertNotIn('enum OpenAIModelPagination', NATIVE.read_text())


def native():
    compiler = shutil.which('swiftc')
    if compiler is None:
        print('NOTRUN Swift native production tests: swiftc unavailable; Python PASS is not Swift PASS', flush=True)
        return 77
    with tempfile.TemporaryDirectory(prefix='minis-pagination-') as tmp:
        executable = str(Path(tmp) / 'pagination-tests')
        subprocess.run([compiler, '-parse-as-library', str(PRODUCTION), str(NATIVE), '-o', executable], check=True)
        subprocess.run([executable], check=True)
    return 0


if __name__ == '__main__':
    if '--swift-only' in sys.argv:
        sys.exit(native())
    print('OFFLINE Python reference + static source contracts (not native Swift)', flush=True)
    result = unittest.TextTestRunner(verbosity=2).run(unittest.defaultTestLoader.loadTestsFromModule(sys.modules[__name__]))
    swift = native()
    sys.exit(0 if result.wasSuccessful() and swift in (0, 77) else 1)
