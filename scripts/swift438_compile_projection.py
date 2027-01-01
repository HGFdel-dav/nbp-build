"""Test-only inverse for the Swift compiler fixes above 86d18a05.

Only the exact four current files may be inverted, never an unknown edit.
Use this exclusively at historical comparisons, not live behavior checks.
The fixed row edits are 1-based in the *new* file. Both hashes are mandatory.
"""
from pathlib import Path
import hashlib


def _sha(text):
    return hashlib.sha256(text.encode('utf-8')).hexdigest()


# Exact compiler-fix layer at 97d5fac2, BEFORE the two UI overlays.
# New hash, prior hash, (first line, count to remove, old text) per edit.
COMPILER_REPAIRS = {
    'src/ios/Agent/Chat/AIChatViewModel.swift': (
        'a2fd23492039ca1c2715418b059329f51b04a15fc5b38a59b05666c14b53a2ae',
        'ab55b12e535fcc2e916f6be983a96f64a8209799037d059840121b0191138d56', (
            (2975, 1, ''),
            (5485, 0, '    @MainActor\n'),
        )),
    'src/ios/Agent/MessageList/CollectionViewMessageListV3.swift': (
        'b88065eff59ebd11f5d56c91147becb2af27674f710aa8c5b5ff3e6653d90c2f',
        'd170bcb6b8ff04724c4dd1b0afeba20eb4b3d39261909df652e2364952b94931', (
            (2860, 10, '            Publishers.CombineLatest5(\n                vm.$isProcessing, vm.$autoRetryAttempt,\n                vm.$autoRetryCountdown, vm.$canResume, vm.$retryMarkerVisible\n            )\n            .removeDuplicates { a, b in\n                a.0 == b.0 && a.1 == b.1 && a.2 == b.2 && a.3 == b.3 && a.4 == b.4\n            }\n            .receive(on: DispatchQueue.main)\n            .sink { [weak self] _ in self?.updateLastCellBridge() }\n            .store(in: &subscriptions)\n'),
        )),
    'src/ios/Views/Settings/EnvironmentVariablesView.swift': (
        '36c0888e3dd4ac15a47ff3dd7a44b82cbed8bcbc9f1d37f1fce3cd9c5cef186b',
        '555b384a2c63ad9b7b4c894d381ef6e11781edface1fe31ab8b31eb5e24fdb22', (
            (160, 1, '                    if let enabled { store.setEnabled(id: entry.id, enabled) }\n'),
        )),
    'src/ios/Views/Chat/AIChatView.swift': (
        '1780e3af2273eb17373c156f03b02293ddcc0ac0a8714bd354d1dca9244c1499',
        'e768e4c5607601295856857428e6fc530ed3222b337c34da2bf5499b6f9e3fe6', (
            (2650, 1, ''),
            (6125, 1, ''),
            (6184, 1, ''),
            (6288, 1, ''),
            (6462, 1, ''),
            (6503, 1, ''),
            (6514, 1, ''),
        )),
}


