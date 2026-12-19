#!/usr/bin/env python3
"""Select macOS/Linux CI test scripts by changed paths to cut private macOS quota.
Never skips security/release/workflow/packaging gates; falls back to FULL when
shared core files change, diff is unavailable, or CI_TEST_MODE=full.
"""
from pathlib import Path
import argparse
import json
import os
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]

# Portable scripts that run cheaply on ubuntu-24.04 (1/10 macOS rate) BEFORE macOS starts.
LINUX_PREFLIGHT = [
    'scripts/test_batch427_required_gates.py',
    'scripts/test_mcp_always_allow_entries_20261213.py',
    'scripts/test_private_update_no_consent_20261213.py',
    'scripts/test_publish_verified_app427.py',
    'scripts/test_cloud_release_controller.py',
    'scripts/test_cloud_release_candidate.py',
    'scripts/test_cloud_release_host.py',
    'scripts/test_single_repo_release.py',
    'scripts/test_single_repo_updater.py',
    'scripts/test_official_soul_3000_port_20261213.py',
    'scripts/test_official_envvar_transfer_port_20261213.py',
    'scripts/test_appstore115_lowrisk_160651.py',
    'scripts/test_official_chat_search_port_20261213.py',
    'scripts/test_chat_search_160651.py',
    'scripts/test_official_i18n_port_20261213.py',
    'scripts/test_official_native_runner_20261213.py',
    'scripts/test_openai_model_pagination_20261212.py',
    'scripts/test_app_release.py',
    'scripts/test_app_release_validation.py',
    'scripts/test_private_release.py',
    'scripts/test_app_release_recovery.py',
    'scripts/test_rhythm_release_pair_20261126.py',
    'scripts/test_minisight_complete_wiring_20261125.py',
    'scripts/test_minisight_daily_actions_20261125.py',
    'scripts/test_minisight_action_upgrade_startup_20261203.py',
    'scripts/test_music_diagnostics_20261128.py',
    'scripts/test_music_lyrics_commit_20261130.py',
    'scripts/test_minisight_direct_execution_20261130.py',
    'scripts/test_minisight_blip_yield_20261130.py',
    'scripts/test_music_animation_clock_20261128.py',
    'scripts/test_music_source_authority_20261128.py',
    'scripts/test_minisight_lyrics_pending_20261127.py',
    'scripts/test_rhythm_transport_health_20261127.py',
    'scripts/test_pet_keyboard_20261127.py',
    'scripts/test_minisight_settings_diagnostics.py',
    'scripts/verify_minisight_integration.py',
]

# Always run on macOS even in smart mode (fast, release/workflow/core safety).
MACOS_ALWAYS = [
    'python3 scripts/test_openai_model_pagination_20261212.py --swift-only',
    'python3 scripts/test_app_release.py',
    'python3 scripts/test_app_release_validation.py',
    'python3 scripts/test_private_release.py',
    'python3 scripts/test_app_release_recovery.py',
    '"$RUNNER_TEMP/openminis-workflow-tools/bin/python" scripts/test_single_app_workflow.py',
    '"$RUNNER_TEMP/openminis-workflow-tools/bin/python" scripts/test_single_repo_workflow.py',
    'python3 scripts/test_single_repo_release.py',
    'python3 scripts/test_single_repo_updater.py --require-native',
    'python3 scripts/test_rhythm_release_pair_20261126.py',
    'python3 scripts/test_minisight_vad_identity_20261117.py --portable-only',
]

