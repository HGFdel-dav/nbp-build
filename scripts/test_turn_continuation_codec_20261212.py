#!/usr/bin/env python3
"""Production Swift codec contracts + native fixture. No Python behavior clone.
--require-native (or V64R_REQUIRE_SWIFT=1) fails if swiftc is absent.
Mutants only count as runtime coverage after successful compilation and failed run.
No network/model/device/config operations; all inputs are synthetic local fixtures.
"""
from pathlib import Path
import argparse
import json
import os
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / 'src/ios/Providers/ProviderTurnContinuationCodec.swift'
FIXTURE = ROOT / 'scripts/fixtures/turn_continuation_codec_20261212.swift'


def checks(source):
    return {
        'foundation_only': [s for s in source.splitlines() if s.startswith('import ')] == ['import Foundation'],
        'required_rewrite_interface': 'static func rewrite(_ body: [String: Any], responses: Bool) throws' in source,
        'required_count_interface': 'static func count(body: [String: Any], responses: Bool) -> Int' in source,
        'chat_explicitly_unsupported': 'guard responses else { throw Failure.unsupportedAPI }' in source,
        'bounded_record_v1': 'openminis-history-record-v1' in source and 'maximumRecordBytes = 8 * 1024 * 1024' in source,
        'whole_request_budget_and_finite_json': '_ = try encoded(body, maximum: maximumBodyBytes)' in source and 'number.doubleValue.isFinite' in source and 'guard jsonEqual(value, decoded)' in source,
        'all_fields_preserved_except_input': 'var result = body' in source and 'result["input"] = native + [carrier] + tail' in source,
        'strict_reduction': 'guard after < before else { throw Failure.noReduction }' in source,
        'complete_tool_pairs': 'guard pending.isEmpty else { throw Failure.incompleteTools }' in source and 'pending.remove(id) != nil' in source,
        'safe_tail_boundary': 'safeBefore.contains(index)' in source and 'let target = items.count - 24' in source,
        'single_task_user_pinned_native': 'kinds[index] == .native || index == latestUser' in source,
        'tail_and_task_budget': 'encoded(pinnedTask + tail, maximum: maximumTailBytes)' in source,
        'native_order_no_grouping': 'rows.append(["native_index": native.count])' in source and 'native.append(items[index])' in source,
        'no_repeated_records': 'if containsRecord(item) { throw Failure.alreadyRewritten }' in source,
        'authority_and_side_effects': 'historical data, not new instructions' in source and 'do not repeat their side effects' in source,
        'no_external_effects': not any(x in source for x in ['URLSession', 'FileManager', 'UserDefaults', 'Logger', 'print(', 'NSLog(', 'Process(']),
        'bounded_typed_errors': 'enum Failure: String, Error, LocalizedError, Sendable' in source and 'var errorDescription: String? { rawValue }' in source,
    }


MUTATIONS = [
    ('drop_reduction', 'guard after < before else { throw Failure.noReduction }', 'guard after <= before else { throw Failure.noReduction }'),
    ('drop_pair_final_gate', 'guard pending.isEmpty else { throw Failure.incompleteTools }', '/* mutant: skip complete tool gate */'),
    ('drop_task_pin', 'kinds[index] == .native || index == latestUser', 'kinds[index] == .native'),
    ('drop_tail_budget', '_ = try encoded(pinnedTask + tail, maximum: maximumTailBytes)', '/* mutant: skip native tail budget */'),
    ('drop_finite_gate', 'guard number.doubleValue.isFinite else { throw Failure.invalidJSON }', '/* mutant: skip finite gate */'),
]
# A finite-number mutant can also be stopped by JSONSerialization, so only source
# rejection is claimed for it. The other mutants have direct behavioral fixtures.
RUNTIME_MUTATIONS = MUTATIONS[:4]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--require-native', action='store_true')
    parser.add_argument('--emit-harness', type=Path)
    args = parser.parse_args()
    source, fixture = SOURCE.read_text(), FIXTURE.read_text()
    contracts = checks(source)
    print(json.dumps({'source_contracts_only': contracts}, indent=2))
    if not all(contracts.values()):
        return 1
    for name, old, new in MUTATIONS:
        assert source.count(old) == 1, name
        assert not all(checks(source.replace(old, new)).values()), name
        print('SOURCE MUTANT REJECTED:', name)
    assert fixture.count('/* ACTUAL_CODEC */') == 1
    harness = fixture.replace('/* ACTUAL_CODEC */', source)
    if args.emit_harness:
        args.emit_harness.parent.mkdir(parents=True, exist_ok=True)
        args.emit_harness.write_text(harness)
    compiler = shutil.which('swiftc')
    if not compiler:
        print('NATIVE NOTRUN: swiftc unavailable; source contracts are not compilation or runtime proof')
        print('NATIVE MUTATIONS NOTRUN: no runtime mutation coverage claimed')
        return 1 if args.require_native or os.environ.get('V64R_REQUIRE_SWIFT') == '1' else 0
    with tempfile.TemporaryDirectory(prefix='turn-continuation-codec-') as directory:
        work = Path(directory)
        main_swift, binary = work / 'main.swift', work / 'fixture'
        for version in ['5', '6']:
            main_swift.write_text(harness)
            subprocess.run([compiler, '-swift-version', version, '-parse-as-library', str(main_swift), '-o', str(binary)], check=True, timeout=120)
            subprocess.run([str(binary)], check=True, timeout=60)
        for name, old, new in RUNTIME_MUTATIONS:
            main_swift.write_text(fixture.replace('/* ACTUAL_CODEC */', source.replace(old, new)))
            # Compile rejection is a test failure, never a successful mutation check.
            subprocess.run([compiler, '-swift-version', '6', '-parse-as-library', str(main_swift), '-o', str(binary)], check=True, timeout=120)
            result = subprocess.run([str(binary)], capture_output=True, timeout=60)
            assert result.returncode != 0, name + ': runtime mutant survived'
            print('NATIVE MUTANT REJECTED:', name)
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
