"""Exact inverse of reviewed 436 gates and local AOJIT build-only wiring."""
import hashlib
PRIOR_SHA = 'dd6067c2da4ca7107a430e957ead075ca81db2d0a60d901af271e6be5ae4dcb7'
BASE436_SHA = '7836e22ff09aac7938b277ae3f41865ea5f09f2f82324d14a5f93e51b93efe99'
CURRENT_SHA = '4efa12763a30d66e356505d64b228101806a51debc03c37f3da51744626867e8'
PRE_UNAME_CACHE = '          key: native-v64r-ios15.5-compat429-e6521d9-${{ runner.arch }}-${{ hashFiles(\'deps/build_*.sh\', \'deps/rclone-mobile/**\', \'deps/prepare_alpine_rootfs.sh\', \'.gitmodules\') }}\n'
CURRENT_UNAME_CACHE = '          key: native-v64r-ios15.5-compat429-e6521d9-uname-bounded-${{ runner.arch }}-${{ hashFiles(\'deps/build_*.sh\', \'deps/rclone-mobile/**\', \'deps/prepare_alpine_rootfs.sh\', \'.gitmodules\', \'scripts/patch_ish_uname.py\') }}\n'
UNAME_STEP = '''      - name: Apply bounded iSH hostname copy fix
        if: env.APP_MODE == 'build'
        run: |
          python3 scripts/patch_ish_uname.py --apply deps/ish
          python3 scripts/test_ish_uname_patch_20261223.py
          python3 -B scripts/test_aojit_workload_patches.py
'''
CURRENT_EVIDENCE_PATHS = '''            ci-evidence/
            ${{ runner.temp }}/aojit/logs/record-summary.txt
            ${{ runner.temp }}/aojit/logs/record-*.txt
            ${{ runner.temp }}/aojit/logs/workload-*.log
            ${{ runner.temp }}/aojit/logs/apk.log
            ${{ runner.temp }}/aojit/logs/apk-installed.txt
            ${{ runner.temp }}/aojit/logs/package-commands.txt
            SHA256SUMS
'''
STAGE_RELEASE_EVIDENCE_STEP = '''      - name: Stage exact release evidence at artifact root
        if: success() && env.APP_MODE == 'build'
        run: |
          set -euo pipefail
          mkdir -p "$RUNNER_TEMP/single-release-evidence"
          install -m 0644 ipa-verification.json "$RUNNER_TEMP/single-release-evidence/ipa-verification.json"
          install -m 0644 SHA256SUMS "$RUNNER_TEMP/single-release-evidence/SHA256SUMS"
'''
DIAGNOSTIC_STEP = '''      - name: Upload build diagnostics
        id: diagnostics
        if: always()
        uses: actions/upload-artifact@v4
        with:
          name: Minis-v64r-build-diagnostics-${{ github.run_id }}-${{ github.run_attempt }}
          path: |
            build-v64r.log
            minos-v64r.txt
            vad-signing-identity.json
            ipa-verification.json
            SHA256SUMS
            ci-evidence/
            ${{ runner.temp }}/aojit/logs/record-summary.txt
            ${{ runner.temp }}/aojit/logs/record-*.txt
            ${{ runner.temp }}/aojit/logs/workload-*.log
            ${{ runner.temp }}/aojit/logs/apk.log
            ${{ runner.temp }}/aojit/logs/apk-installed.txt
            ${{ runner.temp }}/aojit/logs/package-commands.txt
          if-no-files-found: ignore
          retention-days: 14
'''
BASE_DIAGNOSTIC_STEP = '''      - name: Upload build evidence
        id: evidence
        if: always()
        uses: actions/upload-artifact@v4
        with:
          name: Minis-v64r-build-evidence
          path: |
            build-v64r.log
            minos-v64r.txt
            vad-signing-identity.json
            ipa-verification.json
            ci-evidence/
            SHA256SUMS
          if-no-files-found: ignore
          retention-days: 14
'''
BASE_EVIDENCE_PATHS = '''            ci-evidence/
            SHA256SUMS
'''
RELEASE_EVIDENCE_STEP = '''      - name: Upload build evidence
        id: evidence
        if: success() && env.APP_MODE == 'build'
        uses: actions/upload-artifact@v4
        with:
          name: Minis-v64r-build-evidence
          # Both files share this one directory, so upload-artifact's common
          # root is single-release-evidence; the archive contains the two
          # filenames at ZIP root as required by single_repo_release._receive.
          path: |
            ${{ runner.temp }}/single-release-evidence/ipa-verification.json
            ${{ runner.temp }}/single-release-evidence/SHA256SUMS
          if-no-files-found: error
          retention-days: 14
'''