# Module-scoped macOS native/source tests.
GROUPS = {
    'minisight': [
        'python3 scripts/test_minisight_blip_wav.py',
        'python3 scripts/test_music_source_authority_20261128.py',
        'python3 scripts/test_music_diagnostics_20261128.py',
        'python3 scripts/test_music_lyrics_commit_20261130.py',
        'python3 scripts/test_minisight_direct_execution_20261130.py',
        'python3 scripts/test_minisight_blip_yield_20261130.py',
        'python3 scripts/test_music_animation_clock_20261128.py',
        'python3 scripts/test_companion_actions_20261128.py',
        'python3 scripts/test_minisight_action_upgrade_startup_20261203.py --require-native',
        'python3 scripts/test_pet_keyboard_20261127.py',
        'python3 scripts/test_minisight_lyrics_pending_20261127.py',
        'python3 scripts/test_rhythm_transport_health_20261127.py',
        'python3 scripts/test_minisight_signal_160651.py',
        'python3 scripts/verify_minisight_integration.py',
        'python3 scripts/test_minisight_settings_diagnostics.py',
        'python3 scripts/test_minisight_shown_toggle_20261106.py',
        'python3 scripts/test_minisight_live_settings_20261106.py',
        'python3 scripts/test_minisight_local_repairs_20261107.py',
        'python3 scripts/test_minisight_pet_paths_20261122.py --mutations',
        'python3 scripts/test_minisight_daily_actions_20261125.py',
        '"$RUNNER_TEMP/openminis-workflow-tools/bin/python" scripts/test_minisight_defaults_settings_20261125.py --require-native',
        'python3 scripts/test_minisight_complete_wiring_20261125.py',
        'python3 scripts/test_minisight_action_import.py --require-native',
        'python3 scripts/test_minisight_action_library_20261116.py --ci',
        'python3 scripts/test_minisight_lyrics_20261116.py --require-native',
        'python3 scripts/test_minisight_music_monitor_20261116.py --require-native',
        'python3 scripts/test_minisight_media_repair_20261119.py --require-native',
        'python3 scripts/test_minisight_wake_retirement_20261119.py --require-native',
        'python3 scripts/test_minisight_music_symbols_20261118.py --require-native',
        'python3 scripts/test_minisight_atlas_restore_20261118.py',
        'python3 scripts/test_minisight_pet_bounds_20261118.py --require-native',
        'python3 scripts/test_minisight_bubble_edge_20261118.py --require-native',
        'python3 scripts/test_minisight_permissions_20261118.py --require-native',
        'python3 scripts/test_minisight_presentation_readback_20261116.py --require-native',
        'V64R_REQUIRE_SWIFT=1 python3 scripts/test_minisight_shown_name_20261117.py',
        'python3 scripts/test_minisight_liveliness_20261116.py --require-ios',
        'python3 scripts/test_minisight_effects_runtime_20261116.py --require-native',
        'python3 scripts/test_minisight_commands_20261129.py --require-native',
    ],
    'chat_ui': [
        'V64R_REQUIRE_SWIFT=1 python3 scripts/test_feature_compile_160651.py',
        'python3 scripts/test_photo_picker_multi_select_160651.py',
        'python3 scripts/test_attachment_preview_160651.py',
        'python3 scripts/test_attachment_send_20261106.py',
        'python3 scripts/test_attachment_share_20261106.py',
        'python3 scripts/test_ask_card_160651.py',
        'python3 scripts/test_export_160651.py',
        'python3 scripts/test_v64r_text_layout.py',
        'python3 scripts/test_v64r_render_contracts.py',
        'python3 scripts/test_stream_text_fade_source.py',
        'V64R_REQUIRE_SWIFT=1 python3 scripts/test_session_picker_display_20261127.py',
        'V64R_REQUIRE_SWIFT=1 python3 scripts/test_v64r_attribute_prefix.py',
        'V64R_REQUIRE_SWIFT=1 python3 scripts/test_v64r_live_assistant.py',
        'python3 scripts/test_host_stable_shrink.py',
        'python3 scripts/test_scroll_deferred_identity.py',
        'python3 scripts/test_longtext_container_layout.py',
        'V64R_REQUIRE_SWIFT=1 python3 scripts/test_thinking_visibility.py',
        'V64R_REQUIRE_SWIFT=1 python3 scripts/test_thinking_resize_source.py',
        'V64R_REQUIRE_SWIFT=1 python3 scripts/test_host_shrink_release.py',
        'python3 scripts/test_text_measure_stability.py',
        'python3 scripts/test_current_textkit_height.py',
        'python3 scripts/test_stream_delivery_160649.py',
        'python3 scripts/test_height_convergence_160649.py',
        'python3 scripts/test_chat_nav_title_stability_20261120.py',
        'python3 scripts/test_ios15_nav_pop_fix_160651.py',
        'python3 scripts/test_notification_tap_flush_160651.py',
        'V64R_REQUIRE_SWIFT=1 python3 scripts/test_session_navigation_20261201.py',
        'python3 scripts/test_composer_rainbow_wave_20261120.py',
        'python3 scripts/test_composer_effects_20261123.py',
        'python3 scripts/test_queued_video_preview_20261116.py --require-native',
    ],
    'compaction': [
        'V64R_REQUIRE_SWIFT=1 python3 scripts/test_v64r_autocompress.py',
        'V64R_REQUIRE_SWIFT=1 python3 scripts/test_turn_compaction_20261127.py',
        'python3 scripts/test_turn_retry_entry_20261212.py --require-native',
        'python3 scripts/test_compact_trace_seams_20261128.py',
        'V64R_REQUIRE_SWIFT=1 python3 scripts/test_compact_lifecycle_trace_20261128.py',
        'V64R_REQUIRE_SWIFT=1 python3 scripts/test_compact_network_trace_20261128.py',
        'V64R_REQUIRE_SWIFT=1 python3 scripts/test_compact_summary_recovery_20261128.py',
    ],
    'providers_quota': [
        'python3 scripts/test_quota_160651.py',
        'python3 scripts/test_quota_balance_priority_160651.py',
        'python3 scripts/test_quota_perkey_userid_160651.py',
        'V64R_REQUIRE_SWIFT=1 python3 scripts/test_relay_quota_protocol_20261113.py',
        'V64R_REQUIRE_SWIFT=1 python3 scripts/test_subscription_billing_20261113.py',
        'V64R_REQUIRE_SWIFT=1 python3 scripts/test_subscription_checkin_20261113.py',
        'V64R_REQUIRE_SWIFT=1 python3 scripts/test_provider_group_order_20261113.py',
        'V64R_REQUIRE_SWIFT=1 python3 scripts/test_provider_list_20261115.py',
        'V64R_REQUIRE_SWIFT=1 python3 scripts/test_provider_pages_perf_20261201.py',
        'python3 scripts/test_chat_api_source_contract_20261127.py',
        'V64R_REQUIRE_SWIFT=1 python3 scripts/test_multikey_scope_20261207.py',
        'V64R_REQUIRE_SWIFT=1 python3 scripts/test_api_format_inline_20261201.py',
        'V64R_REQUIRE_SWIFT=1 python3 scripts/test_claude_code_mask_20261201.py',
        'V64R_REQUIRE_SWIFT=1 python3 scripts/test_model_catalog_160651.py',
        'python3 scripts/test_model_refresh_authoritative_160652.py',
        'python3 scripts/test_multikey_quota_failover_20261105.py',
        'V64R_REQUIRE_SWIFT=1 python3 scripts/test_request_failure_diagnostic.py --native-mutations',
        'python3 scripts/test_request_diag_source_mutants.py',
        'python3 scripts/test_friendly_error_text_160651.py',
        'python3 scripts/test_provider_digest_160651.py',
        'python3 scripts/test_codex_client_mask_20261122.py',
        'python3 scripts/test_error_copy_l10n_160651.py',
        'python3 scripts/test_friendly_error_text_behavior_160651.py',
        'V64R_REQUIRE_SWIFT=1 python3 scripts/test_quota_current_key_20261116.py',
        'V64R_REQUIRE_SWIFT=1 python3 scripts/test_provider_consumption_20261117.py',
        'V64R_REQUIRE_SWIFT=1 python3 scripts/test_quota_detail_repair_20261117.py',
        'V64R_REQUIRE_SWIFT=1 python3 scripts/test_subscription_checkin_no_participation_20261116.py',
        'python3 scripts/test_multikey_160651.py',
        'python3 scripts/test_multikey_persistence_160651.py',
        'python3 scripts/test_multikey_freeze_20261101.py',
    ],
    'update': [
        'python3 scripts/test_inapp_update_160652.py',
        'python3 scripts/test_inapp_update_20261106.py',
        'python3 scripts/test_private_inapp_update.py --require-native',
    ],
    'folders_memory_ish': [
        'python3 scripts/test_chat_folder_configuration_160651.py',
        'python3 scripts/test_memory_management_wiring_160651.py',
        'V64R_REQUIRE_SWIFT=1 python3 scripts/test_folder_runtime_160651.py',
        'V64R_REQUIRE_SWIFT=1 python3 scripts/test_memory_documents_160651.py',
        'V64R_REQUIRE_SWIFT=1 python3 scripts/test_memory_swiftui_160651.py',
        'V64R_REQUIRE_SWIFT=1 python3 scripts/test_model_group_picker_toolbar_160651.py',
        'python3 scripts/test_plugin_workbench_160651.py',
        'python3 scripts/test_mcp_builtin_and_workflow.py',
        'python3 scripts/test_four_features_160652.py',
        'python3 scripts/test_minis_snapshot_offmain.py',
        'python3 scripts/test_minis_native_return.py',
        'python3 scripts/test_ish_residual_reaper.py',
        'python3 scripts/test_residual_sweep_schedule.py',
    ],
}

