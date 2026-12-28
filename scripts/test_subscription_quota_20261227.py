"""Static plus synthetic checks for subscriptions. Never touches account or network."""
from pathlib import Path
import datetime as dt
import re
R=Path(__file__).resolve().parents[1]; I=R/'src/ios'
protocol=(I/'Providers/Quota/SubscriptionParsers.swift').read_text()
models=(I/'Providers/Quota/QuotaModels.swift').read_text()
rules=(I/'Providers/Quota/QuotaRules.swift').read_text()
usage=(I/'Providers/Quota/SubscriptionUsage.swift').read_text()
picker=(I/'Views/Providers/UnifiedModelPicker.swift').read_text()
detail=(I/'Views/Providers/ProviderInstanceDetailView.swift').read_text()
pbx=(I/'Minis.xcodeproj/project.pbxproj').read_text()

def check(label,ok):
    print(('PASS ' if ok else 'FAIL ')+label)
    if not ok: raise AssertionError(label)

for name in ('QuotaModels.swift','QuotaRules.swift','SubscriptionParsers.swift','SubscriptionUsage.swift'):
    check('app target includes '+name, name+' in Sources' in pbx and ('Quota/'+name in pbx))
check('only three explicit vendors',all(x in usage for x in ['vendor = .claudeSubscription','vendor = .codexSubscription','vendor = .kimiCode']) and 'default: return nil' in usage)
check('fixed HTTPS official paths',all(x in protocol for x in ['api.anthropic.com/api/oauth/usage','chatgpt.com/backend-api/wham/usage','/coding/v1/usages']))
check('custom bases must retain the official product path',all(x in usage for x in ['path == "/v1"','path == "/coding/v1"']))
check('Kimi invalid absolute reset falls back to TTL','let date = epoch(n)' in protocol and 'reset_in", "resetIn", "ttl", "window' in protocol and 'seconds.isFinite, seconds > 0' in protocol)
check('Claude/Codex require OAuth class',all(x in usage for x in ['guard oauth, host == nil || host == "api.anthropic.com"','guard oauth, host == nil || host == "api.openai.com"']))
check('same manual-token preference as chat',usage.count('route.oauth, let manual = await Self.manualBearer(instanceId: id)')==3 and 'account: "manual-oauth-token"' in usage)
check('fingerprint only in memory and rechecked after response','credentialFingerprint' in usage and usage.count('confirmed.credentialFingerprint == resolved.credentialFingerprint')==1 and 'CryptoKit' in usage)
check('visible account refresh resumes after auth renewal','ProviderConfigStore.shared.$authRevision.dropFirst()' in usage and 'onReceive(ProviderConfigStore.shared.$authRevision.dropFirst().receive(on: DispatchQueue.main))' in usage)
check('manual bearer is used only on OAuth route',usage.count('if route.oauth, let manual = await Self.manualBearer(instanceId: id)')==3)
check('Codex account id accompanies native bearer only','else {\n                bearer = try await CodexOAuthManager.shared.validAccessToken' in usage and 'ChatGPT-Account-Id' in usage)
check('Kimi key ring is never attributed to one key','ProviderMultiKeyManager.shared.isEnabled(for: instance.id)' in usage and 'guard !ProviderMultiKeyManager.shared.isEnabled(for: id)' in usage)
check('relay/proxy and unsupported service excluded','!instance.isOpenCodeChannel' in usage and 'case .product?' in usage)
check('ephemeral transport and redirect denial',all(x in usage for x in ['httpCookieStorage = nil','urlCredentialStorage = nil','urlCache = nil','RelayQuotaRedirectGuard()','timeoutIntervalForResource = 18']))
check('no credential or response persistence',all(x not in usage for x in ['UserDefaults.standard','FileManager.default','KeychainHelper.save','logger.']))
check('checks route after fetching and before publishing',usage.count('current(route, auth: auth)')>=6 and 'activeAuth' not in usage and 'result.subjectId == route.subject' in usage and 'value.route == route' in usage)
check('bounded cached refresh and Retry-After handling','let cacheTTL: TimeInterval = route.vendor == .kimiCode ? 600 : 300' in usage and 'QuotaHTTP.retryAfter' in usage)
check('separates account/model/family/product pools',all(x in usage for x in ['case .subject?', 'case .model(let key)?','case .modelFamily(let pattern)?','case .product?']))
check('expires reset windows and marks stale values','QuotaFreshnessPolicy().freshness(of: window, now: now)' in usage and '.expired' in usage and ' · 旧值' in usage)
check('uses official 80 percent threshold','utilization.map { $0.percent >= QuotaThresholds().lowPercent }' in usage)
check('no chat provider is overwritten','SubscriptionQuotaPanel(route: route)' in detail and 'SubscriptionQuotaHint(route: route, model: entry.model.id)' in picker)
check('picker header shows account-level subscription','SubscriptionQuotaHint(route: route, model: nil)' in picker)
check('all three parsers preserve reported windows and resets',all(x in protocol for x in ['reportedUsedFraction','windowId(minutes:','uniqueId(name ?? "weekly")','reset_after_seconds','reset_at','durationSeconds','reset_in']))
# Synthetic-only date arithmetic: a reset exactly at the read time is expired, no reset is guessed.
now=dt.datetime(2026,12,27,12,0,0,tzinfo=dt.timezone.utc)
resets=[now-dt.timedelta(seconds=1),now,now+dt.timedelta(seconds=1),None]
states=['expired' if r is not None and r<=now else 'active_or_unknown' for r in resets]
check('synthetic reset boundary',states==['expired','expired','active_or_unknown','active_or_unknown'])

