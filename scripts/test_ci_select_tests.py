#!/usr/bin/env python3
"""Offline tests for ci_select_tests.py (smart path routing & fail-closed full fallback)."""
from pathlib import Path
import sys
import unittest

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import ci_select_tests as sel


class TestCISelectTests(unittest.TestCase):
    def test_minisight_only_uses_smart_subset(self):
        plan = sel.classify_paths([
            'src/ios/MiniSightCore/MiniSightAI.m',
            'src/ios/MiniSightInAppRuntime.swift',
            'scripts/app-release.json',
            'scripts/app-release-validation-only.json',
        ], mode='smart')
        self.assertFalse(plan['run_full'])
        self.assertEqual(plan['groups'], ['minisight', 'update'])
        self.assertTrue(any('test_minisight_music_monitor_20261116.py --require-native' in c for c in plan['commands']))
        self.assertTrue(any('test_single_app_workflow.py' in c for c in plan['commands']))
        self.assertFalse(any('test_quota_160651.py' in c for c in plan['commands']))
        self.assertFalse(any('test_minisight_rhythm_20261125.py' in c for c in plan['commands']))

    def test_provider_only_skips_minisight_and_chat_ui(self):
        plan = sel.classify_paths(['src/ios/Providers/OpenAIProvider.swift'], mode='smart')
        self.assertFalse(plan['run_full'])
        self.assertEqual(plan['groups'], ['providers_quota'])
        self.assertTrue(any('test_quota_160651.py' in c for c in plan['commands']))
        self.assertFalse(any('test_minisight_effects_runtime_20261116.py' in c for c in plan['commands']))

    def test_core_or_workflow_or_pbxproj_falls_back_to_full(self):
        for p in (
            'src/ios/Minis.xcodeproj/project.pbxproj',
            '.github/workflows/openminis-app.yml',
            'deps/build_ish.sh',
            'src/ios/AppState.swift',
        ):
            plan = sel.classify_paths([p], mode='smart')
            self.assertTrue(plan['run_full'], p)

    def test_explicit_full_or_empty_diff_runs_full(self):
        self.assertTrue(sel.classify_paths(['src/ios/MiniSightCore/MiniSightAI.m'], mode='full')['run_full'])
        self.assertTrue(sel.classify_paths([], mode='smart')['run_full'])


if __name__ == '__main__':
    unittest.main(verbosity=2)
