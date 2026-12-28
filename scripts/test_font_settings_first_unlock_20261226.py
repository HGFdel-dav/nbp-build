#!/usr/bin/env python3
"""Source guard for FontSettings' 116 first-unlock read-back behavior."""
from pathlib import Path
R=Path(__file__).resolve().parents[1]; p=R/'src/ios/Shared/FontSettings.swift'; s=p.read_text()
def between(a,b):
 i=s.index(a);return s[i:s.index(b,i)]
init=between('    private init() {','    // MARK: - UIKit global application')
reload=between('    private func reloadFontScalesAfterProtectedDataBecomesAvailable() {','    // MARK: - UIKit global application')
checks={
 'ordinary launch still reads the same three persisted FontSettings keys': all(f'FontScaleLevel(rawValue: ud.integer(forKey: Keys.{k})) ?? .default' in init for k in ('chatInput','messageBase','appBase')),
 'only unavailable protected data registers a first-unlock observer': 'if !AppLifecycle.isProtectedDataAvailable {' in init and 'forName: AppLifecycle.protectedDataDidBecomeAvailable' in init,
 'observer registration is followed by a protected-data race recheck': init.index('addObserver(') < init.index('if AppLifecycle.isProtectedDataAvailable {',init.index('addObserver(')) and 'reloadFontScalesAfterProtectedDataBecomesAvailable()' in init,
 'callback returns to MainActor and rereads all three stored scales': 'Task { @MainActor in self?.reloadFontScalesAfterProtectedDataBecomesAvailable() }' in init and all(f'FontScaleLevel(rawValue: ud.integer(forKey: Keys.{k})) ?? .default' in reload for k in ('chatInput','messageBase','appBase')),
 'late readback requires protected data and unregisters after success': 'guard AppLifecycle.isProtectedDataAvailable else { return }' in reload and 'removeObserver(observer)' in reload and 'protectedDataObserver = nil' in reload,
 'the existing three defaults keys and reset behavior remain unchanged': all(f'static let {k} = "{v}"' in s for k,v in [('chatInput','fontSettings.chatInputScale'),('messageBase','fontSettings.messageBaseScale'),('appBase','fontSettings.appBaseScale')]) and all(f'{k}Scale = .default' in s for k in ('chatInput','messageBase','appBase')),
}
for label,ok in checks.items(): print(('PASS ' if ok else 'FAIL ')+label)
print(f'checks={len(checks)} passed={sum(checks.values())} failed={len(checks)-sum(checks.values())}')
raise SystemExit(0 if all(checks.values()) else 1)
