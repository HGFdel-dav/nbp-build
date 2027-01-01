#!/usr/bin/env python3
"""Offline source contracts + exact production-extracted native Swift fixture.
Default runs source checks only. --require-native must fail if swiftc is absent.
No Python request-comparison simulation, network, device, actual credentials or CI.
Native uses Swift 5 (main app setting) and macOS CryptoKit; NOT an iOS build.
"""
import argparse
import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import test_multikey_scope_20261207 as extract

ROOT = Path(__file__).resolve().parents[1]
P = ROOT / 'src/ios/Providers'
BASE = 'dbc488a66cea8bfca5b98a98b65c8224cd69e4f5'
FIXTURE = ROOT / 'scripts/fixtures/model_entry_request_scope_20261216.swift'
ENTRY = (P / 'ModelEntry.swift').read_text()
LLM = (P / 'LLMTypes.swift').read_text()
CHAT = (P / 'ProviderChatAPI.swift').read_text()
TURN = (P / 'ProviderTurnCompaction.swift').read_text()
METHOD = '    func hasSameRequestConfiguration('
OLD_CHAT = '            if let entry,ProviderConfigStore.shared.entry(for:entry.id) != entry {return false}'
OLD_TURN = '            if let entry, ProviderConfigStore.shared.entry(for: entry.id) != entry { return "entry_configuration" }'
NEW_CHAT = '            if let entry, !entry.hasSameRequestConfiguration(as: ProviderConfigStore.shared.entry(for: entry.id)) { return false }'
NEW_TURN = '            if let entry, !entry.hasSameRequestConfiguration(as: ProviderConfigStore.shared.entry(for: entry.id)) { return "entry_configuration" }'

# Exhaustive stored-field audit. A newly added property fails the source contract
# until classified; there is deliberately no blanket catalog-fields allowlist.
AUDIT = {
    'LLMModel': {
        'id': 'exact identity', 'displayName': 'presentation only after enrichment',
        'provider': 'effective capabilities/auth + voice + format gate',
        'modalityOverride': 'effective capabilities + raw-nil text format gate',
        'contextWindow': 'effective contextWindowTokens (actual fallback)',
        'maxOutputTokens': 'effective optional cap; unknown stays distinct',
        'supportsReasoning': 'effective tri-state; wire consumes both ??true and ??false',
        'interleavedReasoningField': 'decoder and reasoning-passback gate',
        'reasoningEffortValues': 'optional exact-spelling set; nil != [] on OFF path',
        'declaresNoEffortTiers': 'effective optional declaration, conservative',
        'effortDeclarationIsAuthoritative': 'effective optional declaration, conservative',
        'voiceRole': 'effective input/output voice eligibility, not raw catalog tag',
    },
    'ModelOverrides': {
        'displayName': 'presentation only; rebuild preserves wire declarations',
        'maxOutputTokens': 'effective model cap', 'modalityOverride': 'effective model capabilities',
        'contextWindow': 'effective contextWindowTokens', 'supportsReasoning': 'effective tri-state',
        'maxThinkingLevel': 'effectiveMaxThinkingLevel ceiling',
        'temperature': 'exact optional request input', 'topP': 'exact optional request input',
        'customHeaders': 'exact optional dictionary, including reserved-header edits',
        'extraBodyParams': 'exact optional dictionary',
    },
    'ModelEntry': {
        'uuid': 'legacy bookkeeping only', 'providerInstanceId': 'exact identity',
        'baseModel': 'effective model audited above; masked base caps may change',
        'overrides': 'audited above, not blanket equality',
        'isCustom': 'conservative catalog absence/deletion lifecycle fence',
        'isHidden': 'exact visibility/safety fence', 'userModifiedAt': 'sync timestamp only',
        'absentSince': 'availability boolean, not timestamp identity',
    },
}

def baseline(name):
    return subprocess.check_output(['git', 'show', f'{BASE}:src/ios/Providers/{name}.swift'], cwd=ROOT, text=True)

def stored_fields(text, marker):
    prefix = extract.top(text, marker).split('\n    init(', 1)[0]
    return set(re.findall(r'^    (?:let|var) (\w+):[^\n{]+$', prefix, re.M))

