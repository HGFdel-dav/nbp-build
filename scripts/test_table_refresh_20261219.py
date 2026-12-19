#!/usr/bin/env python3
"""Extract the production width gate; source checks are not UIKit validation."""
import argparse
from collections import Counter
import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / 'src/ios/Views/Chat/SelectableMarkdownView.swift'
FIXTURE = ROOT / 'scripts/fixtures/table_refresh_20261219.swift'
SIGNATURE = '    private static func consumeAttachmentWidthChange('
MARKER = '    /* ACTUAL_WIDTH_CHANGE */'


def require(condition, message):
    if not condition:
        raise AssertionError(message)


def between(text, start, end):
    require(text.count(start) == 1, 'non-unique extraction start: ' + start)
    tail = text[text.index(start):]
    require(end in tail, 'missing extraction end: ' + end)
    return tail[:tail.index(end)]


def extract(text):
    view = between(text, 'final class SelectableMarkdownTextView:',
                   '// MARK: - SelectableMarkdownView (UIViewRepresentable)')
    helper = between(view, SIGNATURE, '\n    /// Tracks the last computed intrinsic content height')
    require(helper.rstrip().endswith('}'), 'incomplete production function')
    return {
        'helper': helper.rstrip(),
        'width': between(text, '        let currentWidth = textContainer.size.width',
                         '        // Width unchanged —'),
        'uav': between(text, '    func updateAttachmentViews() {',
                       '    /// Re-layout attachment views after an async image/video load completes.'),
        'refresh': between(text, '    private func performRefreshAttachmentViews() {',
                           '    /// [T-ios-memo-key-ignores-render-state] Walk up to the owning'),
        'window': between(view, '    override func didMoveToWindow() {', '    // MARK: Layout'),
        'commit': between(text, '        if !fastPathTaken {',
                          '        // Walk attachments that mutated their content in place'),
        'fitting': between(view, '    override func sizeThatFits(_ size: CGSize) -> CGSize {',
                           '    override var intrinsicContentSize: CGSize {'),
    }


def contracts(parts):
    h, w = parts['helper'], parts['width']
    for token in (
        'guard currentWidth.isFinite, currentWidth > 0 else { return false }',
        'let isInitial = !lastWidth.isFinite || lastWidth <= 0',
        'guard isInitial || abs(currentWidth - lastWidth) > 0.5 else { return false }',
        'lastWidth = currentWidth',
        'if isInitial, hasAttachmentViews,',
        'attachmentWidth.isFinite, attachmentWidth > 0,',
        'abs(currentWidth - attachmentWidth) <= 0.5 {\n            return false',
        '\n        return true\n',
    ):
        require(token in h, 'production width gate lost: ' + token)
    require(h.index('lastWidth = currentWidth') < h.index('if isInitial, hasAttachmentViews'),
            'must consume first width before skipping/reentry')
    require(all(t not in h + w for t in ('currentWidth >= 100', 'currentWidth < 2000',
                                        'window != nil', 'DispatchQueue', 'lastComputedHeight =')),
            'width gate must not invent cutoffs, wait for window, schedule, or freeze height')
    call = ('if Self.consumeAttachmentWidthChange(\n            currentWidth,\n'
            '            lastWidth: &lastLayoutWidth,\n'
            '            attachmentWidth: lastUAVWidth,\n'
            '            hasAttachmentViews: !attachmentViews.isEmpty\n        ) {')
    require(call in w, 'layout must call the actual extracted product function')
    require(w.count('coord.cachedSizes.removeAll(keepingCapacity: true)') == 1,
            'one shared width invalidation path required')
    for token in ('lastSizedStorageLen = -1', 'lastSizedWidth = -1',
                  'table.invalidateCachedLayoutForWidthChange()',
                  'lm.invalidateLayout(forCharacterRange: r, actualCharacterRange: nil)',
                  'if !attachmentViews.isEmpty {\n                refreshAttachmentViews()',
                  '} else if hasUnrenderedAttachments {', '                updateAttachmentViews()',
                  '                invalidateIntrinsicContentSize()',
                  '                invalidateCellSizeIfNeeded()'):
        require(token in w, 'rotation/recovery path lost: ' + token)
    u = parts['uav']
    for token in ('currentTableGenSum == lastUAVTableGenSum',
                  'liveScroll.onInteractionEnded =', 'tableAttach.needsViewRebuild',
                  'tableAttach.preservedScrollOffset = oldScroll.contentOffset',
                  'imageAttach.onLoad =', 'videoAttach.onLoad =',
                  'mathAttach.onLoad =', 'scheduleCoalescedMathRefresh()',
                  'lastUAVWidth = self.textContainer.size.width'):
        require(token in u, 'attachment mutation/completion path lost: ' + token)
    r = parts['refresh']
    for token in ('guard window != nil else {', 'pendingRefreshAfterWindowAttach = true',
                  'if isRefreshingAttachments {', 'layoutManager.ensureLayout(for: container)',
                  'lastSizedStorageLen = -1', 'lastSizedWidth = -1', 'lastComputedHeight = 0',
                  'lastUAVStorageLen = -1', 'lastUAVWidth = -1', 'lastUAVViewCount = -1',
                  '        updateAttachmentViews()', 'layout.invalidateMemo(forKey: key)',
                  'coord.cachedSizes.removeAll(keepingCapacity: true)',
                  'coord.cachedSizeMarkdownCount = -1', '        invalidateCellSizeIfNeeded()'):
        require(token in r, 'async refresh correction lost: ' + token)
    require('attachment refresh requested (width/media/recovery/interaction)' in r,
            'refresh log must not assert that every caller is media')
    require('if pendingRefreshAfterWindowAttach {' in parts['window']
            and 'self?.refreshAttachmentViews()' in parts['window'], 'detached load must replay')
    c = parts['commit']
    require(c.index('context.coordinator.fadeAnimator.cancelAll()') <
            c.index('textView.attributedText = attributed'), 'cancel old fade before replace')
    require('textView.invalidateTextMeasurementKeys()' in c, 'same-length rewrites need invalidation')
    require('context.coordinator.fadeAnimator.scheduleAnimation' in c, 'stream fade must remain')
    require('defer {' in parts['fitting'] and
            'textContainer.size.width = oldWidth' in parts['fitting'] and
            'textContainer.size.height = oldHeight' in parts['fitting'],
            'fitting probe must restore geometry')


