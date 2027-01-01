#!/usr/bin/env python3
"""Avatar-only Foundation runtime + strict source boundaries, no Apple/CI/device.

Runs extracted production Swift unchanged. On Linux the UIKit image decoder is
an explicitly labelled fixture-only adapter (not a UIKit/decode validation).
PNG validity/pixel limits remain product code; Apple image/UI checks stay pending.
"""
from pathlib import Path
import argparse, base64, hashlib, json, re, shutil, struct, subprocess, tempfile, zlib

ROOT = Path(__file__).resolve().parents[1]
OWNED = [
    'src/ios/Agent/Session/SoulStore.swift',
    'src/ios/Shared/Config/ConfigRegistry+Builtins.swift',
    'src/ios/NativeOffloads/ConfigOffloadBridge.swift',
    'src/ios/Agent/Backup/BackupExporter.swift',
    'src/ios/Agent/Backup/BackupImporter+Categories.swift',
    'src/ios/Agent/Sync/V2/ChatStoreSyncHydrators.swift',
]

def between(text, start, end):
    assert text.count(start) == 1, start
    part = text.split(start, 1)[1]
    assert end in part, end
    return start + part.split(end, 1)[0]

def png(w, h, rgb):
    def chunk(kind, payload):
        return struct.pack('>I', len(payload)) + kind + payload + struct.pack('>I', zlib.crc32(kind + payload))
    return b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', w, h, 8, 2, 0, 0, 0)) + chunk(b'IDAT', zlib.compress((b'\0' + bytes(rgb) * w) * h)) + chunk(b'IEND', b'')

