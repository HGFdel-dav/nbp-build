"""Focused local path regressions for the shared evidence fixture.

Runs only fake HTTPS and local filesystem operations; no real sockets.
"""
import tempfile
import unittest
from contextlib import contextmanager
from pathlib import Path
from unittest import mock

import test_nbp_private_evidence as evidence_tests
import test_nbp_evidence_note as note_tests
import test_nbp_diagnostic_evidence as diagnostic_tests


class EvidencePathFixtureTests(unittest.TestCase):
    @contextmanager
    def fixture_through_symlink_base(self, case_type, method):
        with tempfile.TemporaryDirectory(prefix='nbp-path-base-') as parent:
            real_base = Path(parent).resolve()
            alias_base = real_base / 'temp-base-alias'
            alias_base.symlink_to(real_base, target_is_directory=True)
            case = case_type(method)
            try:
                # setUp clears os.environ, so use tempfile's cached base, not TMPDIR.
                with mock.patch.object(evidence_tests.tempfile, 'tempdir', str(alias_base)):
                    case.setUp()
                raw_root = Path(case.temp.name)
                canonical_root = raw_root.resolve()
                self.assertTrue(alias_base.is_symlink())
                self.assertNotEqual(raw_root, canonical_root)
                self.assertEqual(raw_root.parent, alias_base)
                self.assertEqual(case.root, canonical_root)
                self.assertEqual(case.context, canonical_root / 'context.json')
                self.assertEqual(case.log, canonical_root / 'sanitized-input.log')
                runtime = case.cfg['runtime']
                for key in ('private_root', 'source_root', 'log_path', 'isolated_home'):
                    self.assertEqual(Path(runtime[key]), Path(runtime[key]).resolve())
                for value in runtime['control_files'].values():
                    self.assertEqual(Path(value), Path(value).resolve())
                self.assertEqual(case.env['NBP_CONTEXT_FILE'], str(case.context))
                yield case, raw_root
            finally:
                self.assertTrue(case.doCleanups())

    def test_symlink_temp_base_is_canonical_before_success_fixture_runs(self):
        method = 'test_normal_exact_private_result_and_no_public_references'
        with self.fixture_through_symlink_base(evidence_tests.EvidenceTests, method) as (case, _):
            getattr(case, method)()

    def test_note_reuses_canonical_success_fixture(self):
        method = 'test_normal_delivery_does_not_upgrade_creation_note_to_success'
        with self.fixture_through_symlink_base(note_tests.CreateNoteTests, method) as (case, _):
            getattr(case, method)()

    def test_diagnostic_reuses_canonical_success_fixture(self):
        method = 'test_missing_journal_is_explicit_unavailable_with_old_failure'
        with self.fixture_through_symlink_base(diagnostic_tests.DiagnosticEvidenceTests, method) as (case, _):
            getattr(case, method)()

    def test_raw_temp_base_context_with_intermediate_symlink_is_rejected(self):
        method = 'test_normal_exact_private_result_and_no_public_references'
        with self.fixture_through_symlink_base(evidence_tests.EvidenceTests, method) as (case, raw_root):
            case.env['NBP_CONTEXT_FILE'] = str(raw_root / 'context.json')
            case.refused(0)
            self.assertFalse(case.server.calls)

    def test_raw_context_and_intermediate_symlink_negatives_are_retained(self):
        method = 'test_symlink_context_and_intermediate_directory_refused'
        with self.fixture_through_symlink_base(evidence_tests.EvidenceTests, method) as (case, _):
            # Re-run every original rejection assertion without resolving bad input.
            getattr(case, method)()
            self.assertFalse(case.server.calls)


if __name__ == '__main__':
    unittest.main(verbosity=2)
