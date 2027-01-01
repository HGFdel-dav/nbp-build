#!/usr/bin/env python3
"""Exact 439 interface-label inverse for the existing protected model row.
Portable byte/source regression only; not Swift/native/UI or a format probe.
The old provider-pages digest stays unchanged and rejects unknown edits.
"""
from pathlib import Path
import hashlib

ROOT = Path(__file__).resolve().parents[1]
DETAIL = 'src/ios/Views/Providers/ProviderInstanceDetailView.swift'
MARKER = 'private func modelEntryRow('
CURRENT_SHA256 = '9c9991489d7b01b05aa42b523e889c10e7b63ea622d42f18fd16d1abcb1b2800'
PRIOR_SHA256 = 'aebad9dc646fbdcf695b8575ae3f32585b4a4cd3533180b617203bc02730127e'
LABEL_SHA256 = '913bdeda26e89eef8777de43d1f083e61f0a5ee553f06af338fdccbadc66eedc'
LABEL = '''                if let instance, ProviderFormatEvidence.supports(instance),
                   (entry.model.modalityOverride ?? .textOnly).contains(.textOutput) {
                    Text(verbatim: formatEvidence.label(entry.model.id, instance: instance, revision: store.authRevision))
                        .font(.caption2).foregroundStyle(.secondary)
                }
'''


def digest(text):
    return hashlib.sha256(text.encode('utf-8') if isinstance(text, str) else text).hexdigest()


def project_reviewed_model_row439(path, marker, text):
    """Only the pinned complete declaration may lose the pinned display block.

    Keep unknown/old input byte-for-byte; the caller's ORIGINAL full digest
    decides acceptance. No live Git diff, regenerated baseline or broad filter.
    """
    if path != DETAIL or marker != MARKER or digest(text) != CURRENT_SHA256:
        return text
    block = LABEL.encode('utf-8') if isinstance(text, bytes) else LABEL
    assert digest(block) == LABEL_SHA256, '439 label inverse definition changed'
    assert text.count(block) == 1, '439 label block must be exact and unique'
    prior = text.replace(block, block[:0], 1)
    assert digest(prior) == PRIOR_SHA256, '439 inverse changed a protected action'
    return prior


def require_reviewed_live_model_row439(text):
    # The inverse accepts old input unchanged for legacy consumers, but this
    # release must not silently lose its approved display addition.
    assert digest(text) == CURRENT_SHA256, 'unreviewed live 439 model row'


