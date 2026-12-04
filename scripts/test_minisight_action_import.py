#!/usr/bin/env python3
"""Local source/fixture checks; --require-native MUST run on macOS CI.
No device, network, build-project changes or CI dispatch. The native harness
compiles the REAL Catalog.swift (only UI thumbnail types are stubbed).
"""
import argparse, binascii, json, pathlib, platform, shutil, struct, subprocess, tempfile, zlib
ROOT = pathlib.Path(__file__).resolve().parents[1]
CAT = ROOT / 'src/ios/Agent/Chat/MiniSightCatalog.swift'
UI = ROOT / 'src/ios/Views/Settings/MiniSightHomePage.swift'
FIX = ROOT / 'scripts/fixtures/minisight_action_import'

def png(w, h):
    def chunk(name, data):
        return struct.pack('>I', len(data)) + name + data + struct.pack('>I', binascii.crc32(name + data) & 0xffffffff)
    rows = b''.join(b'\0' + ((b'\xff\0\0\xff' if y < h//2 else b'\0\0\xff\xff') * w) for y in range(h))
    return b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', w, h, 8, 6, 0, 0, 0)) + chunk(b'IDAT', zlib.compress(rows)) + chunk(b'IEND', b'')

def gif(w=96, h=117):
    result = b'GIF89a' + struct.pack('<HHBBB', w, h, 0xf0, 0, 0) + b'\xff\0\0\0\0\xff'
    for frame, delay in enumerate([4, 17]):
        codes = []
        for y in range(h):
            for x in range(w):
                codes += [4, int(y >= h//2) ^ frame]  # reset dictionary: fixed 3-bit codes
        codes += [5]
        acc = bits = 0
        compressed = bytearray()
        for code in codes:
            acc |= code << bits; bits += 3
            while bits >= 8:
                compressed.append(acc & 255); acc >>= 8; bits -= 8
        if bits: compressed.append(acc & 255)
        result += b'!\xf9\x04\0' + struct.pack('<H', delay) + b'\0\0'
        result += b',' + struct.pack('<HHHHB', 0, 0, w, h, 0) + b'\x02'
        for offset in range(0, len(compressed), 255):
            part = compressed[offset:offset+255]; result += bytes([len(part)]) + part
        result += b'\0'
    return result + b';'

def fixtures(dest):
    dest.mkdir(parents=True, exist_ok=True)
    (dest/'source.png').write_bytes(png(96, 117))
    (dest/'oversize.png').write_bytes(png(4097, 1))
    (dest/'idle.gif').write_bytes(gif())
    manifest = {'schema': 1, 'id': 'BE27E983-68DC-4D38-9755-13BBA99862A9', 'clips': [
        {'id': 'rest', 'role': 'idle', 'frames': [{'file':'idle.gif','index':0,'duration':0.04}, {'file':'idle.gif','index':1,'duration':0.17}]},
        {'id': 'daily-play', 'role':'idleAlt', 'category':'play', 'frames':[{'file':'source.png','index':0,'duration':0.2}]},
        {'id': 'touch', 'role':'tap', 'frames':[{'file':'source.png','index':0,'duration':0.2}]},
        {'id': 'music', 'role':'music', 'frames':[{'file':'idle.gif','index':1,'duration':0.3}]}]}
    (dest/'actions.json').write_text(json.dumps(manifest, indent=2)+'\n')
    return manifest

def static_checks():
    source = CAT.read_text(); ui = UI.read_text().split('struct MiniSightDownloadPage:',1)[1]
    baseline = subprocess.check_output(['git','show','82f9fb1:'+str(CAT.relative_to(ROOT))], cwd=ROOT, text=True)
    for begin,end in [('    static func prepare(', '    private static func verify('), ('    static func preview(', '    /// Records imported by')]:
        current = source.split(begin,1)[1].split(end,1)[0]
        original = baseline.split(begin,1)[1].split(end,1)[0]
        if begin == '    static func prepare(':
            # Approved optional wardrobe path is not the old ordinary importer.
            # Reverse only its exact additions; every ordinary operation remains
            # byte-for-byte checked against the original 82f9fb1 behavior.
            current = current.split('    // Paint once during import, not on a display link.',1)[0]
            additions = [
                ('let maxPixel = kind.wardrobe ? 192 : 1536','let maxPixel = 1536'),
                ('guard let portrait = CGImageSourceCreateThumbnailAtIndex','guard let decoded = CGImageSourceCreateThumbnailAtIndex'),
                ('        let decoded = kind.wardrobe ? try wardrobeSheet(portrait, rose: kind == .roseCape, operation: operation) : portrait\n',''),
                ('let name = String((title + (kind.wardrobe ? (kind == .roseCape ? " · 玫瑰披肩" : " · 薄荷披肩") : "")).prefix(100))','let name = String(title.prefix(100))'),
                ('metadata.layoutVersion = (kind.wardrobe || packRatio) ? 3 : 1','metadata.layoutVersion = packRatio ? 3 : 1'),
            ]
            for inserted, prior in additions:
                assert current.count(inserted) == 1, 'wardrobe contract drift: '+inserted
                current = current.replace(inserted, prior, 1)
            wardrobe = source.split('private static func wardrobeSheet(',1)[1].split('private static func verify(',1)[0]
            for token in ['MSWardrobeTrim(', 'MSWardrobePaint(', 'try operation.check()', 'bitmap(768,936)']:
                assert token in wardrobe,token
        assert current == original, begin+' ordinary path changed'
    assert 'var actionPack: String? = nil' in source
    assert 'guard meta.actionPack == nil else { return nil }' in source
    helper = source.split('enum MiniSightActionImport {',1)[1].split('/// Cancellation is accepted',1)[0]
    for token in ['O_NOFOLLOW','openat(', 'NSFileCoordinator(', 'startAccessingSecurityScopedResource', 'stopAccessingSecurityScopedResource', 'kCGImagePropertyGIFUnclampedDelayTime', 'try decode(imageSource, frame: frame)', 'original-actions.json']:
        assert token in helper, token
    assert 'URLSession' not in helper and 'unzip' not in helper
    for token in ['contentTypes: [.folder], asCopy: false', 'importActionDirectory(', 'documentPickerWasCancelled', 'GIF']:
        assert token in ui, token
    assert 'try verifyAction(meta)' in source
    assert 'category: String? = nil' in source and '"micro", "play", "food", "seasonal", "social"' in source
    assert 'keys == ["id", "role", "frames"] || keys == ["id", "role", "frames", "category"]' in source
    assert 'pet.backup.json' in source.split('private static func collectActionPacks()',1)[1].split('private static func changed()',1)[0]
    print('PASS source guards; ordinary prepare/preview byte-identical to 82f9fb1 after exact optional-wardrobe reversal')

def native(directory):
    source = CAT.read_text()
    for module in ['Combine', 'SwiftUI', 'UIKit']:
        source = source.replace('import '+module+'\n', '')
    start = source.index('enum MiniSightPetPalette:')
    end = source.index('/// All full-image I/O', start)
    source = source[:start] + source[end:]
    support = '''\nimport CoreGraphics
// Diagnostic output is outside this file/catalog harness. Keep the production
// calls intact and supply only their logging dependency, not upgrade behavior.
func MSDiagEvent(_ feature: String, _ stage: String, _ result: String, _ fields: [String: Any]) {}
struct UIImage {
    enum Orientation { case up }
    init(cgImage: CGImage, scale: CGFloat, orientation: Orientation) {}
    init?(data: Data) { return nil } // Wrapper unused by this native file/catalog test.
    var cgImage: CGImage? { nil }
}
enum MiniSightPetFile {
    static var directory: URL { URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("documents", isDirectory: true) }
    static var url: URL { directory.appendingPathComponent("pet.png") }
}
'''
    defaults = (ROOT / 'src/ios/MiniSightDefaultAssets.swift').read_text().replace('import UIKit\n', '')
    # Bundle.main on a standalone native harness points at its executable dir.
    # Copy the ACTUAL bundled original artwork; no fake default bytes/parser.
    shutil.copytree(ROOT / 'src/ios/Resources/MiniSightDefaults', directory / 'MiniSightDefaults')
    path = directory/'main.swift'
    # Catalog now has a real website branch. Include the same current model core
    # extraction tested in the required website native gate. UIKit render only
    # is doubled; there is no always-successful website stub or second parser.
    import importlib.util
    gate_path = ROOT/'scripts/website_swift_gates/test_website_native_swift.py'
    spec = importlib.util.spec_from_file_location('website_dependencies', gate_path)
    gate = importlib.util.module_from_spec(spec); spec.loader.exec_module(gate)
    imports, model_core, _, _, _, _ = gate.extract(ROOT)
    render_seams = '''
struct HostSkeleton { let animated: Bool }
enum HostProbe {
    static var actions: [String] = []
    static var layers: [String] = []
}
'''
    path.write_text(imports + source + support + defaults + render_seams + model_core + (FIX/'harness.swift').read_text())
    bridge = directory/'WardrobeFixture.h'
    bridge.write_text('#include "'+str(ROOT/'src/ios/MiniSightCore/MSWardrobePose.h')+'"\n#include "'+str(ROOT/'src/ios/MiniSightCore/MSWardrobeTrim.h')+'"\n#include "'+str(ROOT/'src/ios/Agent/Chat/MSPetZip.h')+'"\n')
    zip_object = directory/'zip.o'
    subprocess.run(['xcrun','--sdk','macosx','clang','-c',str(ROOT/'src/ios/Agent/Chat/MSPetZip.c'),'-o',str(zip_object)], check=True)
    banks = [ROOT/'src/ios/Agent/Chat'/name for name in ['MSWebsiteCooBank.swift','MSWebsiteCooBankIdentity.swift']]
    subprocess.run(['xcrun','--sdk','macosx','swiftc','-swift-version','5','-import-objc-header',str(bridge),str(path),*map(str,banks),str(zip_object),'-o',str(directory/'test')], check=True)
    subprocess.run([str(directory/'test'),str(directory),str(FIX)], check=True)

if __name__ == '__main__':
    p = argparse.ArgumentParser(); p.add_argument('--require-native', action='store_true'); p.add_argument('--generate-fixtures', action='store_true'); a = p.parse_args()
    if a.generate_fixtures: fixtures(FIX)
    static_checks()
    expected = json.loads((FIX/'actions.json').read_text())
    assert [f['duration'] for f in expected['clips'][0]['frames']] == [0.04, 0.17]
    assert (FIX/'source.png').read_bytes() == png(96,117)
    assert (FIX/'idle.gif').read_bytes() == gif()
    print('PASS deterministic synthetic PNG/GIF/JSON fixtures (not native decoding)')
    if platform.system() == 'Darwin' and shutil.which('xcrun'):
        with tempfile.TemporaryDirectory(prefix='minisight-action-test-') as t: native(pathlib.Path(t))
    elif a.require_native:
        raise SystemExit('FAIL: macOS + Xcode Swift required; native tests not executed')
    else:
        print('SKIP native ImageIO/catalog execution: requires macOS CI --require-native')
