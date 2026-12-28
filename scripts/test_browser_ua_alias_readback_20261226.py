#!/usr/bin/env python3
"""Static regression contract for official browser UA aliases/settings readback."""
from pathlib import Path
R=Path(__file__).resolve().parents[1]/'src/ios/Agent/BrowserUse'
a=(R/'BrowserUseActions.swift').read_text();p=(R/'BrowserTabPool.swift').read_text();v=(R/'BrowserManagementView.swift').read_text()
checks={
 'input parser accepts official aliases through common parser':'UserAgentProfile.parse(dict["user_agent"] as? String)' in a,
 'trim case and dash normalization':'trimmingCharacters(in: .whitespacesAndNewlines)' in a and '.lowercased().replacingOccurrences(of: "-", with: "_")' in a,
 'desktop and mobile aliases map to canonical profiles':'case "desktop": return .desktopSafari' in a and 'case "mobile": return .mobileSafari' in a,
 'canonical values remain accepted':'default: return UserAgentProfile(rawValue: key)' in a,
 'bad values remain rejected before tab creation':'input.action == .setUserAgent, input.userAgent == nil' in p and p.index('input.action == .setUserAgent, input.userAgent == nil') < p.index('let explicitTabId ='),
 'error explains aliases and says no change':'aliases: desktop, mobile' in p and 'Nothing was changed.' in p,
 'settings entry exposes a readback method':'func reloadGlobalDefaultsForSettings()' in p and 'syncGlobalDefaultsFromStore()' in p,
 'readback refreshes profile custom UA and dimensions':'flatMap(UserAgentProfile.parse) ?? .mobileSafari' in p and 'let custom = defaults.string(forKey: Self.uaCustomStringKey) ?? ""' in p and 'let width = defaults.integer(forKey: Self.viewportWidthKey)' in p and 'let height = defaults.integer(forKey: Self.viewportHeightKey)' in p,
 'readback does not mutate existing tab managers':'func reloadGlobalDefaultsForSettings()' in p and 'manager.setViewport' not in p[p.index('func reloadGlobalDefaultsForSettings()'):p.index('/// Mature per-tab profile behavior')],
 'UA settings refresh on entry':'pool.reloadGlobalDefaultsForSettings()' in v and 'customUA = pool.customUserAgentString' in v,
 'viewport settings refresh before initializing drafts':'pool.reloadGlobalDefaultsForSettings()\n            if pool.customViewportWidth > 0' in v,
}
for k,ok in checks.items():print(('PASS' if ok else 'FAIL'),k)
print(f'checks={len(checks)} passed={sum(checks.values())} failed={len(checks)-sum(checks.values())}')
raise SystemExit(0 if all(checks.values()) else 1)