# Exact additions that distinguish the reviewed 436 candidate from 435.
ADDITIONS = (
'''          python3 -B scripts/test_priority_six_local_20261220.py
          "$RUNNER_TEMP/openminis-workflow-tools/bin/python" scripts/test_priority_six_ci_436.py
''',
'''      - name: Verify first-six native recovery and secret-decoding policies
        if: env.APP_MODE == 'build'
        run: |
          set -euo pipefail
          python3 -B scripts/test_priority_six_local_20261220.py --require-native --emit-native ci-evidence/priority-six/main.swift --result ci-evidence/priority-six/native.json
          "$RUNNER_TEMP/openminis-workflow-tools/bin/python" scripts/test_priority_six_ci_436.py
''',
)

# Exact local 437 build-only additions/replacements, reversed before the 436 inverse.
PUBLISH_INPUT = '''      publish_release:
        description: 'Publish the verified IPA to beta-latest; leave false for build-and-verify only'
        required: false
        default: false
        type: boolean
'''
CURRENT_AOJIT_INPUT = '''      aojit_run_id:
        description: 'Optional successful AOJIT image-only workflow run ID; blank means record the pinned current APK baseline in this app build'
        required: false
        default: ''
        type: string
'''
OLD_AOJIT_INPUT = '''      aojit_run_id:
        description: 'Optional successful AOJIT image-only workflow run ID; blank means no AOT images'
        required: false
        default: ''
        type: string
'''
CURRENT_TOOLS = '''      - name: Install build tools
        if: env.APP_MODE == 'build'
        run: |
          if ! test -f src/ios/Configs/ProviderCustomization.xcconfig; then
            cp src/ios/Configs/ProviderCustomization.xcconfig.example src/ios/Configs/ProviderCustomization.xcconfig
          fi
          brew install meson ninja pkg-config nasm llvm lld libarchive ccache openssl@3
          echo "$(brew --prefix llvm)/bin" >> "$GITHUB_PATH"
          echo "$(brew --prefix lld)/bin" >> "$GITHUB_PATH"
          python3 -m venv "$RUNNER_TEMP/aojit-tools"
          "$RUNNER_TEMP/aojit-tools/bin/python" -m pip install --disable-pip-version-check tqdm==4.67.1
          echo "$RUNNER_TEMP/aojit-tools/bin" >> "$GITHUB_PATH"
          command -v meson
          command -v ninja
          command -v pkg-config
          command -v nasm
'''
BASE_TOOLS = '''      - name: Install build tools
        if: env.APP_MODE == 'build'
        run: |
          if ! test -f src/ios/Configs/ProviderCustomization.xcconfig; then
            cp src/ios/Configs/ProviderCustomization.xcconfig.example src/ios/Configs/ProviderCustomization.xcconfig
          fi
          if [ "${{ steps.native.outputs.cache-hit }}" = "true" ] && [ -f deps/alpine-rootfs.tar.gz ] && [ -d deps/frameworks ] && [ -d deps/libs ]; then
            echo "Native deps cache hit; skipping brew install of native build tools."
            exit 0
          fi
          brew install meson ninja pkg-config nasm llvm lld libarchive ccache
          echo "$(brew --prefix llvm)/bin" >> "$GITHUB_PATH"
          echo "$(brew --prefix lld)/bin" >> "$GITHUB_PATH"
          command -v meson
          command -v ninja
          command -v pkg-config
          command -v nasm
'''
AOJIT_STEPS = (
'''      - name: Fetch and verify optional AOJIT image archive
        if: env.APP_MODE == 'build' && inputs.aojit_run_id != ''
        env:
          GH_TOKEN: ${{ github.token }}
          AOJIT_RUN_ID: ${{ inputs.aojit_run_id }}
        run: |
          set -euo pipefail
          test -d deps/libs
          EXPECTED_ISH="$(git -C deps/ish rev-parse HEAD)"
          python3 scripts/verify_aojit_artifact.py fetch "$AOJIT_RUN_ID" "$EXPECTED_ISH" "$RUNNER_TEMP/aojit-input" \\
            | tee "$RUNNER_TEMP/aojit-artifact-verification.txt"
          install -m 0644 "$RUNNER_TEMP/aojit-input/payload/libish_aot.a" deps/libs/libish_aot.a
          cmp "$RUNNER_TEMP/aojit-input/payload/libish_aot.a" deps/libs/libish_aot.a
''',
'''      - name: Record current-baseline AOJIT images and assemble archive
        if: env.APP_MODE == 'build' && inputs.aojit_run_id == ''
        run: |
          set -euo pipefail
          test -d deps/libs
          PATH="$RUNNER_TEMP/aojit-tools/bin:$PATH" bash scripts/record_aojit_macos.sh "$RUNNER_TEMP/aojit"
''')