def contracts(entry=ENTRY, chat=CHAT, turn=TURN):
    body = extract.declaration(entry, METHOD)
    model = extract.declaration(entry, '    var model: LLMModel {')
    base = baseline('ModelEntry')
    original_model = extract.declaration(base, '    var model: LLMModel {')
    without_helper = entry[:entry.index('    /// Request-lifetime equivalence')] + entry[entry.index('    var effectiveMaxThinkingLevel:'):]
    unchanged = without_helper.replace(model, original_model, 1) == base
    def has(*parts): return all(part in body for part in parts)
    field_audit = all(stored_fields(LLM if name == 'LLMModel' else entry, f'struct {name}:') == set(fields)
                      for name, fields in AUDIT.items())
    return {
        'stored_fields_exhaustively_audited': field_audit,
        'persistence_equality_hash_and_other_code_unchanged': unchanged,
        'deleted_identity_safety_fences': has('guard let current,', 'providerInstanceId == current.providerInstanceId',
            'baseModel.id == current.baseModel.id', 'isCustom == current.isCustom', 'isHidden == current.isHidden',
            'isUnavailableFromProvider == current.isUnavailableFromProvider else { return false }'),
        'effective_not_raw_base_or_full_entry': has('let capturedModel = model', 'let currentModel = current.model')
            and all(x not in body for x in ('uuid ==', 'displayName ==', 'userModifiedAt ==', 'absentSince ==',
                'baseModel ==', 'overrides ==', 'self == current')),
        'effective_context_and_output': has('capturedModel.contextWindowTokens == currentModel.contextWindowTokens',
            'capturedModel.maxOutputTokens == currentModel.maxOutputTokens'),
        'thinking_and_decoder_fields': has(*[f'capturedModel.{f} == currentModel.{f}' for f in
            ('supportsReasoning', 'interleavedReasoningField', 'declaresNoEffortTiers', 'effortDeclarationIsAuthoritative')],
            'effectiveMaxThinkingLevel == current.effectiveMaxThinkingLevel',
            'capturedModel.reasoningEffortValues.map { Set($0) } == currentModel.reasoningEffortValues.map { Set($0) }'),
        'capabilities_voice_and_format_gate': has('capturedModel.capabilities == currentModel.capabilities',
            'capturedAllowsChat == currentAllowsChat', 'capturedModel.modalityOverride ?? .textOnly',
            'currentModel.modalityOverride ?? .textOnly',
            'capturedModel.isVoiceInputCandidate == currentModel.isVoiceInputCandidate',
            'capturedModel.isVoiceOutputCandidate == currentModel.isVoiceOutputCandidate'),
        'request_overrides_exact_including_nil_empty': has(*[f'overrides.{f} == current.overrides.{f}'
            for f in ('temperature', 'topP', 'customHeaders', 'extraBodyParams')]),
        'rebuild_preserves_request_catalog_declarations': all(s in model for s in (
            'reasoningEffortValues: baseModel.reasoningEffortValues',
            'declaresNoEffortTiers: baseModel.declaresNoEffortTiers',
            'rebuilt.effortDeclarationIsAuthoritative = baseModel.effortDeclarationIsAuthoritative',
            'rebuilt.voiceRole = baseModel.voiceRole')),
        'chat_guard_and_stop_key_checks': chat.count(NEW_CHAT) == 1
            and 'ProviderConfigStore.shared.entry(for:entry.id) != entry' not in chat
            and 'guard !Task.isCancelled,' in chat
            and 'manager.primaryKeyEpoch(for: instance.id) == primaryEpoch' in chat
            and 'manager.isCurrentCredentialSnapshot(credentials, for:instance.id)' in chat,
        'turn_guard_and_stop_key_checks': turn.count(NEW_TURN) == 1
            and 'ProviderConfigStore.shared.entry(for: entry.id) != entry' not in turn
            and 'ProviderMultiKeyManager.shared.primaryKeyEpoch(for: instance.id) != primaryEpoch' in turn
            and 'manager.isCurrentCredentialSnapshot(credentials, for: instance.id)' in turn,
    }

