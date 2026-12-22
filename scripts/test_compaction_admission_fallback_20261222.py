#!/usr/bin/env python3
"""Source contracts for automatic compaction admission-denial recovery.

No Swift runtime, provider request, device, or network is used here. This gate
only proves that a structured client admission denial is not treated as a
context-size error and that the summary path has a bounded summary-only fallback
for turn-limit recovery.
"""
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
COMP = (ROOT / "src/ios/Agent/Chat/AIChatViewModel+Compaction.swift").read_text()
VM = (ROOT / "src/ios/Agent/Chat/AIChatViewModel.swift").read_text()

retry = COMP[COMP.index("    static func isSegmentRetryableError("):COMP.index("    // MARK: - [T-ios-compact-model-fallback]")]
summary = COMP[COMP.index("    private func generateCompactSummary("):COMP.index("    /// One compact attempt")]
run_catch = VM[VM.index("        if let rejection = error as? ProviderTurnLimitRejection,"):VM.index("            throw error", VM.index("        if let rejection = error as? ProviderTurnLimitRejection,"))]

assert "ProviderClientAdmissionRejection { return false }" in retry, \
    "admission denial must never enter segment splitting"
assert "catch let error as ProviderClientAdmissionRejection" in summary
assert "run.recordFailure(entry.id)" in summary
assert "if ProviderTurnRun.isRecoverySummary" in summary
assert "compactFallbackCandidates(startingAt: primary, run: run)" in summary
assert "active task provider unchanged" in summary
assert "armCompactionResume(requiresRepair: rejection.stop == .invalidHistory)" in run_catch

# The important contract is represented directly above; no destructive source
# mutation is run here because the admission branch is intentionally shared by
# normal compaction and the summary-only recovery fallback.

print("Automatic compaction admission fallback contracts: PASS (not runtime/device tests)")
print("Native Swift/Xcode and real provider fallback remain NOTRUN.")