def source_negatives(parts):
    mutations = [
        ('helper', 'currentWidth.isFinite, ', '', 'nonfinite current'),
        ('helper', '        lastWidth = currentWidth\n', '', 'unconsumed baseline'),
        ('helper', 'if isInitial, hasAttachmentViews,', 'if hasAttachmentViews,', 'rotation suppressed'),
        ('helper', 'if isInitial, hasAttachmentViews,', 'if isInitial,', 'missing views hidden'),
        ('helper', 'attachmentWidth.isFinite, ', '', 'unknown UAV accepted'),
        ('helper', 'abs(currentWidth - attachmentWidth) <= 0.5', 'true', 'different first width hidden'),
        ('helper', 'currentWidth > 0 else', 'currentWidth >= 100 && currentWidth < 2000 else', 'invented cutoffs'),
        ('width', 'if Self.consumeAttachmentWidthChange(', 'if unusedWidthGate(', 'dead product helper'),
        ('width', 'coord.cachedSizes.removeAll(keepingCapacity: true)', '', 'rotation size cache retained'),
        ('width', 'table.invalidateCachedLayoutForWidthChange()', '', 'rotation columns retained'),
        ('width', '                updateAttachmentViews()', '', 'missing attachments never built'),
        ('uav', 'currentTableGenSum == lastUAVTableGenSum', 'true', 'same-length table mutation hidden'),
        ('uav', 'tableAttach.preservedScrollOffset = oldScroll.contentOffset', '', 'horizontal offset lost'),
        ('refresh', 'layoutManager.ensureLayout(for: container)', '', 'placeholder layout retained'),
        ('refresh', '        invalidateCellSizeIfNeeded()', '', 'async growth never corrected'),
        ('window', 'self?.refreshAttachmentViews()', '', 'window recovery dropped'),
        ('commit', 'textView.invalidateTextMeasurementKeys()', '', 'same-length text hidden'),
        ('commit', 'context.coordinator.fadeAnimator.scheduleAnimation', 'unusedFade', 'fade disabled'),
        ('fitting', 'textContainer.size.width = oldWidth', '', 'probe contaminates live width'),
    ]
    for part, old, new, label in mutations:
        require(parts[part].count(old) == 1, 'invalid mutation: ' + label)
        mutant = dict(parts)
        mutant[part] = mutant[part].replace(old, new, 1)
        try:
            contracts(mutant)
        except AssertionError:
            continue
        raise AssertionError('unsafe source variant survived: ' + label)
    return len(mutations)


def harness(parts):
    template = FIXTURE.read_text()
    require(template.count(MARKER) == 1, 'fixture must inject the real product body once')
    require('consumeAttachmentWidthChange(' not in template.replace('Self.consumeAttachmentWidthChange(', ''),
            'fixture must not reimplement width policy')
    return template.replace(MARKER, parts['helper'])


