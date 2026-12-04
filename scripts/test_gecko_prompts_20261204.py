"""Prompt source contracts, never a claim of UIKit behavior.
Actual unchanged Foundation date policy tests run only in the approved full
Apple build; --require-native refuses unavailable hosts instead of skipping.
"""
from pathlib import Path
import argparse, hashlib, json, os, shutil, subprocess, sys, tempfile
ROOT = Path(__file__).resolve().parents[1]
G = Path('src/ios/Agent/BrowserUse/Gecko')

def source_contracts(root=ROOT):
    root = Path(root)
    read = lambda name: (root/G/name).read_text()
    doc = read('GeckoDocumentPrompt.swift'); form = read('GeckoFormPrompt.swift')
    controls = read('GeckoFormControls.swift'); date = read('GeckoDateConfiguration.swift')
    prompt = read('GeckoPromptCoordinator.swift'); session = read('GeckoBrowserSession.swift')
    checks = {
        'file_dismissal_identity': 'self.controller === presentationController.presentedViewController' in doc,
        'file_dismissal_staging': 'self.pending != nil, !self.stagingSelection' in doc,
        'file_delegates_detached': 'old?.delegate = nil; old?.presentationController?.delegate = nil' in doc,
        'file_copy_generation': 'self.generation == token, self.pending != nil' in doc,
        'file_permission_loss_finishes': 'try? FileManager.default.removeItem(at: directory); self.finish(nil); return' in doc,
        'file_selection_not_truncated': 'urls.count <= (multiple ? 16 : 1)' in doc and 'urls.prefix(' not in doc,
        'file_selection_exact_modes': '["single", "multiple"].contains(request.mode)' in doc,
        'file_scope_balanced': all(x in doc for x in ['startAccessingSecurityScopedResource()', 'stopAccessingSecurityScopedResource()', '0o700', '0o600']),
        'form_dismissal_identity': 'self.controller === dismissed' in form,
        'form_button_identity': 'sender === confirmItem' in form and 'sender === cancelItem' in form,
        'form_button_detachment': 'confirmItem?.target = nil; cancelItem?.target = nil' in form,
        'form_reply_exact_token': 'p.token == token' in form and 'self.pending?.token == token' in form,
        'form_human_window': all(x in form for x in ['window.windowScene?.activationState == .foregroundActive', 'host.present(nav', 'guard permitted(), !Task.isCancelled']),
        'form_bounded_tree': 'depth <= 8' in form and 'count <= 512' in form and 'index[item.id] == nil' in form,
        'disabled_group_inherited': 'disabled: disabled || item.disabled' in form and 'disabledIDs.contains(item.id)' in controls,
        'disabled_multi_not_removed': 'initiallySelected.filter({ self.activeChoices[$0] == true }).isSubset(of: Set(ids))' in form,
        'single_input_not_coerced': 'initiallySelected.count <= 1' in form and 'selectedIds.sorted().prefix(' not in controls,
        'choice_callback_unset_before_call': controls.count('let done = onDone; onDone = nil; done?') == 3,
        'date_value_logic_not_stubbed': 'import UIKit' not in date and 'import GeckoView' not in date and 'inputMode: String' in date,
        'date_offset_grid': 'interval = gridAligned ? nativeInterval : 1' in date,
        'date_origin_not_invented': 'guard n == 60 || !inputMin.isEmpty else { return nil }' in date,
        'date_no_hidden_precision_loss': 'abs(value.timeIntervalSince(date)) < 0.001' in date,
        'date_exact_range_and_step': all(x in date for x in ['value < minimum', 'value > maximum', 'remainder(dividingBy: seconds)', 'f.string(from: value) == text']),
        'date_bad_step_explained': 'navigationItem.prompt = "所选值不符合网页范围或步长，请重新选择。"' in form,
        'cancel_all_prompt_owners': 'documents.cancel(id: id); forms.cancel(id: id)' in prompt,
        'navigation_cancels_no_replay': 'promptCoordinator.cancel(); automation.invalidate("Page document replaced.")' in session,
        'fixed_reuse_not_global_presenter': 'global top' in form and 'UIApplication.shared' not in form+controls+doc,
    }
    failed = [name for name, ok in checks.items() if not ok]
    if failed: raise AssertionError('prompt source contracts failed: ' + ','.join(failed))
    return checks

def native_date(root=ROOT):
    if sys.platform != 'darwin' or not shutil.which('swiftc'):
        print('REQUIRED_APPLE_DATE_TEST_NOT_EXECUTED: no Darwin Swift compiler', flush=True)
        return 2
    root = Path(root); production = root/G/'GeckoDateConfiguration.swift'
    fixture = root/'scripts/fixtures/gecko_date_cases_20261204.swift'
    with tempfile.TemporaryDirectory(prefix='minis-date-native-') as td:
        work = Path(td)
        def compile_and_run(source, name, mode, broken=False):
            binary = work/(name+'-'+mode)
            args = ['swiftc', '-swift-version', mode, '-warnings-as-errors', '-parse-as-library', '-D', 'MINIS_GECKO_BROWSER', str(source), str(fixture), '-o', str(binary)]
            c = subprocess.run(args, capture_output=True, text=True)
            print('DATE_COMPILE', name, mode, c.returncode, flush=True)
            print(c.stdout+c.stderr, end='', flush=True)
            if c.returncode: raise AssertionError('DATE_COMPILE_FAILED ' + name)
            p = subprocess.run([str(binary)], capture_output=True, text=True)
            print(p.stdout+p.stderr, end='', flush=True)
            if broken:
                if p.returncode == 0 or 'DATE_CASE_FAILED: '+broken not in p.stdout+p.stderr:
                    raise AssertionError('DATE_BAD_VARIANT_NOT_REJECTED ' + name)
            elif p.returncode != 0 or 'DATE_NATIVE_SUMMARY cases=' not in p.stdout:
                raise AssertionError('DATE_CASES_FAILED ' + name)
            return {'variant':name,'swift_mode':mode,'exit':p.returncode,'broken':bool(broken)}
        rows = [compile_and_run(production, 'production', mode) for mode in ['5','6']]
        text = production.read_text()
        variants = [
            ('offset-grid', 'interval = gridAligned ? nativeInterval : 1', 'interval = gridAligned ? nativeInterval : nativeInterval', 'offset_grid_remains_selectable'),
            ('origin', 'guard n == 60 || !inputMin.isEmpty else { return nil }', 'guard n > 0 else { return nil }', 'unknown_attribute_step_origin_rejected'),
            ('precision', 'abs(value.timeIntervalSince(date)) < 0.001', 'true', 'hidden_date_seconds_rejected'),
        ]
        for name, old, new, expected in variants:
            assert text.count(old) == 1
            f = work/(name+'.swift'); f.write_text(text.replace(old,new,1))
            rows.append(compile_and_run(f,name,'6',expected))
        print(json.dumps({'native_date':rows,'production_sha256':hashlib.sha256(production.read_bytes()).hexdigest(),'UIKit_executed':False,'iOS_executed':False}),flush=True)
    return 0

def main():
    p=argparse.ArgumentParser();p.add_argument('--require-native',action='store_true');a=p.parse_args()
    checks=source_contracts();print(json.dumps({'prompt_source_contracts':len(checks),'UIKit_executed':False,'native_date_executed_here':False}),flush=True)
    return native_date() if a.require_native else 0
if __name__=='__main__':raise SystemExit(main())
