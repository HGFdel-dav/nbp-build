"""Test-only inverse for the Swift compiler fixes above 86d18a05.

Only the exact four current files may be inverted, never an unknown edit.
Use this exclusively at historical comparisons, not live behavior checks.
The fixed row edits are 1-based in the *new* file. Both hashes are mandatory.
"""
from pathlib import Path
import hashlib


def _sha(text):
    return hashlib.sha256(text.encode('utf-8')).hexdigest()


# New hash, prior hash, (first line, count to remove, old text) per edit.
REPAIRS = {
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


def before_compile_fix(path, text, *, require_live=False):
    rule = REPAIRS.get(path)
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


def check_live_repairs(root):
    rejected = 0
    for path, (_, _, edits) in REPAIRS.items():
        text = (root / path).read_bytes().decode('utf-8')
        prior = before_compile_fix(path, text, require_live=True)
        lines = text.splitlines(keepends=True)
        variants = [prior, text[1:], text + '// extra', text.replace('\n', '\r\n')]
        for first, count, old in edits:
            i = first - 1
            variants.append(''.join(lines[:i] + ['// drift\n'] + lines[i:]))
        for wrong in variants:
            if before_compile_fix(path, wrong) != wrong:
                raise ValueError('Projected unreviewed bytes: ' + path)
            try:
                before_compile_fix(path, wrong, require_live=True)
            except ValueError:
                rejected += 1
            else:
                raise ValueError('Accepted unreviewed bytes: ' + path)
    print(f'PASS Swift compiler-fix exact inverse: {len(REPAIRS)} files, {rejected} negative cases')


if __name__ == '__main__':
    check_live_repairs(Path(__file__).resolve().parents[1])
