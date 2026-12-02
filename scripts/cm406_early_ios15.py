#!/usr/bin/env python3
"""Run the same actual SwiftUI typechecks that failed in the previous 406 run, earlier.
This is a latency optimisation only: the full source/native gate remains required.
"""
from pathlib import Path
import os, platform, plistlib, shutil, sys, unittest

CASES = (
    'test_provider_list_20261115.ProviderListSwiftTests.test_modified_views_typecheck_for_ios15',
    'test_memory_swiftui_160651.RealSwiftUICompile.test_memory_views_typecheck_for_ios15_5',
    'test_model_group_picker_toolbar_160651.IOSSwiftUITypecheck.test_exact_toolbar_compiles_for_ios15_5',
)

def main():
    sdk=Path(os.environ.get('MINIS_IOS_SDK','/nonexistent'))/'SDKSettings.plist'
    if platform.system()!='Darwin' or not shutil.which('xcrun') or not sdk.is_file():
        raise SystemExit('Apple toolchain and the pinned 15.5 device SDK are required')
    if plistlib.loads(sdk.read_bytes()).get('Version')!='15.5':raise SystemExit('Wrong SDK')
    suite=unittest.defaultTestLoader.loadTestsFromNames(CASES)
    result=unittest.TextTestRunner(stream=sys.stdout,verbosity=2).run(suite)
    if result.testsRun!=len(CASES) or result.skipped or result.expectedFailures or not result.wasSuccessful():
        raise SystemExit('Early iOS 15.5 UI regressions did not all execute successfully')
    print('EARLY_IOS155_SWIFTUI_OK: all three original compile checks passed',flush=True)

if __name__=='__main__': main()
