#!/usr/bin/env python3
"""Narrow avatar-settings checks. Extracts production pure Swift unchanged.
No full UI substitute, Apple typecheck, UIKit decode, device or network claims.
"""
from pathlib import Path
import argparse, base64, datetime, hashlib, json, re, shutil, struct, subprocess, tempfile, zlib
ROOT = Path(__file__).resolve().parents[1]
VIEW = 'src/ios/Views/Settings/SoulSettingsView.swift'
STORE = 'src/ios/Agent/Session/SoulStore.swift'
FIXTURE = 'scripts/fixtures/user_avatar_ui_20270101.swift'

def digest(data):
    return hashlib.sha256(data).hexdigest()

def block(text, marker):
    assert text.count(marker) == 1, marker
    start = text.index(marker)
    at = text.index('{', start)
    depth = 1
    end = at + 1
    while depth:
        if text[end] == '{': depth += 1
        elif text[end] == '}': depth -= 1
        end += 1
    return text[start:end]

def png():
    def chunk(k, b):
        return struct.pack('>I', len(b)) + k + b + struct.pack('>I', zlib.crc32(k+b))
    return b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', 1, 1, 8, 2, 0, 0, 0)) + chunk(b'IDAT', zlib.compress(b'\0\x11\x66\xbb')) + chunk(b'IEND', b'')

