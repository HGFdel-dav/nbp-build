"""Offline recipe/shell regression, NOT an Apple compile or SDK observation.

The real Bash arrays, pipelines and cm406_effective_sdk.py verifier run locally.
Only the two native tool boundaries and literal SDK path are replaced with
explicit temporary fixtures; no network, CI, signing, device or package build.
"""
import json
import os
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile
import textwrap
import unittest
from unittest import mock

from cm406_effective_sdk import commands

ROOT = Path(__file__).resolve().parents[1]
PINNED_SDK = '/Applications/Xcode_26.0.1.app/Contents/Developer/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS26.0.sdk'
LEGACY = r'''set -o pipefail
# Historical reviewed single-command recipe; not a general shell fixture.
test -n "$MINIS_IOS_SDK"
xcodebuild -project src/ios/Minis.xcodeproj -scheme Minis \
  -configuration Release -sdk "$MINIS_IOS_SDK" -destination 'generic/platform=iOS' \
  -derivedDataPath DerivedData -clonedSourcePackagesDirPath SPMCache \
  -parallelizeTargets -jobs 4 CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY='' \
  CURRENT_PROJECT_VERSION=160652 \
  MINISIGHT_RHYTHM_PAIR=1 \
  SWIFT_OPTIMIZATION_LEVEL=-Osize build 2>&1 | tee build-v64r.log
'''


def public_recipe():
    workflow = (ROOT / '.github/workflows/openminis-app.yml').read_text()
    return textwrap.dedent(workflow.split('name: Build fixed v64 repair source', 1)[1]
                           .split('run: |\n', 1)[1].split('      - name:', 1)[0])