FULL_TRIGGERS = (
    'src/ios/Minis.xcodeproj/project.pbxproj',
    '.github/workflows/openminis-app.yml',
    'deps/',
    '.gitmodules',
)

def classify_paths(paths, mode='smart'):
    if mode == 'full' or not paths:
        return {'run_full': True, 'groups': sorted(GROUPS), 'reason': 'explicit_full_or_empty_diff', 'commands': []}
    for p in paths:
        if any(p == t or (t.endswith('/') and p.startswith(t)) for t in FULL_TRIGGERS):
            return {'run_full': True, 'groups': sorted(GROUPS), 'reason': f'core_trigger:{p}', 'commands': []}
    selected = set()
    for p in paths:
        low = p.lower()
        if any(k in low for k in ('minisight', 'mspet', 'msmusic', 'rhythm', 'lyrics')):
            selected.add('minisight')
        elif any(k in low for k in ('compact', 'autocompress')):
            selected.add('compaction')
            selected.add('providers_quota')
        elif any(k in low for k in ('provider', 'quota', 'billing', 'checkin', 'multikey', 'codex', 'trae', 'anthropic', 'openai', 'gemini')):
            selected.add('providers_quota')
        elif any(k in low for k in ('update', 'aboutview', 'release', 'publish')):
            selected.add('update')
        elif any(k in low for k in ('folder', 'memory', 'ish', 'mcp', 'plugin')):
            selected.add('folders_memory_ish')
        elif any(k in low for k in ('views/chat', 'markdown', 'composer', 'attachment', 'photo', 'thinking', 'scroll', 'session')):
            selected.add('chat_ui')
        elif p.startswith('scripts/app-release') or p.startswith('scripts/publish_existing'):
            selected.add('update')
        else:
            # Unknown or shared App file: fail closed to full suite.
            return {'run_full': True, 'groups': sorted(GROUPS), 'reason': f'unmapped_file:{p}', 'commands': []}

    cmds = []
    for c in MACOS_ALWAYS:
        if c not in cmds:
            cmds.append(c)
    for g in sorted(selected):
        for c in GROUPS[g]:
            if c not in cmds:
                cmds.append(c)
    return {'run_full': False, 'groups': sorted(selected), 'reason': 'scoped_smart', 'commands': cmds}