def reviewed435_workflow(raw):
    digest = hashlib.sha256(raw).hexdigest()
    if digest == PRIOR_SHA:
        return raw
    if digest != CURRENT_SHA:
        raise ValueError('unreviewed 437/AOJIT workflow delta')
    if raw.count(STAGE_RELEASE_EVIDENCE_STEP.encode()) != 1:
        raise ValueError('flat release staging step missing/duplicate')
    raw = raw.replace(STAGE_RELEASE_EVIDENCE_STEP.encode(), b'', 1)
    if raw.count(DIAGNOSTIC_STEP.encode()) != 1:
        raise ValueError('build diagnostic artifact step missing/duplicate')
    raw = raw.replace(DIAGNOSTIC_STEP.encode(), BASE_DIAGNOSTIC_STEP.encode(), 1)
    if raw.count(RELEASE_EVIDENCE_STEP.encode()) != 1:
        raise ValueError('flat release evidence step missing/duplicate')
    raw = raw.replace(RELEASE_EVIDENCE_STEP.encode(), b'', 1)
    if raw.count(CURRENT_UNAME_CACHE.encode()) != 1:
        raise ValueError('bounded iSH native cache key missing/duplicate')
    raw = raw.replace(CURRENT_UNAME_CACHE.encode(), PRE_UNAME_CACHE.encode(), 1)
    if raw.count(UNAME_STEP.encode()) != 1:
        raise ValueError('bounded iSH hostname step missing/duplicate')
    raw = raw.replace(UNAME_STEP.encode(), b'', 1)
    if raw.count(CURRENT_AOJIT_INPUT.encode()) != 1:
        raise ValueError('AOJIT run input missing/duplicate')
    raw = raw.replace(CURRENT_AOJIT_INPUT.encode(), b'', 1)
    if raw.count(CURRENT_TOOLS.encode()) != 1:
        raise ValueError('AOJIT tool install replacement missing/duplicate')
    raw = raw.replace(CURRENT_TOOLS.encode(), BASE_TOOLS.encode(), 1)
    if raw.count(PUBLISH_INPUT.encode()) != 1:
        raise ValueError('publish opt-in input missing/duplicate')
    raw = raw.replace(PUBLISH_INPUT.encode(), b'', 1)
    if raw.count(b'      inputs.publish_release == true &&\n') != 1:
        raise ValueError('build-only publication guard missing/duplicate')
    raw = raw.replace(b'      inputs.publish_release == true &&\n', b'', 1)
    for text in AOJIT_STEPS:
        chunk = text.encode()
        if raw.count(chunk) != 1:
            raise ValueError('AOJIT workflow step missing/duplicate')
        raw = raw.replace(chunk, b'', 1)
    if hashlib.sha256(raw).hexdigest() != BASE436_SHA:
        raise ValueError('local AOJIT inverse differs from reviewed 436 workflow')
    for text in ADDITIONS:
        chunk = text.encode()
        if raw.count(chunk) != 1:
            raise ValueError('436 exact addition missing/duplicate')
        raw = raw.replace(chunk, b'', 1)
    if hashlib.sha256(raw).hexdigest() != PRIOR_SHA:
        raise ValueError('workflow inverse differs from reviewed 435 workflow')
    return raw