class RecipeContracts(unittest.TestCase):
    def test_current_workflow_splits_without_duplicate_build_or_probe(self):
        with mock.patch('cm406_effective_sdk.subprocess.check_output') as output, \
                mock.patch('cm406_effective_sdk.subprocess.run') as run:
            probe, build = commands(public_recipe())
        output.assert_not_called()
        run.assert_not_called()
        self.assertEqual(probe.count('/usr/bin/xcodebuild '), 1)
        self.assertEqual(build.count('/usr/bin/xcodebuild '), 1)
        self.assertEqual(probe.count('-showBuildSettings -json'), 1)
        self.assertEqual(probe.count('python3 scripts/cm406_effective_sdk.py'), 1)
        self.assertNotIn(' build 2>&1', probe)
        self.assertEqual(build.count(' build 2>&1 | tee build-v64r.log'), 1)
        self.assertNotIn('-showBuildSettings', build)
        self.assertNotIn('app-build-settings.json', build)
        self.assertNotIn('python3 ', build)
        self.assertEqual(probe.split(' -showBuildSettings')[0], build.split(' build 2>&1')[0])
        for stage in (probe, build):
            for guard in ('set -euo pipefail', 'APP_ARGS=(',
                          'APP_IOS_SDK=$(/usr/bin/xcrun --sdk iphoneos --show-sdk-path)',
                          'test "$(/usr/bin/xcrun --sdk iphoneos --show-sdk-version)" = \'26.0\'',
                          PINNED_SDK, '-configuration Release', '-sdk "$APP_IOS_SDK"',
                          'SDKROOT="$APP_IOS_SDK"', "'generic/platform=iOS'"):
                self.assertIn(guard, stage)
        self.assertIn('MINIS_IOS_SDK="$APP_IOS_SDK" python3 scripts/cm406_effective_sdk.py < app-build-settings.json', probe)

    def test_only_indentation_blanks_and_full_line_comments_are_ignored(self):
        body = public_recipe()
        decorated = '\n# review annotation\n' + '\n'.join('  ' + x + '  ' for x in body.splitlines()) + '\n\n'
        self.assertEqual(commands(decorated), commands(body))

    def test_public_recipe_mutations_fail_closed(self):
        body = public_recipe()
        replacements = [
            ('set -euo pipefail', 'set -o pipefail'),
            ('/usr/bin/xcrun', 'xcrun'),
            ('/usr/bin/xcodebuild', 'xcodebuild'),
            ("= '26.0'", "= '15.5'"),
            ("= '26.0'", "= '26.2'"),
            (PINNED_SDK, '/unreviewed/iPhoneOS26.0.sdk'),
            ('APP_IOS_SDK=$(/usr/bin/xcrun --sdk iphoneos --show-sdk-path)', 'APP_IOS_SDK="$MINIS_IOS_SDK"'),
            ('-sdk "$APP_IOS_SDK"', '-sdk "$MINIS_IOS_SDK"'),
            ('SDKROOT="$APP_IOS_SDK"', 'SDKROOT="$MINIS_IOS_SDK"'),
            ('SDKROOT="$APP_IOS_SDK"', ''),
            ('MINIS_IOS_SDK="$APP_IOS_SDK" python3', 'python3'),
            ('-configuration Release', '-configuration Debug'),
            ("'generic/platform=iOS'", "'generic/platform=iOS Simulator'"),
            ('CURRENT_PROJECT_VERSION=160652', 'CURRENT_PROJECT_VERSION=999999'),
            ('SWIFT_OPTIMIZATION_LEVEL=-Osize', 'SWIFT_OPTIMIZATION_LEVEL=-Osize IPHONEOS_DEPLOYMENT_TARGET=16.0'),
            ('"${APP_ARGS[@]}"', '${APP_ARGS[*]}'),
            ('-showBuildSettings -json', '-showBuildSettings'),
            ('> app-build-settings.json', '>> app-build-settings.json'),
            ('< app-build-settings.json', '< stale-build-settings.json'),
            ('scripts/cm406_effective_sdk.py', 'scripts/unreviewed.py'),
            ('build-v64r.log', 'unreviewed.log'),
            (' | tee build-v64r.log', ' | tee build-v64r.log || true'),
        ]
        for old, new in replacements:
            with self.subTest(old=old, new=new):
                self.assertIn(old, body)
                with self.assertRaisesRegex(ValueError, 'unrecognized formal Release recipe'):
                    commands(body.replace(old, new))
        for changed in (body + '\necho unexpected\n', 'echo unexpected\n' + body,
                        body + body, body.replace('APP_ARGS=(', 'APP_ARGS=($(echo unsafe))\nAPP_ARGS=('),
                        body.replace('test "$APP_IOS_SDK"', 'true # test "$APP_IOS_SDK"')):
            with self.subTest(changed=changed), self.assertRaises(ValueError):
                commands(changed)

    def test_reviewed_legacy_recipe_remains_supported(self):
        probe, build = commands(LEGACY)
        self.assertEqual(probe.split(' -showBuildSettings')[0], build.split(' build 2>&1')[0])
        for stage in (probe, build):
            self.assertEqual(stage.count('xcodebuild '), 1)
            self.assertEqual(stage.count('SDKROOT="$MINIS_IOS_SDK"'), 1)
        self.assertNotIn(' build 2>&1', probe)
        self.assertNotIn('-showBuildSettings', build)
        self.assertIn('-showBuildSettings -json | python3 scripts/cm406_effective_sdk.py', probe)

    def test_legacy_is_not_an_arbitrary_shell_escape(self):
        for body in ('', 'echo xcodebuild build 2>&1 | tee build-v64r.log', LEGACY + LEGACY,
                     LEGACY + '\ntrue', 'echo unsafe\n' + LEGACY,
                     LEGACY.replace('build-v64r.log', 'unreviewed.log'),
                     LEGACY.replace('-configuration Release', '-configuration Debug'),
                     LEGACY.replace('-sdk "$MINIS_IOS_SDK"', '-sdk iphoneos15.5'),
                     LEGACY.replace('test -n "$MINIS_IOS_SDK"', 'true'),
                     LEGACY.replace('MINISIGHT_RHYTHM_PAIR=1', 'MINISIGHT_RHYTHM_PAIR=1; echo unsafe')):
            with self.subTest(body=body), self.assertRaises(ValueError):
                commands(body)