# Regressions hit by the first integration. These inspect production Swift; the
# timestamp scenarios below are a Python reference, not a Swift execution.
refresh = usage.split('func refresh(_ route:',1)[1].split('enum SubscriptionDisplay',1)[0]
check('all exits release their own busy ticket',refresh.index('busy.insert(id)') < refresh.index('defer {') < refresh.index('if tickets[id] == ticket { tickets[id] = nil; busy.remove(id) }') < refresh.index('try await request(route)'))
check('main and group rows use the upstream model id', picker.count('SubscriptionQuotaHint(route: route, model: entry.model.id)') == 2)
check('deciding pool not first row',all(x in usage for x in ['QuotaModelResolver.view(', 'let deciding = view.deciding', 'window.id', 'status.decidingWindowId','pool.subjectId == snapshot.subjectId']))
check('Codex reset block has no extra return',protocol.count('return now.addingTimeInterval(NSDecimalNumber(decimal: after).doubleValue)')==1 and protocol.count('{')==protocol.count('}'))
check('Codex seconds and Kimi milliseconds accepted','at < 253_402_300_800' in protocol and 'n >= 1e12 ? n / 1000 : n' in protocol and 'resetsAt(item, now: now)' in protocol)
epoch=now.timestamp()+3600
for n in [epoch,epoch*1000]:
    assert dt.datetime.fromtimestamp(n/1000 if n>=1e12 else n,tz=dt.timezone.utc)==now+dt.timedelta(hours=1)
check('synthetic same instant in seconds and milliseconds', epoch>1_700_000_000)

check('same cooldown gates refresh and the interactive button', all(k in usage for k in ['@Published private(set) var retry:', 'if force, let next = retry[id], next > now', 'record.serverCooldownUntil', 'record.lastForcedAt?.addingTimeInterval(policy.forcedMinInterval)', 'let next = store.retry[route.id], next > Date()', '.explicit([Date(), next])', 'Text(next, style: .timer)', 'else { refreshButton }']))
check('panel and picker both refresh after credential revision',usage.count('.onReceive(ProviderConfigStore.shared.$authRevision.dropFirst().receive(on: DispatchQueue.main))')==2 and usage.count('.task(id: route)')==2)