def harness():
    # Reuse IO-only fixture scaffolding and exact real credential manager.
    # DO NOT reuse its synthetic model types or old whole-entry assertions.
    support = extract.fixture_support()
    for marker in ('struct ModelEntry:', 'struct ScopeModality:', 'struct ScopeModel:'):
        old = extract.top(support, marker)
        assert support.count(old) == 1
        support = support.replace(old, '', 1)
    # The IO fixture uses a single-line enum; replace that declaration only.
    old_type, = [line for line in support.splitlines() if line.startswith('enum ProviderType:')]
    assert old_type.endswith(' }') and support.count(old_type) == 1
    assert support.count('var supportsCustomUserAgent: Bool {') == 1
    support = support.replace(old_type, (P / 'ProviderTypes.swift').read_text(), 1)
    assert support.count('var model = ScopeModel()') == 1
    support = support.replace('var model = ScopeModel()',
        'var model = LLMModel(id: "scope-model", displayName: "Fixture", provider: "OpenAI")', 1)
    product = '\n'.join(extract.top(LLM, m) for m in (
        'struct ModelModality:', 'enum ProviderAuthMethod:', 'struct ModelCapabilities:',
        'struct LLMModel:', 'enum ThinkingLevel:', 'extension LLMModel {', 'enum VoiceRole {'))
    product += '\n' + (P / 'ThinkingLevelCatalog.swift').read_text() + '\n' + ENTRY
    adapters = '''
// Unused catalog IO dependencies trap or return no rows; no request semantics.
enum ModelsDevAPI { static func enrichModel(_ model: LLMModel) -> LLMModel { fatalError("unexpected enrich IO") } }
enum XAIModelsAPI { static let allModels: [LLMModel] = [] }
enum KimiModelsAPI { static let allModels: [LLMModel] = [] }
struct AppLogger { init(category: String) {} ; func info(_ message: String) {} }
'''
    source = ('// Exact current production bodies, generated only for offline native testing.\n'
        + '\n'.join(extract.top(extract.MULTI, m) for m in extract.TOP_MARKERS)
        + '\n' + support + '\n' + product + '\n' + adapters + '\nimport CoreFoundation\n'
        + extract.top(extract.CAPACITY, 'enum ProviderCapacityNumbers {')
        + '\n' + extract.task_format_boundary() + '\n' + CHAT + '\n@MainActor\n'
        + extract.top(TURN, 'enum ProviderTurnCompaction {')
        + '\n' + extract.top(TURN, 'struct ProviderTurnLimitRejection:')
        + '\n' + FIXTURE.read_text())
    for fragment in (ENTRY, CHAT, extract.top(TURN, 'enum ProviderTurnCompaction {'),
                     extract.top(LLM, 'struct LLMModel:'), extract.top(LLM, 'extension LLMModel {')):
        assert source.count(fragment) == 1, 'extract must remain byte exact and unique'
    assert all(x not in source for x in ('ScopeModel', 'ScopeModality', 'URLSession', 'SecItemCopyMatching', 'import Security'))
    assert source.count('func hasSameRequestConfiguration(') == 1
    return source


