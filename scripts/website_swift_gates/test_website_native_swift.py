#!/usr/bin/env python3
"""Fail-closed native website gate. No networking, device, installation or CI dispatch.
Place beside HostSupport.swift/HostMain.swift under scripts/website_swift_gates/.
"""
import argparse, hashlib, json, os, platform, shutil, subprocess, sys, tempfile
from pathlib import Path
HERE = Path(__file__).resolve().parent
DEFAULT = HERE.parents[1]
NAMES = ('pet-release','pet-repack','pet-owl','pet-extra','pet-badsrc','pet-badpng','pet-missing','pet-coo-source-bank','pet-coo-bad-figure','pet-coo-bad-atlas','pet-coo-bad-descriptor','pet-coo-extra','pet-coo-unknown-js','pet-coo-missing')

def span(text, start, end):
    assert text.count(start) == 1, ('ambiguous start', start)
    a = text.index(start)
    b = text.index(end, a)
    assert b > a, end
    return text[a:b]

def extract(app):
    chat = app/'src/ios/Agent/Chat'
    m = (chat/'MSWebsiteModel.swift').read_text()
    c = (chat/'MiniSightCatalog.swift').read_text()
    imports = 'import Foundation\nimport Darwin\nimport ImageIO\nimport CryptoKit\n'
    # Entire original core, not a hand-maintained reimplementation. UIKit render is excluded.
    core = span(m, 'enum MSWebsiteModel {', '    private struct InteractionAction')
    render = span(m, '    private static func render(', '        let tile: CGFloat = 280')
    layer = span(m, '            let layers = ', '            let skeleton:')
    actions = span(m, '            let actions = ', '            for action in actions {')
    actions = actions[:actions.index('            for action in actions {')] if '            for action in actions {' in actions else actions
    # A declared test double for the rendering boundary. Selected/outfit/layer/action
    # expressions are verbatim production slices; no image output is claimed.
    mock = render + '''
        for outfit in model.outfits where outfit.id == selected {
            guard outfitToken(outfit.id) else { throw Unsupported.version }
''' + layer + '''
            let skeleton = HostSkeleton(animated: release)
''' + actions + '''
            HostProbe.actions = actions
            HostProbe.layers = layers.map { $0.id }
        }
        progress?(.frameWritten); try op.check()
        return selected
    }
'''
    # Original action data expression is local to the render double. This avoids
    # adding Sendable/actor annotations to production types just for a Swift 6 host.
    interaction = span(m, '    private struct InteractionAction', '    // Also used by the diagnostic/native test seam.')
    decl, table = interaction.split('    private static let interactionActions:', 1)
    # The production immutable interaction table is shared with upgrade validation below.
    # Upgrade validation also consumes the real immutable action table. Keep
    # its Sendable production declaration at enum scope, not only inside render.
    core += interaction + mock + '}\n'
    cat = span(c, '    enum ImportKind:', '    struct Snapshot')
    bounded = span(c, '    static func boundedData(_ handle:', '    private static func metadata(')
    constants = span(c, '    static let maxInputBytes', '    static let io =')
    catalog = 'enum MiniSightAssetCatalog {\n' + cat + bounded + constants + (HERE/'HostSupport.swift').read_text() + '\n}\n'
    # These functions use ImageIO/CoreGraphics (also real on macOS), not UIKit.
    pack = span(c, 'enum MiniSightActionImport {', '    /// Selected folder access is held throughout') + '}\n'
    operation = span(c, 'final class MiniSightAssetOperation {', '/// Bounded disk-streaming downloader.')
    return imports, core, catalog, pack, operation, m

def run(cmd, log):
    p = subprocess.run(list(map(str,cmd)), stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=240)
    log.append({'command':list(map(str,cmd)), 'exit':p.returncode, 'output':p.stdout})
    print(p.stdout, end=''); return p.returncode