LIST = 'src/ios/Agent/MessageList/CollectionViewMessageListV3.swift'
CHAT = 'src/ios/Views/Chat/AIChatView.swift'
# Reviewed avatar / retry / localization snapshots -> exact 97d5fac2 bytes.
# No baseline files, git commands or diff generation at import or validation.
UI_REPAIRS = {
    LIST: (
        '900f671ea17387d36eeba1e05deb2452885ecb26e0f9cb3b81500b33d42b00f4',
        COMPILER_REPAIRS[LIST][0], (
            (554, 1, '            .accessibilityLabel(Text(AppLocalized("Minis: Retrying")))\n'),
            (2898, 10, ''),
            (4912, 34, ''),
            (5080, 2, ''),
            (5093, 2, ''),
            (5102, 1, '            let key = "\\(text.count)|\\(Int(usableTextWidth))|\\(Int(fontSize))|\\(attachCount)|\\(text.hashValue)" + (receiptHeight > 0 ? "|receipt" : "")\n'),
            (5180, 1, '            let total = textH + 20 + rowChrome + attachH + 1 + receiptHeight\n'),
            (5320, 3, '                return "w:\\(id.uuidString):\\(n):\\(a)" + (msg(id)?.turnContinuationBlock == nil ? "" : ":receipt")\n'),
        )),
    CHAT: (
        'e604628141d91f2d22a611055a6e24f35ad8dd74c7d16410533404fb73f07191',
        COMPILER_REPAIRS[CHAT][0], (
            (1426, 1, '            Text(AppLocalized("\\(name) is unavailable. It may have been deleted or not yet synced from iCloud."))\n'),
            (2554, 1, '                forcePullToast = AppLocalized("Marked \\(n) records for sync. iCloud is uploading now.")\n'),
            (2580, 1, '                    forcePullToast = AppLocalized("Pulled \\(pulled) records · removed \\(deleted) local")\n'),
            (2584, 1, '                    forcePullToast = AppLocalized("Force Pull failed: \\(msg) — local messages preserved")\n'),
            (2950, 2, '''                                ? AppLocalized("\\(modelName), group, signed in", comment: "VoiceOver value: model picker, group-bound, authenticated")
                                : AppLocalized("\\(modelName), group, not signed in", comment: "VoiceOver value: model picker, group-bound, not authenticated"))
'''),
            (2953, 2, '''                                ? AppLocalized("\\(modelName), signed in", comment: "VoiceOver value: model picker, authenticated")
                                : AppLocalized("\\(modelName), not signed in", comment: "VoiceOver value: model picker, not authenticated"))
'''),
            (5805, 1, '                            result = AppLocalized("Imported provider \\"\\(label)\\".")\n'),
            (8589, 19, '''                } else if trace.events.isEmpty {
                    Text(AppLocalized("No retries so far in this run."))
                        .foregroundColor(.secondary).padding()
                } else {
                    List {
                        Section {
                            ForEach(trace.events.reversed()) { event in
                                RetryDetailsRow(event: event)
                            }
                        } header: {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(AppLocalizedFormat("%lld retry event(s) in this run", Int64(trace.events.count)))
                                if trace.ended {
                                    Text(AppLocalized("This generation has ended. This is its last retry record."))
                                        .font(.footnote).foregroundColor(.secondary)
                                }
                            }
                            .textCase(nil)
                        }
                    }.listStyle(.insetGrouped)
'''),
            (8642, 42, '''        case .unfinished: return (AppLocalized("Unfinished"), .secondary)
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: summary.0).foregroundColor(.orange).accessibilityHidden(true)
                Text(summary.1).font(.subheadline.weight(.semibold))
                Spacer(minLength: 2)
                Text(result.0).font(.caption.weight(.medium)).foregroundColor(result.1)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Capsule().fill(result.1.opacity(0.12)))
            }
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: Self.clock.string(from: event.time))
                if let n = event.attempt, let total = event.maxAttempts {
                    Text(AppLocalizedFormat("Attempt %lld of %lld", Int64(n), Int64(total)))
                }
            }.font(.caption.monospacedDigit()).foregroundColor(.secondary)
            if let delay = event.delaySeconds {
                Text(AppLocalizedFormat("Planned wait: %lld s", Int64(delay)))
                    .font(.caption).foregroundColor(.secondary)
            }
            Text(verbatim: AppLocalizedFormat("Model: %@", event.model)).font(.subheadline)
            if let target = event.switchedTo {
                Text(verbatim: AppLocalizedFormat("Switched to: %@", target)).font(.subheadline)
            }
            if !event.reason.isEmpty {
                Text(verbatim: event.reason).font(.footnote).foregroundColor(.secondary)
                    .lineLimit(6).textSelection(.enabled)
            }
        }.padding(.vertical, 4)
'''),
        )),
}

VM = 'src/ios/Agent/Chat/AIChatViewModel.swift'
# Reviewed 439 warm-up recovery -> exact 97d5fac2 before the compiler inverse.
UI_REPAIRS[VM] = (
    'c040db2569585a6804f78d1fd450fd5529702c39c668cf3f5897342e628973e5',
    COMPILER_REPAIRS[VM][0], (
        (7168, 17, '            guard let target = self.budgetCompactionTarget(before: budgetProtectedRawId)\n                    ?? self.withinTurnCompactionTarget(before: budgetProtectedRawId),\n                  let taskIndex = self.agentHistory.firstIndex(where: { $0.dbMessageId == budgetProtectedRawId }),\n                  let anchorIndex = self.agentHistory.firstIndex(where: { $0.dbMessageId == target.rawId }),\n'),
        (7231, 15, '            let outcome = await ProviderTurnRun.$isRecoverySummary.withValue(true) {\n                await ProviderTurnRun.$current.withValue(nil) {\n                    await self.compactBefore(target.uiId, allowDuringProcessing: true, explicitRawAnchor: target.rawId,\n                        validity: recoveryIsCurrent, recoveryRun: recoveryRun)\n                }\n            }\n            guard outcome == .success else {\n                if !recoveryIsCurrent() { recoveryRun?.noteCompactionFailure(.scopeChanged) }\n                else if outcome == .cancelled { recoveryRun?.noteCompactionFailure(.cancelled) }\n                else if outcome == .skipped { recoveryRun?.noteCompactionFailure(.skipped) }\n                return nil\n            }\n'),
        (7249, 3, '            guard let marker = self.cachedLatestMarker, marker.id != markerBefore,\n                  marker.version >= 2, marker.lastCompactedMessageId == target.rawId,\n'),
        (7255, 1, '                  persisted.version == marker.version, persisted.lastCompactedMessageId == target.rawId else {\n'),
        (7258, 13, '            guard recoveryIsCurrent(), self.cachedLatestMarker?.id == marker.id else {\n'),
        (7273, 12, '            let history = self.effectiveAgentHistory()\n'),
        (7292, 8, ''),
    ))