def git_changed_files(root, base=None):
    rev_range = f'{base}..HEAD' if base and not set(base) <= {'0'} else 'HEAD~1..HEAD'
    r = subprocess.run(['git', '-C', str(root), 'diff', '--name-only', rev_range],
                       capture_output=True, text=True)
    if r.returncode != 0:
        return []
    return [line.strip() for line in r.stdout.splitlines() if line.strip()]

def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('--mode', default=os.environ.get('CI_TEST_MODE', 'smart'), choices=('smart', 'full'))
    ap.add_argument('--base', default=os.environ.get('CI_DIFF_BASE', ''))
    ap.add_argument('--files', nargs='*', default=None)
    ap.add_argument('--linux-preflight', action='store_true')
    ap.add_argument('--run', action='store_true')
    ap.add_argument('--github-env', type=Path, default=None)
    args = ap.parse_args()

    if args.linux_preflight:
        for script in LINUX_PREFLIGHT:
            print(f'=== LINUX PREFLIGHT: {script} ===', flush=True)
            if os.environ.get('NBP_CONTEXT_FILE'):
                from nbp_diagnostic_runner import run_process
                run_process([sys.executable, script], env=os.environ, cwd=str(ROOT), check=True)
            else:
                subprocess.run([sys.executable, script], cwd=str(ROOT), check=True)
        print(f'LINUX PREFLIGHT PASS ({len(LINUX_PREFLIGHT)} scripts)', flush=True)
        return 0

    files = args.files if args.files is not None else git_changed_files(ROOT, args.base or None)
    plan = classify_paths(files, mode=args.mode)
    print(json.dumps({
        'mode': args.mode,
        'changed_count': len(files),
        'run_full': plan['run_full'],
        'reason': plan['reason'],
        'groups': plan['groups'],
        'smart_command_count': len(plan['commands']),
    }, ensure_ascii=False), flush=True)

    if args.github_env:
        with args.github_env.open('a') as f:
            f.write(f"CI_RUN_FULL={'1' if plan['run_full'] else '0'}\n")
            f.write(f"CI_TEST_GROUPS={','.join(plan['groups'])}\n")

    if args.run and not plan['run_full']:
        failed = []
        for cmd in plan['commands']:
            print(f'>>> {cmd}', flush=True)
            if os.environ.get('NBP_CONTEXT_FILE'):
                from nbp_diagnostic_runner import run_selected
                result = run_selected(cmd, env=os.environ, cwd=str(ROOT))
            else:
                result = subprocess.run(['/bin/bash', '-euo', 'pipefail', '-c', cmd], cwd=str(ROOT))
            if result.returncode != 0:
                failed.append({'command': cmd, 'exit': result.returncode})
        if failed:
            # Collect independent failures in one runner, but still fail the
            # exact same source gate before any product build or publication.
            print('SMART MACOS GATE FAILED ' + json.dumps(failed), flush=True)
            return 1
        print(f"SMART MACOS GATE PASS ({len(plan['commands'])} commands)", flush=True)
    return 0

if __name__ == '__main__':
    raise SystemExit(main())