def main():
    ap=argparse.ArgumentParser()
    ap.add_argument('--app',type=Path,default=DEFAULT)
    ap.add_argument('--mode',choices=['audit','host','sdk','all','build-for-testing'],default='all')
    ap.add_argument('--result',type=Path,default=HERE/'native-result.json')
    ap.add_argument('--derived-data',type=Path)
    args=ap.parse_args(); app=args.app.resolve(); log=[]
    result={'status':'FAIL','mode':args.mode,'app':str(app),'commands':log,'host':'NOT_RUN','UIKit':'NOT_RUN','simulatorXCTest':'NOT_RUN'}
    code=1
    try:
        tests=app/'src/ios/MinisTests'; chat=app/'src/ios/Agent/Chat'
        required=[tests/(n+'.zip') for n in NAMES]+[tests/n for n in ['MSWebsiteImportTests.swift','MSWebsiteOutfitTests.swift','MSWebsiteNonhumanTests.swift','MSWebsiteNonhumanFixture.swift','MSWebsiteCooTests.swift']]
        required += [chat/n for n in ['MSWebsiteModel.swift','MSWebsiteCooBank.swift','MSWebsiteCooBankIdentity.swift','MiniSightCatalog.swift','MSPetZip.c','MSPetZip.h','MSPetMinizNamespace.h','vendor/miniz/miniz.c','vendor/miniz/miniz_tinfl.c','vendor/miniz/miniz_zip.c']]
        for p in required:
            if not p.is_file(): raise RuntimeError('REQUIRED_RESOURCE_MISSING: '+str(p))
        result['inputs']={str(p.relative_to(app)):hashlib.sha256(p.read_bytes()).hexdigest() for p in required}
        imports,core,catalog,pack,operation,whole=extract(app)
        bank_sources=[chat/'MSWebsiteCooBank.swift',chat/'MSWebsiteCooBankIdentity.swift']
        result['extraction']='verbatim production core + explicit render/catalog-commit doubles; no host pixel claim'
        if args.mode=='audit':
            result['status']='AUDIT_ONLY_NATIVE_NOT_RUN'; code=0
        else:
            if platform.system()!='Darwin' or not shutil.which('xcrun'):
                result['status']='BLOCKED_NO_MACOS_XCODE'; code=2
            else:
                with tempfile.TemporaryDirectory(prefix='website-swift-gates-') as temp:
                    t=Path(temp)
                    support=(HERE/'HostPrelude.swift').read_text()
                    common=imports+support+catalog+pack+operation
                    src=t/'Extracted.swift'; src.write_text(common+core)
                    mainfile=t/'main.swift';mainfile.write_text((HERE/'HostMain.swift').read_text())
                    obj=t/'zip.o'
                    if run(['xcrun','clang','-c',chat/'MSPetZip.c','-o',obj],log): raise RuntimeError('real miniz compile failed')
                    if args.mode in ['host','all']:
                        sdk=subprocess.check_output(['xcrun','--sdk','macosx','--show-sdk-path'],text=True).strip()
                        arch='arm64' if platform.machine()=='arm64' else 'x86_64'
                        for v in ['5','6']:
                            base=['xcrun','swiftc','-sdk',sdk,'-target',arch+'-apple-macosx13.0','-swift-version',v,'-import-objc-header',chat/'MSPetZip.h']
                            binary=t/('host-'+v)
                            if run(base+[src,*bank_sources,mainfile,tests/'MSWebsiteNonhumanFixture.swift',obj,'-o',binary],log): raise RuntimeError('Swift '+v+' compilation failed')
                            if run([binary,tests],log): raise RuntimeError('Swift '+v+' runtime assertions failed')
                            for name,old,new in [
                                ('path','return parts.count <= 16 && parts.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." && $0.utf8.count <= 255 }','return true'),
                                ('outfit','outfitToken(outfit.id)','true'),
                                ('identity','guard stored == meta else','guard true else')]:
                                text=common+core
                                if old not in text: raise RuntimeError('mutation anchor drift: '+name)
                                mutant=t/(name+'.swift');mutant.write_text(text.replace(old,new))
                                bad=t/(name+'-'+v)
                                if run(base+[mutant,*bank_sources,mainfile,tests/'MSWebsiteNonhumanFixture.swift',obj,'-o',bad],log): raise RuntimeError('mutant must compile: '+name)
                                if run([bad,tests],log)==0: raise RuntimeError('SURVIVED_COMPILED_MUTANT: '+name)
                        result['host']='PASS_SWIFT5_SWIFT6_AND_6_COMPILED_MUTANTS'
                    if args.mode in ['sdk','all']:
                        sdk=subprocess.check_output(['xcrun','--sdk','iphonesimulator','--show-sdk-path'],text=True).strip()
                        arch=platform.machine(); target=('arm64' if arch=='arm64' else 'x86_64')+'-apple-ios15.5-simulator'
                        module=t/'Minis.swiftmodule'
                        full=t/'WholeModel.swift';full.write_text(imports+'import UIKit\n'+support+catalog+pack+operation+whole)
                        # Whole unmodified UIKit model is compiled; no UIKit compatibility renderer.
                        developer=Path(subprocess.check_output(['xcode-select','-p'],text=True).strip())
                        frameworks=developer/'Platforms/iPhoneSimulator.platform/Developer/Library/Frameworks'
                        swift_test_support=developer/'Platforms/iPhoneSimulator.platform/Developer/usr/lib'
                        if not swift_test_support.is_dir(): raise RuntimeError('XCTest Swift support path unavailable')
                        for v in ['5','6']:
                            cmd=['xcrun','swiftc','-sdk',sdk,'-target',target,'-swift-version',v,'-F',frameworks,'-I',swift_test_support,'-L',swift_test_support,'-import-objc-header',chat/'MSPetZip.h']
                            if run(cmd+['-emit-module','-enable-testing','-module-name','Minis',full,*bank_sources,'-emit-module-path',module],log): raise RuntimeError('UIKit SDK model compile failed')
                            testsrc=[tests/n for n in ['MSWebsiteImportTests.swift','MSWebsiteOutfitTests.swift','MSWebsiteNonhumanFixture.swift','MSWebsiteNonhumanTests.swift','MSWebsiteCooTests.swift']]
                            if run(cmd+['-typecheck','-I',t]+testsrc,log): raise RuntimeError('XCTest compile failed')
                        result['UIKit']='PASS_WHOLE_MODEL_AND_XCTEST_COMPILE_ONLY_NOT_RUN'
                    if args.mode=='build-for-testing':
                        if not args.derived_data: raise RuntimeError('--derived-data required (outside source tree)')
                        cmd=['xcodebuild','-project',app/'src/ios/Minis.xcodeproj','-scheme','Minis','-configuration','Debug','-sdk','iphonesimulator','-destination','generic/platform=iOS Simulator','-derivedDataPath',args.derived_data,'-only-testing:MinisTests/MSWebsiteImportTests','-only-testing:MinisTests/MSWebsiteOutfitTests','-only-testing:MinisTests/MSWebsiteNonhumanTests','CODE_SIGNING_ALLOWED=NO','build-for-testing']
                        if run(cmd,log): raise RuntimeError('build-for-testing failed')
                        bundles=list(args.derived_data.glob('Build/Products/*/MinisTests.xctest'))
                        if not bundles: raise RuntimeError('built XCTest bundle missing')
                        for n in NAMES:
                            if not any(list(b.rglob(n+'.zip')) for b in bundles): raise RuntimeError('BUILT_RESOURCE_MISSING: '+n)
                        result['simulatorXCTest']='BUILT_ONLY_NOT_RUN_NO_DEVICE_STARTED'
                    result['status']='PASS';code=0
    except Exception as e:
        result['error']=str(e)
    args.result.parent.mkdir(parents=True,exist_ok=True)
    args.result.write_text(json.dumps(result,ensure_ascii=False,indent=2)+'\n')
    print(json.dumps({k:v for k,v in result.items() if k not in ['commands','inputs']},ensure_ascii=False,indent=2))
    return code
if __name__=='__main__': sys.exit(main())