# Exact build438-only inverse for the TrollStore/iSH runtime-JIT addition.
_reviewed435_workflow_437 = reviewed435_workflow
JIT_CACHE_438 = '''          key: native-v64r-ios15.5-runtimejit-aojit-${{ runner.arch }}-${{ hashFiles('deps/build_*.sh', 'deps/rclone-mobile/**', 'deps/prepare_alpine_rootfs.sh', '.gitmodules', 'scripts/patch_ish_uname.py', 'scripts/patch_ish_runtime_jit.py') }}
'''
JIT_STEP_438 = '''      - name: Apply bounded iSH hostname copy fix and runtime JIT gate
        if: env.APP_MODE == 'build'
        run: |
          python3 scripts/patch_ish_uname.py --apply deps/ish
          python3 scripts/patch_ish_runtime_jit.py --apply deps/ish
          python3 scripts/patch_ish_uname.py --verify deps/ish
          python3 scripts/test_ish_uname_patch_20261223.py
          python3 scripts/test_ish_runtime_jit_patch.py
          python3 -B scripts/test_aojit_workload_patches.py
'''
# Exact current source checks shared with the fake-executor order tests. These
# commands must stay contiguous, once, ahead of the mode split in build438.
PARITY_GATES_438 = (
    'V64R_REQUIRE_SWIFT=1 python3 scripts/test_container_dns_20261225.py',
    'python3 scripts/test_backup_secrets_tolerant_20261225.py',
    'python3 scripts/test_backup_restore_parity_20261225.py',
    'python3 scripts/test_upload_policy_soul_envitems_20261225.py',
    'python3 scripts/test_cloud_sync_unlock_reload_20261225.py',
    'python3 scripts/test_envvar_protected_data_gate_20261225.py',
    'python3 scripts/test_envvar_deeplink_edit_20261225.py',
    'python3 scripts/test_minis_config_permission_gate_20261226.py',
    'python3 checks/test_scheduled_preset_contract.py',
    'python3 scripts/test_scheduled_preset_runtime_wiring_20261226.py',
    'V64R_REQUIRE_SWIFT=1 python3 scripts/test_scheduled_preset_native_20261226.py',
    'python3 scripts/test_scheduled_task_detail_contract_20261226.py',
    'python3 scripts/test_browser_ua_alias_readback_20261226.py',
    'python3 scripts/test_browser_read_guard_20261226.py',
    'python3 scripts/test_offload_permission_labels_20261226.py',
    'node scripts/test_browser_headless_ui_20261226.js',
    'python3 scripts/test_voice_send_wait_wiring_20261225.py',
    'V64R_REQUIRE_SWIFT=1 python3 scripts/test_background_task_notification_outcome_20261226.py',
    'V64R_REQUIRE_SWIFT=1 python3 scripts/test_subagent_budget_clock_20261226.py',
    'V64R_REQUIRE_SWIFT=1 python3 scripts/test_config_readable_summary_20261226.py',
    'swift src/ios/MinisTests/Standalone/VoiceSendGateTests.swift',
    'swift src/ios/MinisTests/Standalone/ScheduledJobPersistTests.swift',
    'swift src/ios/MinisTests/Standalone/SyncApplyIdempotentTests.swift',
    'swift src/ios/MinisTests/Standalone/CloudSyncReloadScopeTests.swift',
    'python3 scripts/test_faceid_timeout_localization_20261226.py',
    'python3 scripts/test_font_settings_first_unlock_20261226.py',
)

HISTORY_INPUTS_438 = b'''          # Restore fixed test-history inputs from this repository, never App source.
          # The verifier permits only the pinned side commit and leaves HEAD unchanged.
          python3 scripts/cm406_history.py
'''


