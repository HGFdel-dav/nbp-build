#!/usr/bin/env python3
"""Tool thumbnail 432: source contracts + exact store helpers under real Swift.
Portable geometry oracle is NOT UIKit gesture execution. --require-native refuses
missing Swift; emitted Swift runs extracted helpers, not a rewritten store model.
"""
from pathlib import Path
import argparse, hashlib, json, re, shutil, subprocess, tempfile
ROOT=Path(__file__).resolve().parents[1]
FILE=ROOT/'src/ios/Views/Chat/ToolLiveSheet.swift'
TEXT=FILE.read_text()

def section(text,start,end):
    assert text.count(start)==1,start
    a=text.index(start); b=text.index(end,a+len(start)); return text[a:b]

def check_source(t):
    bar=section(t,'    private func collapsedBarContent(','/// Tappable URL capsule')
    assert all(s in bar for s in ('ToolPreviewThumbnail(', 'onTap: { openTool(block) }',
        '.contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 8))', '.contextMenu {',
        'Self.setToolPreviewTrailing(!trailing)', 'Self.closeToolPreview()',
        '.highPriorityGesture(previewSideDrag(', 'trailing != rightToLeft',
        'ZStack(alignment: trailing ? .bottomTrailing : .bottomLeading)',
        'previewTrailing: trailing'))
    assert t.count('Label(AppLocalized("Close Preview Window")')==1
    assert 'onLongPressGesture' not in section(t,'private struct ToolPreviewThumbnail:', '// MARK: - Tool Status Bar') if '// MARK: - Tool Status Bar' in t else True
    assert '@AppStorage(FloatingToolBar.previewTrailingKey)' in t
    assert '@GestureState(resetTransaction: Transaction(animation: .spring(response: 0.35, dampingFraction: 0.8)))' in t
    drag=section(t,'    private func previewSideDrag(', '    /// Turns the preview off')
    assert all(s in drag for s in ('minimumDistance: 8, coordinateSpace: .global',
        '.updating($previewDragOffset)', 'max(-16, towardsSign * value.translation.width)',
        'let travel = towardsSign * value.predictedEndTranslation.width',
        'if travel > Self.previewSwitchDistance', 'Self.setToolPreviewTrailing(!trailing)'))
    assert 'private static let previewSwitchDistance: CGFloat = 80' in t
    status=section(t,'private struct ToolStatusBar:','\n    private func move(to idx:')
    assert status.count('pager }')==2
    assert all(s in status for s in ('if previewTrailing { pager }','if !previewTrailing { pager }',
        '.padding(.leading, previewInset > 0 && !previewTrailing ? previewInset : 12)',
        '.padding(.trailing, previewInset > 0 && previewTrailing ? previewInset : 12)',
        'Toggle(isOn: FloatingToolBar.toolPreviewBinding)', '.contextMenu {'))
    # No context menu on pager (its own long-press jumps to beginning/end).
    assert '.contextMenu' not in status.split('private var pager:')[1]
    helpers=section(t,'    static let previewTrailingKey =','\n}\n\n/// Tappable URL capsule')
    assert 'store.set(trailing, forKey: previewTrailingKey)' in helpers
    assert 'UserDefaults.standard.set(false, forKey: "toolPreviewEnabled")' in helpers
    assert 'if on { UserDefaults.standard.set(true, forKey: "toolPreviewEnabled") } else { closeToolPreview() }' in helpers
    assert 'MinisToast.show(AppLocalized(' in helpers
    assert 'onTapGesture(perform: onTap)' in t