def verify_projection():
    # Same declaration extractor as the existing gate. Its main is not called.
    from test_provider_pages_perf_20261201 import declaration
    live = declaration((ROOT / DETAIL).read_text(), MARKER)
    require_reviewed_live_model_row439(live)
    assert digest(LABEL) == LABEL_SHA256 and live.count(LABEL) == 1
    prior = project_reviewed_model_row439(DETAIL, MARKER, live)
    assert digest(prior) == PRIOR_SHA256 and prior != live
    at = live.index(LABEL)
    assert prior[:at] + LABEL + prior[at:] == live, 'inexact inverse round trip'
    raw = live.encode('utf-8')
    assert project_reviewed_model_row439(DETAIL, MARKER, raw) == prior.encode('utf-8')
    assert project_reviewed_model_row439(DETAIL, MARKER, prior) == prior
    assert project_reviewed_model_row439(DETAIL, MARKER, prior.encode()) == prior.encode()

    # Both the new display clauses and old show/hide/delete/edit/copy actions
    # remain within the complete declaration pins, including position/spacing.
    changes = [
        ('wrong-model', 'label(entry.model.id,', 'label("other-model",'),
        ('wrong-revision', 'revision: store.authRevision', 'revision: 0'),
        ('wrong-provider', 'instance: instance, revision:', 'instance: other, revision:'),
        ('unsupported-provider', 'ProviderFormatEvidence.supports(instance)', 'true'),
        ('unfiltered-modality', '(entry.model.modalityOverride ?? .textOnly).contains(.textOutput)', 'true'),
        ('different-label-style', '.font(.caption2).foregroundStyle(.secondary)\n                }', '.font(.title).foregroundStyle(.secondary)\n                }'),
        ('hidden-toggle', 'updated.isHidden = !entry.isHidden', 'updated.isHidden = false'),
        ('missing-store-update', 'store.updateEntry(updated)', '// store.updateEntry(updated)'),
        ('delete-other-entry', 'pendingDeleteModelEntry = entry', 'pendingDeleteModelEntry = other'),
        ('edit-other-entry', 'editingModelEntry = entry', 'editingModelEntry = other'),
        ('copy-wrong-id', 'entry.compositeKey', 'entry.model.id'),
        ('no-copy', 'UIPasteboard.general.string =', '// UIPasteboard.general.string ='),
        ('unavailable-state', 'isHidden || entry.isUnavailableFromProvider', 'isHidden'),
        ('missing-modality-icons', 'modalityIcons(for: entry.model)', 'EmptyView()'),
        ('wrong-hit-target', '.frame(minWidth: 22, minHeight: 22)', '.frame(minWidth: 1, minHeight: 1)'),
        ('wrong-tap-shape', '.contentShape(Rectangle())', '.contentShape(Circle())'),
        ('new-side-effect', 'Spacer()', 'Spacer(); store.removeInstance(instanceId)'),
    ]
    variants = []
    for name, old, new in changes:
        assert old in live, name
        variants.append((name, live.replace(old, new, 1)))
    variants.extend([
        ('duplicate-label', live.replace(LABEL, LABEL + LABEL, 1)),
        ('moved-label', prior[:-1] + LABEL + prior[-1:]),
        ('label-only', LABEL),
        ('label-fragment', LABEL[:-1]),
        ('leading-comment', '// unreviewed\n' + live),
        ('trailing-comment', live + '\n// unreviewed'),
        ('line-endings', live.replace('\n', '\r\n')),
        ('non-ascii-edit', live.replace('Text(entry.model.id)', 'Text("未审变更")', 1)),
    ])
    rejected = []
    for data in (prior, prior.encode('utf-8')):
        try:
            require_reviewed_live_model_row439(data)
        except AssertionError:
            pass
        else:
            raise AssertionError('live 439 accepted a removed label block')
    rejected.append('missing-live-label')
    for name, bad in variants:
        assert bad != live and bad != prior, name
        for data in (bad, bad.encode('utf-8')):
            projected = project_reviewed_model_row439(DETAIL, MARKER, data)
            assert type(projected) is type(data) and projected == data, name
            assert digest(projected) != PRIOR_SHA256, name
        rejected.append(name)

    # A legacy body cannot use the inverse as an escape hatch either.
    for name, old, new in changes:
        if old not in prior:
            continue
        bad = prior.replace(old, new, 1)
        assert project_reviewed_model_row439(DETAIL, MARKER, bad) == bad
        assert digest(bad) != PRIOR_SHA256, name
        rejected.append('legacy-' + name)
    for path, marker in [(DETAIL + '.other', MARKER), (DETAIL, MARKER + 'other')]:
        for data in (live, raw):
            assert project_reviewed_model_row439(path, marker, data) == data
            assert digest(data) != PRIOR_SHA256
        rejected.append('wrong-scope-' + ('path' if path != DETAIL else 'marker'))
    return {'kind': 'byte/source regression only', 'current_sha256': CURRENT_SHA256,
            'original_protected_sha256': PRIOR_SHA256, 'roundtrip_str_bytes': True,
            'unknown_inputs_unchanged_and_old_lock_rejects': rejected,
            'negative_cases': len(rejected), 'native': False, 'device': False}


if __name__ == '__main__':
    import json
    print(json.dumps(verify_projection(), indent=2))