def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--evidence-dir', type=Path)
    args = parser.parse_args()
    out = args.evidence_dir or Path(tempfile.mkdtemp(prefix='avatar-storage-test-'))
    out.mkdir(parents=True, exist_ok=True)
    texts = {p: (ROOT / p).read_text() for p in OWNED}
    soul, config, bridge, exporter, importer, sync = [texts[p] for p in OWNED]
    results = []
    def check(name, ok):
        results.append({'name': name, 'passed': bool(ok), 'kind': 'source-boundary'})
    check('only_userIcon_profile_case', re.findall(r'case (\w+) = "user-', between(soul, 'enum SoulProfileField:', 'extension SoulMetadata {')) == ['userIcon'])
    prompt = between(soul, 'enum SystemPromptBuilder {', '// MARK: - Reusable SwiftUI text view')
    baseline_prompt = subprocess.check_output(['git', 'show', 'HEAD:' + OWNED[0]], cwd=ROOT, text=True)
    baseline_prompt = between(baseline_prompt, 'enum SystemPromptBuilder {', '// MARK: - Reusable SwiftUI text view')
    check('entire_prompt_builder_byte_identical_to_HEAD', prompt == baseline_prompt)
    for word in ['userName', 'userCall', 'webSearch']:
        check('no_added_' + word, word not in soul and ('soul.' + word) not in config)
    user_config = between(config, '            path: "soul.userIcon",', '        r.register(ClosureField(\n            path: "soul.lang",')
    check('config_image_read_is_summary', 'SoulIconImage.isDataURI(raw) ? "<image>" : raw' in user_config)
    check('config_sensitive_not_revertable', 'risk: .sensitive, revertable: false' in user_config)
    check('config_validates_before_explicit_revision', user_config.index('.normalized(raw)') < user_config.index('.editProfile(.userIcon,'))
    check('config_reuses_source_resolver', '(field.path == "soul.icon" || field.path == "soul.userIcon")' in bridge)
    check('source_resolution_precedes_confirmation', bridge.index('SoulIconSource.resolveToDataURI(rawIcon)') < bridge.index('// 2. Enqueue confirmation.'))
    check('existing_audit_image_redaction_retained', 'auditNewValue = .string("<image>")' in bridge and 'displayOld = "<image>"' in bridge)
    write_section = between(bridge, '// 2. Enqueue confirmation.', '// MARK:')
    check('confirmation_precedes_registry_writes', 'case .fieldWrite' in write_section and 'write(' in write_section)
    check('independent_sidecar_names', 'static let userSidecarName = "SOUL.user-icon.png"' in soul and 'static let sidecarName = "SOUL.icon.png"' in soul)
    check('decode_guards_size_signature_square', all(s in soul for s in ['icon.utf8.count <= SoulIconSource.maxStoredChars', 'data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10])', 'image.width == image.height', 'image.width <= Int(SoulIconImage.storedPixels)']))
    check('sidecar_rejects_symlink', 'info.isRegularFile == true, info.isSymbolicLink != true' in soul)
    check('backup_snapshot_main_actor', 'let soulFiles = try await MainActor.run' in exporter and 'try await exportMemory(dataDir:' in exporter)
    check('backup_user_png_never_blindly_copied', 'if name == SoulIconImage.userSidecarName { continue }' in importer and 'SoulStore.restoreBackupSoul(from: from)' in importer)
    build = between(sync, '    private static func buildSoul()', '    /// Apply an inbound SoulV2')
    check('sync_snapshot_one_actor_turn', build.count('await MainActor.run') == 1 and 'SoulStore.userIconFileURL' in build and 'SoulStore.latestModification(urls)' in build)
    check('sync_outbound_no_new_empty_payload_policy', 'guard let file = SoulStore.load() else { return nil }' in build and 'file.metadata == .default' not in build)
    check('sync_inbound_original_exact_seed_guard', 'if markdown == defaultContent,' in soul and 'serializedForWire(localFile) != defaultContent { return }' in soul)
    check('save_merges_latest_avatar', 'let resolved = merged(incoming, local: load(), preferIncoming: true)' in soul)
    check('cached_metadata_from_merged_save', 'cachedMetadata = resolved.metadata' in soul)
    check('user_component_no_assistant_fallback', 'sparkle' not in between(soul, 'struct UserAvatarView:', '/// Persistent personality/identity file'))
    native = between(soul, 'struct SoulMetadata:', '// MARK: - Reusable SwiftUI text view')
    # Source-image helpers are copied from production, not reimplemented.
    image = between(soul, '    private static let prefix =', '    /// Why an image was refused.')
    helpers = between(soul, '    static let sidecarName =', '    /// Centre-crop to 1:1,')
    limit = re.search(r'static let maxStoredChars[^\n]*', soul).group(0)
    generated = ['import Foundation\n#if canImport(UIKit)\nimport UIKit\n#endif\n']
    samples = [('pngA', 1, 1, (240, 5, 20)), ('pngB', 1, 1, (10, 220, 30)), ('pngWide', 2, 1, (1, 2, 3)), ('pngLarge', 97, 97, (1, 2, 3))]
    for name, w, h, rgb in samples:
        generated.append('let ' + name + ' = Data(base64Encoded: "' + base64.b64encode(png(w, h, rgb)).decode() + '")!\n')
    generated.append('''
#if !canImport(UIKit)
// This adapter recognizes only the generated PNG fixtures by exact bytes.
// It is NOT an implementation/test of UIKit decoding or a product fallback.
struct TestCGImage { let width: Int; let height: Int }
struct UIImage {
    let cgImage: TestCGImage?
    init?(data: Data) {
        if data == pngA || data == pngB { cgImage = TestCGImage(width: 1, height: 1) }
        else if data == pngWide { cgImage = TestCGImage(width: 2, height: 1) }
        else if data == pngLarge { cgImage = TestCGImage(width: 97, height: 97) }
        else { return nil }
    }
}
#endif
enum SoulIconImage {
    enum RejectionReason: Error { case unreadable }
    static let storedPixels: CGFloat = 96
''')
    generated += [image, helpers, '}\nenum SoulIconSource { ' + limit + ' }\n']
    generated.append('''
enum AIChatViewModel { static var minisMemoryPersistentDir = URL(fileURLWithPath: "/tmp/avatar-uninitialized") }
struct AppLogger {
    init(category: String) {}
    func error(_ value: String) {}
    func warning(_ value: String) {}
}
actor ChatStore {
    static let shared = ChatStore()
    func markDirty(recordType: String, recordId: String) {}
}
''')
    backup_native = '\n'.join([
        'enum BackupManifest { struct CategoryStat { let entries: Int; let bytes: Int64; let encrypted: Bool } }',
        'enum BackupCategory: String { case memory }',
        'struct CategoryReport { let category: String; var imported = 0; var skipped = 0; var unreadable = 0 }',
        'actor AvatarBackupFixture { let fm = FileManager.default',
        between(exporter, '    private func exportMemory(dataDir:', '    // MARK: - Providers'),
        between(importer, '    private func importMemory(root:', '    // MARK: - Providers'),
        'func export(dataDir: URL) async throws -> BackupManifest.CategoryStat { try await exportMemory(dataDir: dataDir) }',
        'func restore(root: URL) async throws -> CategoryReport { try await importMemory(root: root) }',
        '}',
    ])
    generated += [native, backup_native, (ROOT / 'scripts/fixtures/avatar_storage_20270101.swift').read_text()]
    swift = out / 'AvatarStorageNative.swift'
    swift.write_text('\n'.join(generated))
    compiler = shutil.which('swiftc')
    if not compiler:
        raise RuntimeError('swiftc is required; do not convert runtime tests to a static pass')
    command = [compiler, '-swift-version', '5', '-parse-as-library', str(swift), '-o', str(out / 'avatar-storage-native')]
    build = subprocess.run(command, text=True, capture_output=True, timeout=240)
    (out / 'foundation-build.log').write_text(build.stdout + build.stderr)
    if build.returncode:
        (out / 'source-checks.json').write_text(json.dumps(results, indent=2) + '\n')
        raise RuntimeError('Swift compile failed; see ' + str(out / 'foundation-build.log'))
    run = subprocess.run([str(out / 'avatar-storage-native')], text=True, capture_output=True, timeout=120)
    (out / 'foundation-run.log').write_text(run.stdout + run.stderr)
    runtime = json.loads(run.stdout) if run.returncode == 0 else {'error': run.stderr, 'returncode': run.returncode}
    report = {'checks': results, 'source_passed': sum(x['passed'] for x in results), 'source_total': len(results), 'runtime': runtime, 'compiler_command': command, 'sha256': {p: hashlib.sha256((ROOT / p).read_bytes()).hexdigest() for p in OWNED}, 'limits': ['UIKit decoding is a fixture-only adapter on Linux; not Apple validation.', 'No app typecheck/build, UI/cancellation taps, device, actual CloudKit, or model requests.']}
    (out / 'TEST-EVIDENCE.json').write_text(json.dumps(report, ensure_ascii=False, indent=2) + '\n')
    print(json.dumps(report, ensure_ascii=False, indent=2))
    assert all(r['passed'] for r in results), 'source boundary failure'
    assert run.returncode == 0, 'Foundation runtime failure retained in logs'
    assert runtime.get('failed') == 0, 'Foundation runtime assertion failure'

if __name__ == '__main__':
    main()