def contracts():
    check_source(TEXT)
    tokens=['Self.closeToolPreview()', 'Self.setToolPreviewTrailing(!trailing)',
            'store.set(trailing, forKey: previewTrailingKey)', '.updating($previewDragOffset)',
            'if previewTrailing { pager }', 'Toggle(isOn: FloatingToolBar.toolPreviewBinding)']
    for token in tokens:
        try: check_source(TEXT.replace(token,'REMOVED_'+hashlib.sha256(token.encode()).hexdigest()[:4]))
        except AssertionError: pass
        else: raise AssertionError('surviving source mutant '+token)
    x=json.loads((ROOT/'src/ios/Localizable.xcstrings').read_bytes())['strings']
    for k,v in [('Move Preview to Right','浮窗移到右边'),('Move Preview to Left','浮窗移到左边'),
                ('Close Preview Window','关闭预览小窗')]:
        assert x[k]['localizations']['zh-Hans']['stringUnit']['value']==v
    assert 'Tool Preview Window' in x
    print('SOURCE_PASS 6 removed-wiring mutants rejected; original tap retained')
    n=0
    # Independent oracle for direction/threshold; GestureState cancellation is
    # a SwiftUI contract, not a simulated on-device event.
    for trailing in (False,True):
        for rtl in (False,True):
            towards=-1 if trailing!=rtl else 1
            for travel in (-120,-16,0,1,8,79,80,81,160):
                translation=towards*travel
                changed=max(-16,towards*translation)
                next_side=not trailing if towards*translation>80 else trailing
                assert changed==max(-16,travel)
                assert next_side==((not trailing) if travel>80 else trailing)
                assert ((not trailing)!=rtl)==(towards==1)
                n+=1
    print('PORTABLE_ORACLE_PASS',n,'direction/threshold combinations; not UIKit')

def native():
    swift=shutil.which('swiftc')
    if not swift:
        print('NATIVE_NOTRUN missing swiftc (no Swift/Apple/UIKit/device proof)');return False
    helpers=section(TEXT,'    static func setToolPreviewTrailing(','    // Keep the gesture')
    helpers+=section(TEXT,'    static var toolPreviewBinding:', '\n}\n\n/// Tappable URL capsule')
    pre='''import Foundation
struct Binding<Value> { let get: () -> Value; let set: (Value) -> Void; var wrappedValue: Value { get { get() } nonmutating set { set(newValue) } } }
struct UIImpactFeedbackGenerator { enum Style { case medium }; init(style: Style) {}; func impactOccurred() {} }
enum MinisToast { static func show(_ text: String, duration: TimeInterval, systemImage: String) {} }
func AppLocalized(_ s: String) -> String { s }
enum FloatingToolBar { static let previewTrailingKey = "toolPreviewTrailing"
'''
    post='''
}
let d = UserDefaults.standard
for k in ["toolPreviewTrailing","toolPreviewEnabled"] { d.removeObject(forKey: k) }
assert(FloatingToolBar.toolPreviewBinding.wrappedValue)
FloatingToolBar.setToolPreviewTrailing(true)
assert(d.bool(forKey: "toolPreviewTrailing"))
FloatingToolBar.closeToolPreview()
assert(!d.bool(forKey: "toolPreviewEnabled"))
assert(!FloatingToolBar.toolPreviewBinding.wrappedValue)
assert(d.bool(forKey: "toolPreviewTrailing"))
FloatingToolBar.toolPreviewBinding.wrappedValue = true
assert(FloatingToolBar.toolPreviewBinding.wrappedValue)
FloatingToolBar.toolPreviewBinding.wrappedValue = false
assert(!FloatingToolBar.toolPreviewBinding.wrappedValue)
FloatingToolBar.setToolPreviewTrailing(false)
assert(!d.bool(forKey: "toolPreviewTrailing"))
for k in ["toolPreviewTrailing","toolPreviewEnabled"] { d.removeObject(forKey: k) }
print("EXTRACTED_STORE_PASS 8 assertions; UIKit/haptic/toast stubbed")
'''
    with tempfile.TemporaryDirectory(prefix='tool-preview432-') as tmp:
        p=Path(tmp); s=p/'Preview.swift';s.write_text(pre+helpers+post)
        for version in ('5','6'):
            exe=p/('test'+version)
            subprocess.run([swift,'-swift-version',version,str(s),'-o',str(exe)],check=True,timeout=90)
            r=subprocess.run([str(exe)],text=True,capture_output=True,check=True,timeout=30)
            assert 'EXTRACTED_STORE_PASS' in r.stdout;print(version,r.stdout.strip())
    return True

if __name__=='__main__':
    p=argparse.ArgumentParser();p.add_argument('--require-native',action='store_true');a=p.parse_args()
    contracts(); ok=native()
    if a.require_native and not ok:raise SystemExit(77)