def reviewed435_workflow(raw):
    # Only undo this exact build438 JIT delta, then pass the original strict
    # 437 workflow inverse; every unreviewed change is still rejected by hash.
    if hashlib.sha256(raw).hexdigest() in (PRIOR_SHA, CURRENT_SHA):
        return _reviewed435_workflow_437(raw)
    history_anchor = HISTORY_INPUTS_438 + b"          git log -1 --format='%H %s'\n"
    if raw.count(HISTORY_INPUTS_438) != 1 or raw.count(history_anchor) != 1:
        raise ValueError('fixed test-history preparation missing/duplicate/moved')
    raw = raw.replace(HISTORY_INPUTS_438, b'', 1)
    bounded_checkout = b'          fetch-depth: 2000\n          fetch-tags: false'
    if raw.count(bounded_checkout) != 3:
        raise ValueError('bounded main-only checkout configuration missing/duplicate')
    raw = raw.replace(bounded_checkout, b'          fetch-depth: 0')
    runner = b'    runs-on: macos-15\n    environment: private-build'
    if raw.count(runner) != 1:
        raise ValueError('Apple silicon macOS build runner configuration missing/duplicate')
    # Pin both complete steps, including conditions and timeouts. The historical
    # inverse must not erase a moved guard, changed commands or adjacent steps.
    steps = (
        (b'Check Apple silicon build environment', b'Prepare fixed iOS 15.5 SDK for source gate',
         '378d9e909d4b895a77bdb04817413f7ec435c71412ecde8628d4728052f01dc6', b''),
        (b'Install build tools', b'Apply bounded iSH hostname copy fix and runtime JIT gate',
         'a48e4d07d0b34e5c2f0a3c418fd12cd7344b2ec4d430e021aad00b4f75c43326', CURRENT_TOOLS.encode()),
    )
    for name, following, digest, previous in steps:
        start, end = (b'      - name: ' + n + b'\n' for n in (name, following))
        if raw.count(start) != 1 or raw.count(end) != 1:
            raise ValueError('Apple silicon build step missing/duplicate')
        i, j = raw.index(start), raw.index(end)
        if i >= j or hashlib.sha256(raw[i:j]).hexdigest() != digest:
            raise ValueError('unreviewed Apple silicon build step: ' + name.decode())
        raw = raw[:i] + previous + raw[j:]
    source_gate_chunk = b'''          # Runtime JIT must be rooted in the exact TrollStore-gated source patch;\n          # verify the patch recipe before the native iSH build applies it.\n          python3 scripts/test_runtime_jit_integration.py\n          python3 scripts/test_ish_runtime_jit_patch.py --source-only\n'''
    if raw.count(source_gate_chunk) != 1:
        raise ValueError('build438 source JIT gate missing/duplicate')
    raw = raw.replace(source_gate_chunk, b'', 1)
    integrated_gate = b'''          python3 scripts/test_build438_integrated_contract_20261225.py
          python3 scripts/test_turn_limit_error_classification_20261225.py
          python3 scripts/test_ordinary_retry_hints_20261225.py
          python3 scripts/test_ordinary_resume_20261225.py
          python3 scripts/test_error_preservation432_ordinary_projection_20261225.py
'''
    parity = b''.join(('          ' + command + '\n').encode() for command in PARITY_GATES_438)
    if hashlib.sha256(parity).hexdigest() != '59203e2b882e13efeb726f441fb452409c1155d24d7c8616e4a31305f6fb781d':
        raise ValueError('unreviewed build438 parity gate list')
    first, rest = integrated_gate.split(b'\n', 1)
    integrated_gate = first + b'\n' + parity + rest
    if raw.count(integrated_gate) != 1:
        raise ValueError('build438 integrated source gate missing/duplicate')
    raw = raw.replace(integrated_gate, b'', 1)
    if raw.count(JIT_CACHE_438.encode()) != 1 or raw.count(JIT_STEP_438.encode()) != 1:
        raise ValueError('build438 JIT workflow delta missing/duplicate')
    raw = raw.replace(JIT_CACHE_438.encode(), CURRENT_UNAME_CACHE.encode(), 1)
    raw = raw.replace(JIT_STEP_438.encode(), UNAME_STEP.encode(), 1)
    if raw.count(b'CURRENT_PROJECT_VERSION=160653') != 1:
        raise ValueError('build438 package version missing/duplicate')
    raw = raw.replace(b'CURRENT_PROJECT_VERSION=160653', b'CURRENT_PROJECT_VERSION=160652', 1)
    return _reviewed435_workflow_437(raw)