FAKE_TOOL = r'''import json, os, sys
from pathlib import Path
name = Path(sys.argv[0]).name
with open(os.environ['FIXTURE_LOG'], 'a') as f:
    f.write(json.dumps({'tool': name, 'args': sys.argv[1:], 'sdk_env': os.environ.get('MINIS_IOS_SDK')}) + '\n')
if name == 'xcrun':
    if sys.argv[1:] == ['--sdk', 'iphoneos', '--show-sdk-path']:
        print(os.environ.get('SELECTED_SDK', os.environ['FIXTURE_SDK']))
    elif sys.argv[1:] == ['--sdk', 'iphoneos', '--show-sdk-version']:
        print(os.environ.get('SELECTED_VERSION', '26.0'))
    else:
        raise SystemExit(91)
elif name == 'xcodebuild':
    if sys.argv[-2:] == ['-showBuildSettings', '-json']:
        if os.environ.get('SETTINGS_RC'):
            raise SystemExit(int(os.environ['SETTINGS_RC']))
        if os.environ.get('INVALID_JSON'):
            print('not-json')
        else:
            settings = dict(SDKROOT=os.environ['FIXTURE_SDK'], SDK_NAME='iphoneos26.0', SDK_VERSION='26.0',
                            PLATFORM_NAME='iphoneos', CONFIGURATION='Release', IPHONEOS_DEPLOYMENT_TARGET='15.5')
            settings.update(json.loads(os.environ.get('SETTINGS_PATCH', '{}')))
            print(json.dumps([dict(target='Minis', buildSettings=settings)]))
    elif sys.argv[-1:] == ['build']:
        print('OFFLINE FIXTURE ONLY: not an Apple compilation')
        raise SystemExit(int(os.environ.get('BUILD_RC', '0')))
    else:
        raise SystemExit(92)
else:
    raise SystemExit(93)
'''