def mutants():
    # Text mutations test source-contract sensitivity ONLY, not Swift execution.
    cases = [
        ('drop-hidden-fence', 'isHidden == current.isHidden,', ''),
        ('drop-availability-fence', 'isUnavailableFromProvider == current.isUnavailableFromProvider', 'true'),
        ('drop-model-identity', 'baseModel.id == current.baseModel.id,', ''),
        ('drop-context-limit', 'capturedModel.contextWindowTokens == currentModel.contextWindowTokens', 'true'),
        ('drop-output-limit', 'capturedModel.maxOutputTokens == currentModel.maxOutputTokens', 'true'),
        ('drop-thinking-authority', 'capturedModel.effortDeclarationIsAuthoritative == currentModel.effortDeclarationIsAuthoritative', 'true'),
        ('drop-effort-set', 'capturedModel.reasoningEffortValues.map { Set($0) } == currentModel.reasoningEffortValues.map { Set($0) }', 'true'),
        ('drop-modality', 'capturedModel.capabilities == currentModel.capabilities', 'true'),
        ('drop-temperature', 'overrides.temperature == current.overrides.temperature', 'true'),
        ('drop-top-p', 'overrides.topP == current.overrides.topP', 'true'),
        ('drop-headers', 'overrides.customHeaders == current.overrides.customHeaders', 'true'),
        ('drop-body', 'overrides.extraBodyParams == current.overrides.extraBodyParams', 'true'),
        ('drop-rebuild-authority', 'rebuilt.effortDeclarationIsAuthoritative = baseModel.effortDeclarationIsAuthoritative', ''),
    ]
    rejected = {}
    for label, old, new in cases:
        assert ENTRY.count(old) == 1, label
        rejected[label] = not all(contracts(entry=ENTRY.replace(old, new, 1)).values())
    rejected['restore-full-chat-equality'] = not all(contracts(chat=CHAT.replace(NEW_CHAT, OLD_CHAT)).values())
    rejected['restore-full-turn-equality'] = not all(contracts(turn=TURN.replace(NEW_TURN, OLD_TURN)).values())
    assert all(rejected.values()), rejected
    return rejected


def native(compiler, source, result):
    with tempfile.TemporaryDirectory(prefix='local432-model-entry-') as temp:
        swift = Path(temp) / 'scope.swift'; binary = Path(temp) / 'scope'
        swift.write_text(source)
        command = [compiler, '-swift-version', '5', '-parse-as-library', str(swift), '-o', str(binary)]
        built = subprocess.run(command, capture_output=True, text=True, timeout=180)
        result['native_compile'] = {'exit_code': built.returncode, 'stdout': built.stdout, 'stderr': built.stderr}
        assert built.returncode == 0, 'native compile failure is NOT a behavioral test result'
        ran = subprocess.run([str(binary)], capture_output=True, text=True, timeout=120)
        result['native_run'] = {'exit_code': ran.returncode, 'stdout': ran.stdout, 'stderr': ran.stderr}
        assert ran.returncode == 0, 'native fixture failed'
        receipt = re.findall(r'^MODEL_ENTRY_SCOPE_RECEIPT cases=(\d+) assertions=(\d+)$', ran.stdout, re.M)
        labels = re.findall(r'^CASE PASS: (.+)$', ran.stdout, re.M)
        assert len(receipt) == 1 and len(labels) == len(set(labels)) == int(receipt[0][0])
        assert int(receipt[0][0]) >= 60 and int(receipt[0][1]) >= 500
        result['native'] = 'PASS'


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--require-native', action='store_true')
    parser.add_argument('--result', type=Path)
    args = parser.parse_args()
    result = {'status': 'FAIL', 'native': 'NOTRUN', 'source_only_not_swift_behavior': True, 'exit_code': 1}
    try:
        checks = contracts(); result['source_contracts'] = checks
        assert all(checks.values()), [key for key, ok in checks.items() if not ok]
        result['source_mutants_rejected'] = mutants()
        source = harness()
        result['harness_sha256'] = hashlib.sha256(source.encode()).hexdigest()
        result['harness_bytes'] = len(source.encode())
        result['fixture_sha256'] = hashlib.sha256(FIXTURE.read_bytes()).hexdigest()
        result['field_audit'] = AUDIT
        compiler = shutil.which('swiftc')
        result['swiftc_available'] = compiler is not None
        if not args.require_native:
            result.update(status='SOURCE_PASS', exit_code=0, reason='source contracts/extraction only; native NOTRUN')
        elif not compiler:
            result.update(status='BLOCKED', reason='swiftc unavailable; native compile/run NOTRUN; no Python behavioral substitute')
        else:
            result['native'] = 'FAIL'
            native(compiler, source, result)
            result.update(status='PASS', exit_code=0, source_only_not_swift_behavior=False)
    except Exception as error:
        result['error'] = f'{type(error).__name__}: {error}'
    finally:
        output = json.dumps(result, ensure_ascii=False, indent=2) + '\n'
        if args.result:
            args.result.parent.mkdir(parents=True, exist_ok=True); args.result.write_text(output)
        print(output, end='')
    return result['exit_code']


if __name__ == '__main__':
    raise SystemExit(main())