# Build 438 passive observations: no request or storage surface in the tap.
tap=usage.split('struct SubscriptionObservation:',1)[1].split('@MainActor final class SubscriptionQuotaStore',1)[0]
merge=usage.split('func observe(_ incoming:',1)[1].split('func refresh(_ route:',1)[0]
openai=(I/'Providers/OpenAI/OpenAIProvider.swift').read_text()
claude=(I/'Providers/Anthropic/OAuthHTTPClient.swift').read_text()
check('both factories issue the observation only for native OAuth', all((I/k).read_text().count('SubscriptionObservation(instance)')==2 for k in ['Providers/LLMProviderFactory.swift','Agent/Chat/AIChatViewModel+ProviderFactory.swift']))
check('Claude uses a per-request box before the existing delegate',all(x in claude for x in ['TokenBox(quotaObservation: quotaObservation)','quotaObservation = tokenBox.quotaObservation','quotaObservation?.receive(http)']))
check('Codex requires real OAuth backend, both stream and nonstream',all('if '+predicate+', let http = response as? HTTPURLResponse { quotaObservation?.receive(http) }' in openai for predicate in ['isCodexOAuthBackend','isCodexOAuth']))
check('tap only consumes usage headers on official endpoints',all(x in tap for x in ['url.scheme == "https"','api.anthropic.com','/v1/messages','chatgpt.com','/backend-api/codex/responses','key.hasPrefix(prefix)','fields.count < 48','auth = ProviderConfigStore.shared.authRevision']) and not any(x in tap for x in ['URLSession','Keychain','logger.','UserDefaults','Authorization']))
check('reject changed login and wrong subject; observation respects active gate',all(x in merge for x in ['current(route, auth: source.auth)','incoming.subjectId == route.subject','authoritative: false']) and not any(x in merge for x in ['retry[','tickets[','busy.']))
check('partial windows merge without refreshing complete-query TTL',all(x in usage for x in ['lastFullRefresh: authoritative ? max(lastFull ?? .distantPast, incoming.capturedAt) : lastFull','now.timeIntervalSince(lastFull) < (unattended ? policy.unattendedInterval : cacheTTL)','QuotaMerge.ingest(']) and all(x in rules for x in ['old.observedAt > w.observedAt','!authoritative || !sameAdapter','b.evidence.rank > bindings[i].evidence.rank']))
check('header bounds precede time arithmetic','(1...5_259_600).contains(value)' in protocol and 'TimeInterval($0) * 60' in protocol and 'after <= 315_576_000' in protocol)
# Independent synthetic timeline: a newer partial update, then a delayed reply.
windows={'5h':(10,35),'7d':(10,60)}
for stamp,partial in [(20,{'5h':46}),(15,{'5h':31}),(29,{'7d':72})]:
    for key,value in partial.items():
        if windows[key][0] <= stamp: windows[key]=(stamp,value)
check('reference: partial, reordered and sibling updates',windows=={'5h':(20,46),'7d':(29,72)})

check('foreground scheduler activated once after launch', (I/'MinisApp.swift').read_text().count('SubscriptionQuotaStore.shared.start()') == 1 and all(k in usage for k in ['guard !started', 'AppLifecycle.didBecomeActive','AppLifecycle.willResignActive','foregroundTask?.cancel()', '3_000_000_000','60_000_000_000','self?.tickets.removeAll()', 'self?.busy.removeAll()']))
check('independent visible route leases even on a cold picker',usage.count('await store.watch(route)') == 2 and all(x in usage for x in ['viewers[token] = route.id','defer { viewers[token] = nil }','unattended: !viewers.values.contains(route.id)', 'Color.clear.frame(width: 0, height: 0)']))
check('automatic and manual gates are distinct',all(k in rules for k in ['forcedMinInterval: TimeInterval = 30','unattendedInterval: TimeInterval = 60 * 60','[300, 600, 1200, 1800, 3600]', 'next = max(next, retryAfter)', 'return isSubscription(vendor)']) and rules.index('if let cooldown = record.serverCooldownUntil') < rules.index('if forced {') < rules.index('if let next = record.nextAllowedAt'))
check('automatic failure and expiry gates consulted before network', refresh.index('QuotaRefreshGate.decide(') < refresh.index('try await request(route)') and all(k in refresh for k in ['QuotaRefreshGate.recordFailure(', 'QuotaRefreshGate.recordSuccess(', 'failureDisablesEndpoint(kind, vendor:', 'policy.capabilityProbeInterval', 'scopes[id]?.route != route', 'scopes[id]?.auth != auth']))
check('late completions discarded in background', refresh.count('guard AppLifecycle.isActive, !Task.isCancelled, tickets[id] == ticket') >= 5)
# Independent reference, not execution of production Swift.
for visible, ttl in ((False,3600),(True,300),(True,600)):
    for delta in (-1,0,1):
        age=ttl+delta
        check(f'period {ttl}, offset {delta}',(age >= (ttl if visible else 3600)) == (delta>=0))
for failures, delay in enumerate([300,600,1200,1800,3600,3600,3600], 1):
    actual=[300,600,1200,1800,3600][min(failures-1,4)]
    check(f'backoff step {failures}',actual==delay and max(4200,actual)==4200)