class RealShellFixtures(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix='cm406-public-recipe-')
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.sdk = self.root / 'stock SDK with spaces'
        self.sdk.mkdir()
        self.log = self.root / 'events.jsonl'
        (self.root / 'scripts').mkdir()
        (self.root / 'scripts/cm406_effective_sdk.py').write_bytes((ROOT / 'scripts/cm406_effective_sdk.py').read_bytes())
        for name in ('xcrun', 'xcodebuild'):
            tool = self.root / name
            tool.write_text('#!' + sys.executable + '\n' + FAKE_TOOL)
            tool.chmod(0o755)
        # Substitute native boundaries and the literal stock path only in the
        # test harness. Production commands() never substitutes or calls tools.
        self.stages = []
        for stage in commands(public_recipe()):
            self.assertEqual(stage.count(PINNED_SDK), 1)
            stage = stage.replace(PINNED_SDK, str(self.sdk))
            for name in ('xcrun', 'xcodebuild'):
                stage = stage.replace('/usr/bin/' + name, shlex.quote(str(self.root / name)))
            self.stages.append(stage)
        self.env = dict(PATH=os.defpath, HOME=str(self.root), PYTHONDONTWRITEBYTECODE='1',
                        MINIS_IOS_SDK='/separate/regression/iPhoneOS15.5.sdk',
                        FIXTURE_SDK=str(self.sdk), FIXTURE_LOG=str(self.log))
        # The real settings command must overwrite, not reuse, this stale data.
        (self.root / 'app-build-settings.json').write_text('stale-not-json')

    def run_stage(self, index, **changes):
        return subprocess.run(['/bin/bash', '-c', self.stages[index]], cwd=self.root,
                              env={**self.env, **changes}, stdin=subprocess.DEVNULL,
                              capture_output=True, text=True, timeout=30)

    def dispatch(self, **changes):
        # The actual driver already gates its second shell call on probe success;
        # its old/new integration suites exercise that production control flow.
        results = []
        for index in range(2):
            results.append(self.run_stage(index, **changes))
            if results[-1].returncode:
                break
        return results

    def events(self, tool=None):
        events = [json.loads(s) for s in self.log.read_text().splitlines()] if self.log.exists() else []
        return [e for e in events if tool is None or e['tool'] == tool]

    def test_bash_arrays_actual_verifier_and_exactly_one_build(self):
        results = self.dispatch()
        self.assertEqual([r.returncode for r in results], [0, 0], str(results))
        self.assertIn('PASS Minis Release effective stock SDK26.0 and minOS15.5', results[0].stdout)
        self.assertNotIn('OFFLINE FIXTURE', results[0].stdout)
        self.assertIn('OFFLINE FIXTURE ONLY', results[1].stdout)
        calls = self.events('xcodebuild')
        self.assertEqual(len(calls), 2)
        self.assertEqual(calls[0]['args'][-2:], ['-showBuildSettings', '-json'])
        self.assertEqual(calls[1]['args'][-1:], ['build'])
        self.assertEqual(calls[0]['args'][:-2], calls[1]['args'][:-1])
        for call in calls:
            args = call['args']
            self.assertEqual(args[args.index('-sdk') + 1], str(self.sdk))
            self.assertEqual(args.count('SDKROOT=' + str(self.sdk)), 1)
            self.assertEqual(args[args.index('-destination') + 1], 'generic/platform=iOS')
            self.assertEqual(call['sdk_env'], self.env['MINIS_IOS_SDK'])
        self.assertEqual(len(self.events('xcrun')), 4)
        self.assertIn('OFFLINE FIXTURE ONLY', (self.root / 'build-v64r.log').read_text())

    def test_wrong_stock_discovery_stops_before_xcodebuild(self):
        for changes in ({'SELECTED_VERSION': '15.5'}, {'SELECTED_VERSION': '26.2'},
                        {'SELECTED_SDK': '/other/iPhoneOS26.0.sdk'}):
            with self.subTest(changes=changes):
                results = self.dispatch(**changes)
                self.assertEqual(len(results), 1)
                self.assertNotEqual(results[0].returncode, 0)
                self.assertEqual(self.events('xcodebuild'), [])

    def test_settings_command_failure_stops_before_verifier_or_build(self):
        results = self.dispatch(SETTINGS_RC='72')
        self.assertEqual([r.returncode for r in results], [72])
        self.assertNotIn('PASS Minis', results[0].stdout)
        self.assertEqual(len(self.events('xcodebuild')), 1)
        self.assertFalse((self.root / 'build-v64r.log').exists())

    def test_real_verifier_rejects_wrong_sdk_or_minimum_before_build(self):
        for patch in ({'SDK_VERSION': '15.5'}, {'SDK_VERSION': '26.2'},
                      {'SDK_NAME': 'iphoneos15.5'}, {'IPHONEOS_DEPLOYMENT_TARGET': '16.0'},
                      {'IPHONEOS_DEPLOYMENT_TARGET': '15.6'}, {'SDKROOT': '/'},
                      {'CONFIGURATION': 'Debug'}, {'PLATFORM_NAME': 'iphonesimulator'}):
            with self.subTest(patch=patch):
                before = len(self.events('xcodebuild'))
                results = self.dispatch(SETTINGS_PATCH=json.dumps(patch))
                self.assertEqual(len(results), 1)
                self.assertNotEqual(results[0].returncode, 0)
                self.assertIn('Minis effective SDK mismatch', results[0].stderr)
                self.assertEqual(len(self.events('xcodebuild')), before + 1)
                self.assertFalse((self.root / 'build-v64r.log').exists())

    def test_invalid_json_never_reuses_stale_settings_or_builds(self):
        results = self.dispatch(INVALID_JSON='1')
        self.assertEqual(len(results), 1)
        self.assertNotEqual(results[0].returncode, 0)
        self.assertIn('JSONDecodeError', results[0].stderr)
        self.assertEqual(len(self.events('xcodebuild')), 1)
        self.assertFalse((self.root / 'build-v64r.log').exists())

    def test_build_failure_propagates_through_tee_without_retry(self):
        results = self.dispatch(BUILD_RC='73')
        self.assertEqual([r.returncode for r in results], [0, 73])
        self.assertEqual(len(self.events('xcodebuild')), 2)
        self.assertEqual(sum(e['args'][-1:] == ['build'] for e in self.events('xcodebuild')), 1)

    def test_build_shell_rechecks_stock_sdk_without_repeating_probe(self):
        probe = self.run_stage(0)
        self.assertEqual(probe.returncode, 0, probe.stdout + probe.stderr)
        build = self.run_stage(1, SELECTED_VERSION='26.2')
        self.assertNotEqual(build.returncode, 0)
        self.assertEqual(len(self.events('xcodebuild')), 1)
        self.assertFalse((self.root / 'build-v64r.log').exists())


if __name__ == '__main__':
    unittest.main(verbosity=2)