# Keep the public (live SHA, pre-compiler SHA, edits) contract for composer.
# No UI change shifts any of the compiler repair line numbers.
REPAIRS = COMPILER_REPAIRS.copy()
for _path, (_live, _, _ui) in UI_REPAIRS.items():
    _, _prior, _compiler = COMPILER_REPAIRS[_path]
    REPAIRS[_path] = (_live, _prior, tuple(sorted(_ui + _compiler)))


def before_ui_changes(path, text, *, require_live=False):
    """Undo only reviewed post-438 overlays, keeping the compiler repairs in place."""
    return _inverse(path, text, UI_REPAIRS.get(path), require_live)


def before_compile_fix(path, text, *, require_live=False):
    if path in UI_REPAIRS:
        restored = before_ui_changes(path, text, require_live=require_live)
        if restored == text:  # Unknown or rolled back: do not fall through.
            return text
        text = restored
    return _inverse(path, text, COMPILER_REPAIRS.get(path), require_live)


def _inverse(path, text, rule, require_live):
    if rule is None:
        return text
    current, prior, edits = rule
    if _sha(text) != current:
        if require_live:
            raise ValueError('Unexpected build 438 compiler input: ' + path)
        return text
    rows = text.splitlines(keepends=True)
    for first, count, old in reversed(edits):
        i = first - 1
        if not 0 <= i <= i + count <= len(rows) or ''.join(rows[i:i+count]) == old:
            raise ValueError('Invalid repair range: ' + path)
        rows[i:i+count] = [old]
    result = ''.join(rows)
    if _sha(result) != prior:
        raise ValueError('Unexpected historical bytes: ' + path)
    return result


def _variants(path, text, prior):
    lines = text.splitlines(keepends=True)
    yield prior
    yield text[1:]
    yield text + '// extra'
    yield text.replace('\n', '\r\n')
    for first, count, old in REPAIRS[path][2]:
        i = first - 1
        yield ''.join(lines[:i] + ['// drift\n'] + lines[i:])
    if path in UI_REPAIRS:
        # Reject the complete intermediate, not just partial rollbacks. Also
        # change bytes *inside* each replaced range, keeping its length fixed.
        yield before_ui_changes(path, text, require_live=True)
        yield '\ufeff' + text
        for first, count, old in UI_REPAIRS[path][2]:
            i = first - 1
            yield ''.join(lines[:i] + [old] + lines[i+count:])
            yield ''.join(lines[:i] + ['!' + lines[i][1:]] + lines[i+1:])


def check_live_repairs(root):
    rejected = 0
    for path, rule in REPAIRS.items():
        text = (root / path).read_bytes().decode('utf-8')
        prior = before_compile_fix(path, text, require_live=True)
        projections = [before_compile_fix]
        if path in UI_REPAIRS:
            if _inverse(path, text, rule, True) != prior:
                raise ValueError('Inconsistent combined repair: ' + path)
            projections.append(before_ui_changes)
        for wrong in _variants(path, text, prior):
            for project in projections:
                if project(path, wrong) != wrong:
                    raise ValueError('Projected unreviewed bytes: ' + path)
                try:
                    project(path, wrong, require_live=True)
                except ValueError:
                    pass
                else:
                    raise ValueError('Accepted unreviewed bytes: ' + path)
            rejected += 1
    print(f'PASS Swift compiler-fix exact inverse: {len(REPAIRS)} files, {rejected} negative cases')


if __name__ == '__main__':
    check_live_repairs(Path(__file__).resolve().parents[1])