def main():
    p = argparse.ArgumentParser()
    p.add_argument('--evidence-dir', type=Path)
    p.add_argument('--baseline-root', type=Path)
    a = p.parse_args()
    out = a.evidence_dir or Path(tempfile.mkdtemp(prefix='avatar-ui-test-'))
    out.mkdir(parents=True, exist_ok=True)
    original = {x: (ROOT/x).read_bytes() for x in [VIEW, STORE, FIXTURE]}
    view, store = original[VIEW].decode(), original[STORE].decode()
    checks = []
    def check(name, ok):
        checks.append({'name': name, 'passed': bool(ok), 'kind': 'source-only'})
    parts = {}
    for label, text, marker in [
        ('metadata', store, 'struct SoulMetadata: Equatable'),
        ('profile_field', store, 'enum SoulProfileField: String'),
        ('edit_profile', store, '    mutating func editProfile('),
        ('save_gate', view, '    static func canSaveDraft('),
        ('draft_merge', view, '    static func mergedDraft('),
        ('selection_state', view, 'struct SoulIconSelectionState {'),
    ]:
        parts[label] = block(text, marker)
    user = block(view, '    private var userPictureSection:')
    assistant = block(view, '    private var previewCard:')
    reload = block(view, '    private func reload()')
    save = block(block(view, 'struct SoulSettingsView: View {'), '    private func save()')
    picker = block(view, 'private final class SoulIconPhotoPicker:')
    user_photo = block(view, '    private func presentUserPhotoPicker()')
    assistant_photo = block(view, '    private func presentIconPhotoPicker()')
    current = block(view, '    private var currentFile:')
    def after(text, start, end):
        return text.split(start, 1)[1].split(end, 1)[0]
    check('user_picture_section_is_in_form', '            userPictureSection\n' in view)
    check('user_picture_uses_only_user_avatar', 'UserAvatarView(icon: userIcon' in user and 'SoulIconView(icon: icon' not in user)
    check('user_cancel_before_options', 'userIconPhotoPicker.cancelPending()' in after(user, 'Button {', '} label:'))
    check('user_emoji_cancels_pending', 'userIconPhotoPicker.cancelPending()' in after(user, 'Button(AppLocalized("Choose Emoji…")) {', 'Button(AppLocalized("Choose Your Picture…"))'))
    check('user_clear_cancels_pending', 'userIconPhotoPicker.cancelPending()' in after(user, 'Button(AppLocalized("Remove Picture"), role: .destructive) {', '\n                        }'))
    check('user_options_cancel_no_assignment', 'Button(AppLocalized("Cancel"), role: .cancel) {}' in user)
    check('independent_picker_stateobjects', '@StateObject private var userIconPhotoPicker = SoulIconPhotoPicker()' in view and '@StateObject private var iconPhotoPicker = SoulIconPhotoPicker()' in view)
    check('current_draft_carries_user_and_assistant_icons', 'metadata.userIcon = userIcon' in current and 'metadata.icon = icon' in current)
    check('reload_cancels_both_channels', 'iconPhotoPicker.cancelPending()' in reload and 'userIconPhotoPicker.cancelPending()' in reload)
    check('reload_reads_user_avatar', 'userIcon = file.metadata.userIcon' in reload and 'loadedRef.value = file' in reload)
    check('toolbar_cancel_reloads_without_save', 'Button(AppLocalized("Cancel")) { reload() }' in view)
    check('save_has_runtime_gate', save.index('guard canSaveDraft else { return }') < save.index('SoulStore.save(file)'))
    check('save_reads_latest_then_merges', save.index('SoulStore.load()') < save.index('Self.mergedDraft(currentFile, baseline: baseline, latest: latest)') < save.index('try SoulStore.save(file)'))
    check('save_reads_back_after_write', save.index('try SoulStore.save(file)') < save.index('reload()'))
    notification = after(view, '.onReceive(NotificationCenter.default.publisher(for: .soulMdChanged))', '.onDisappear')
    check('soul_changed_preserves_dirty_or_loading', 'if !isDirty && !isPickingImage { reload() }' in notification)
    check('save_loading_ors_both_channels', 'iconPhotoPicker.isLoading || userIconPhotoPicker.isLoading' in view)
    check('save_disabled_if_clean_or_gate_closed', '.disabled(!isDirty || !canSaveDraft)' in view)
    check('user_image_only_assigns_user_channel', 'userIcon = uri' in user_photo and 'icon = uri' not in user_photo)
    check('assistant_image_only_assigns_assistant_channel', 'applyPickedImage(image)' in assistant_photo and 'userIcon' not in assistant_photo)
    check('picker_rejects_wrong_picker_identity', 'guard activePicker === picker else { return }' in picker)
    check('picker_empty_selection_cancels_without_commit', 'cancelPending()\n            return' in after(picker, 'guard let provider', 'provider.loadObject'))
    callback = after(picker, 'provider.loadObject', '\n    }')
    check('picker_ticket_guard_before_callbacks', callback.index('self.selection.finish(ticket)') < callback.index('self.onFailure?()') < callback.index('self.onPicked?(image)'))
    check('picker_cancel_invalidates_and_detaches', 'selection.cancel()' in block(picker, '    func cancelPending()') and 'activePicker?.delegate = nil' in picker)
    check('picker_present_begins_new_ticket', 'selection.begin()' in block(picker, '    func beginPresenting('))
    # Adjacent regression: deliberately red on the reviewed source until owner fixes it.
    check('assistant_options_cancel_old_image', 'iconPhotoPicker.cancelPending()' in after(assistant, 'Button {', '} label:'))
    check('assistant_emoji_cancels_old_image', 'iconPhotoPicker.cancelPending()' in after(assistant, 'Button(AppLocalized("Choose Emoji…")) {', 'Button(AppLocalized("Choose Image…"))'))
    check('assistant_clear_cancels_old_image', 'iconPhotoPicker.cancelPending()' in after(assistant, 'Button(AppLocalized("Use Default"), role: .destructive) {', 'Button(AppLocalized("Cancel")'))
    fixture_png = png()
    (out/'fixture-square.png').write_bytes(fixture_png)
    b64 = base64.b64encode(fixture_png).decode()
    adapter = '''
// FIXTURE ADAPTERS ONLY: exact generated bytes; not UIKit decoding.
struct FixtureCGImage { let width: Int; let height: Int }
struct UIImage {
    let cgImage: FixtureCGImage?
    init?(data: Data) {
        guard data == fixturePNG else { return nil }
        cgImage = FixtureCGImage(width: 1, height: 1)
    }
}
enum SoulIconImage {
    static let storedPixels: CGFloat = 96 // adapter constant, not tested storage policy
    static func isDataURI(_ value: String) -> Bool { value.hasPrefix("data:") }
    static func pngData(from value: String) -> Data? {
        let prefix = "data:image/png;base64,"
        guard value.hasPrefix(prefix) else { return nil }
        return Data(base64Encoded: String(value.dropFirst(prefix.count)))
    }
}
enum SoulIconSource { static let maxStoredChars = 100000 } // fixture bound only
// Value carrier only; no Store, persistence or UI implementation is substituted.
struct SoulFile: Equatable { var metadata: SoulMetadata; var body: String }
'''
    generated = '\n'.join([
        'import Foundation', 'let fixturePNG = Data(base64Encoded: "'+b64+'")!',
        'let fixtureImageURI = "data:image/png;base64,'+b64+'"', adapter,
        parts['metadata'], parts['profile_field'],
        'extension SoulMetadata {\n'+parts['edit_profile']+'\n}',
        'enum ExtractedSoulSettingsView {\n'+parts['save_gate']+'\n'+parts['draft_merge']+'\n}',
        parts['selection_state'], original[FIXTURE].decode(),
    ])
    native = out/'AvatarUIPure.swift'
    native.write_text(generated)
    (out/'source-checks.json').write_text(json.dumps(checks, ensure_ascii=False, indent=2)+'\n')
    compiler = shutil.which('swiftc')
    if not compiler: raise RuntimeError('swiftc required, no source-only runtime pass')
    command = [compiler, '-swift-version', '5', '-parse-as-library', str(native), '-o', str(out/'avatar-ui-pure')]
    build = subprocess.run(command, capture_output=True, text=True, timeout=160)
    (out/'foundation-build.log').write_text(build.stdout+build.stderr)
    run_command = [str(out/'avatar-ui-pure')]
    runtime = {'passed': 0, 'failed': 1, 'error': 'Foundation fixture compilation failed'}
    run_rc = None
    if build.returncode == 0:
        run = subprocess.run(run_command, capture_output=True, text=True, timeout=60)
        run_rc = run.returncode
        (out/'foundation-run.log').write_text(run.stdout+run.stderr)
        try: runtime = json.loads(run.stdout)
        except ValueError: runtime = {'passed':0, 'failed':1, 'error':'non-JSON native output'}
    else:
        (out/'foundation-run.log').write_text('NOT RUN: Foundation fixture compilation failed.\n')
    extraction = {}
    for label, text in parts.items():
        source = store if label in ['metadata', 'profile_field', 'edit_profile'] else view
        extraction[label] = {'sha256':digest(text.encode()), 'start_line':source[:source.index(text)].count('\n')+1, 'lines':text.count('\n')+1}
    baseline = None
    if a.baseline_root:
        base = a.baseline_root/VIEW
        if base.is_file():
            baseline = {'path':str(base), 'sha256':digest(base.read_bytes()), 'bytes':base.stat().st_size}
    source_passed = sum(x['passed'] for x in checks)
    stable = {p:(ROOT/p).read_bytes()==b for p,b in original.items()}
    evidence = {
        'scope':'pure Foundation extraction + source boundaries, NOT UI rendering/typecheck',
        'utc':datetime.datetime.now(datetime.timezone.utc).isoformat(),
        'commands':{'compile':command,'run':run_command,'build_returncode':build.returncode,'run_returncode':run_rc},
        'script':{'path':str(Path(__file__).resolve()),'sha256':digest(Path(__file__).read_bytes())},
        'inputs':{p:{'sha256':digest(b),'bytes':len(b)} for p,b in original.items()},
        'source_stable_during_run':stable, 'baseline':baseline, 'extracted_verbatim':extraction,
        'source':{'passed':source_passed,'failed':len(checks)-source_passed,'total':len(checks),'checks':checks},
        'runtime':runtime,
        'totals':{'passed':source_passed+runtime.get('passed',0),'failed':len(checks)-source_passed+runtime.get('failed',1)},
        'artifacts':{p.name:{'sha256':digest(p.read_bytes()),'bytes':p.stat().st_size} for p in out.iterdir() if p.is_file() and p.name in ['AvatarUIPure.swift','foundation-build.log','foundation-run.log','source-checks.json','fixture-square.png','avatar-ui-pure']},
        'limits':['Linux Swift Foundation only; exact-byte PNG adapter, not UIKit decoding.', 'Save/reload/notification/cancellation wiring is source-checked, not executed as UI.', 'PHPicker/UIKit callback delivery, real image decoding, iOS 15 layout unverified.', 'No Apple SDK typecheck, app build, CI, package, commit/push, install/device or model request.', 'No existing tests were modified or re-run; SoulStore storage suite was not re-run.']
    }
    (out/'EVIDENCE.json').write_text(json.dumps(evidence,ensure_ascii=False,indent=2)+'\n')
    print(json.dumps({'source_passed':source_passed,'source_failed':len(checks)-source_passed,'runtime':runtime,'totals':evidence['totals'],'evidence':str(out/'EVIDENCE.json')},ensure_ascii=False,indent=2))
    return int(build.returncode != 0 or run_rc != 0 or evidence['totals']['failed'] != 0 or not all(stable.values()))

if __name__ == '__main__':
    raise SystemExit(main())
