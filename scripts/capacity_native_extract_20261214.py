"""Verbatim production capacity declarations for native extraction (NOT a compiler)."""
from pathlib import Path
from test_turn_retry_entry_20261212 import declaration
ROOT=Path(__file__).resolve().parents[1]
def product_types():
 source=(ROOT/'src/ios/Providers/AgentProvider.swift').read_text()
 return '\n'.join(declaration(source,s) for s in ['enum AgentContentPart:','struct ReasoningEcho:','struct AgentMessage:'])
def history_fingerprint():
 return declaration((ROOT/'src/ios/Providers/ProviderCapacityRecovery.swift').read_text(),'enum ProviderTaskHistoryFingerprint {')
def scope_boundary():
 return (ROOT/'scripts/fixtures/capacity_scope_boundary_20261214.swift').read_text()
def augment_resume(text):
 # Replace only synthetic transport DTOs, retaining the UI status boundary.
 # The complete ticket/fingerprint/queue/Stop methods remain verbatim.
 start=text.index('enum Part: Sendable {')
 end=text.index('struct FixtureToolBlock:',start)
 actual=product_types()
 text=text[:start]+actual+'\ntypealias Part = AgentContentPart\n'+text[end:]
 text=text.replace('import Foundation','import Foundation\nimport CryptoKit',1)
 replacements={
  'func call(_ id: String) -> Part { .toolUse(id, "tool", "{}", nil) }':'func call(_ id: String) -> Part { .toolUse(id: id, name: "tool", input: [:]) }',
  'func result(_ id: String) -> Part { .toolResult(id, "done", false, nil, nil, nil, nil, nil, nil) }':'func result(_ id: String) -> Part { .toolResult(id: id, name: "tool", content: "done", isError: false) }',
 }
 for old,new in replacements.items():
  assert text.count(old)==1,old
  text=text.replace(old,new,1)
 assert actual in text and 'struct FixtureToolBlock:' in text
 return text+'\n'+history_fingerprint()+'\n'+scope_boundary()+'\n'
def capacity_declarations():
 api=(ROOT/'src/ios/Providers/ProviderChatAPI.swift').read_text()
 return declaration(api,'struct ProviderContextCapacityRejection:')