def log_evidence(path):
    """Only anchored runtime records; do not count echoed code/old analyses."""
    windows = {'hot': ('08:37:24', '08:37:48'), 'quiet': ('08:41:37', '08:41:53')}
    result = {key: {'counts': Counter(), 'samples': []} for key in windows}
    actual = re.compile(r'^\[(\d\d:\d\d:\d\d)\] 2026-12-19 \d\d:\d\d:\d\d\.\d+ Minis\[27250:539237\] \[([^]]+)\]')
    sizes = re.compile(r'^\[(\d\d:\d\d:\d\d)\] \[IOS15Size\] (in |out )')
    for number, line in enumerate(path.open(errors='replace'), 1):
        event, size = actual.match(line), sizes.match(line)
        if not event and not size:
            continue
        stamp = (event or size)[1]
        for label, (start, end) in windows.items():
            if not start <= stamp <= end:
                continue
            row = result[label]
            tags = []
            if size:
                tags.append('IOS15Size_untagged')
            else:
                if event[2] == 'AttachHotPath':
                    tags.append('AttachHotPath')
                if event[2] == 'MarkdownRenderer':
                    if '[RND] mid=0D43D224 ' in line:
                        tags.append('RND_summary_0D43D224')
                    if re.search(r'\[RND\] table#\d CACHE HIT', line):
                        tags.append('RND_table_cache_hit')
                if event[2] == 'CellSizing' and '[CellSizing] INVALIDATE idx=2382 ' in line:
                    tags.append('CellSizing_INVALIDATE_2382')
                    require('est=594 → pref=1411 cached=false' in line,
                            'different invalidation found; re-evaluate evidence')
                if event[2] == 'TextContainerGuard':
                    tags.append('TextContainerGuard')
            row['counts'].update(tags)
            if any(t in tags for t in ('AttachHotPath', 'RND_summary_0D43D224',
                                      'CellSizing_INVALIDATE_2382')) and len(row['samples']) < 6:
                row['samples'].append({'line': number, 'text': line.rstrip()})
    return result


def run_native(parts, compiler):
    native_mutations = [
        ('unconsumed_initial_width', '        lastWidth = currentWidth\n', ''),
        ('all_initial_refreshes', 'if isInitial, hasAttachmentViews,', 'if false, hasAttachmentViews,'),
        ('missing_views_hidden', 'if isInitial, hasAttachmentViews,', 'if isInitial,'),
        ('rotation_suppressed', 'if isInitial, hasAttachmentViews,', 'if hasAttachmentViews,'),
        ('first_wrong_width_hidden', 'abs(currentWidth - attachmentWidth) <= 0.5', 'true'),
        ('arbitrary_width_cutoffs', 'currentWidth > 0 else', 'currentWidth >= 100 && currentWidth < 2000 else'),
    ]
    stages = []
    with tempfile.TemporaryDirectory(prefix='table-refresh-20261219-') as directory:
        directory = Path(directory)
        for version in ('5', '6'):
            for label, old, new in [('baseline', '', '')] + native_mutations:
                current = dict(parts)
                if old:
                    require(current['helper'].count(old) == 1, 'non-unique native mutation')
                    current['helper'] = current['helper'].replace(old, new, 1)
                source, binary = directory / 'fixture.swift', directory / 'fixture'
                source.write_text(harness(current))
                command = [compiler, '-swift-version', version, '-parse-as-library', str(source), '-o', str(binary)]
                compiled = subprocess.run(command, capture_output=True, text=True, timeout=120)
                require(compiled.returncode == 0,
                        f'Swift {version} {label} compile failed:\n' + compiled.stdout + compiled.stderr)
                executed = subprocess.run([str(binary)], capture_output=True, text=True, timeout=30)
                if label == 'baseline':
                    require(executed.returncode == 0 and
                            executed.stdout.splitlines().count('TABLE_REFRESH_NATIVE_PASS checks=52') == 1,
                            f'Swift {version} fixture failed:\n' + executed.stdout + executed.stderr)
                else:
                    require(executed.returncode != 0 and 'FAIL ' in executed.stdout + executed.stderr,
                            f'Swift {version} unsafe behavior survived: {label}')
                stages.append(f'swift{version}:{label}:PASS')
    return stages


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument('--source-only', action='store_true')
    modes.add_argument('--require-native', action='store_true')
    parser.add_argument('--emit-harness', type=Path)
    parser.add_argument('--log', type=Path)
    args = parser.parse_args()
    parts = extract(SOURCE.read_text())
    contracts(parts)
    rejected = source_negatives(parts)
    generated = harness(parts)
    require(parts['helper'] in generated, 'product body was changed during injection')
    if args.emit_harness:
        args.emit_harness.parent.mkdir(parents=True, exist_ok=True)
        args.emit_harness.write_text(generated)
    result = {
        'source': 'PASS', 'source_negatives_rejected': rejected,
        'production_function_sha256': hashlib.sha256(parts['helper'].encode()).hexdigest(),
        'native': 'NOTRUN', 'fixture_assertions': 52,
        'UIKit_compiled': False, 'device_tested': False,
        'evidence_limit': 'Initial same-width redundant invalidation proven in source; runtime 159-cycle cause unproven.',
    }
    if args.log:
        result['log_evidence'] = log_evidence(args.log)
    rc = 0
    if args.source_only:
        result['reason'] = 'explicit source-only; Swift 5/6 fixture not executed'
    else:
        compiler = shutil.which('swiftc')
        if not compiler:
            result['reason'] = 'swiftc unavailable; native validation required'
            rc = 1
        else:
            result['native_stages'] = run_native(parts, compiler)
            result['native'] = 'PASS_SWIFT5_SWIFT6'
    print(json.dumps(result, ensure_ascii=False, indent=2))
    return rc


if __name__ == '__main__':
    raise SystemExit(main())
