"""Offline catalogue/selection tests. No Keychain, network, Swift or UI execution."""
import re,itertools
from pathlib import Path
from urllib.parse import urlsplit
I=Path(__file__).resolve().parents[1]/'src/ios'
def read(p):return (I/p).read_text()
v=read('Providers/Voice/VoiceProviderTemplate.swift'); ui=read('Views/Providers/AddProviderView.swift')
rows=v.split('static let all: [ProviderTemplate] = [')[1].split('        ProviderTemplate(\n')[1:]
assert len(rows)==27
seen=set(); choices={}; voice=0; chat=0; local=set(); trials=0
for row in rows:
    key=re.search(r'id: "([^"]+)"',row)[1];assert key not in seen;seen.add(key)
    server='group: .local' in row
    if server:local.add(key)
    assert ('noKey: true' in row)==server
    opts={}
    for kind,proto,url,suffix,region in re.findall(r'\.(chat|voice)\(\.(\w+), "([^"]+)", appendV1: (true|false),\s*(?:markers: [^\n]+?, )?region: (nil|\.cn|\.global)',row):
        address=urlsplit(url);assert address.hostname
        assert (address.scheme=='https' and not server) or (server and address.hostname=='localhost'),key
        if kind=='voice':
            voice+=1; plan='payg'; assert f'$0.id == "{key}"' in row
        else:
            chat+=1; plan=re.search(r'plan: \.(\w+)',row.split(f'.chat(.{proto}, "{url}"',1)[1])[1]
        slot=(kind,region,plan,proto);assert slot not in opts,(key,slot)
        opts[slot]=(url,suffix)
    assert opts and len(opts)==row.count('.chat(.')+row.count('.voice(.'),key
    choices[key]=opts
    # Model top-down settling of missing region/plan/protocol using actual tuples.
    for desired in itertools.product(['chat','voice'],['.cn','.global','nil'],['payg','token','coding'],['anthropic','openAI']):
        candidates=list(opts)
        for i,field in enumerate(desired):
            allowed=[t for t in candidates if t[i]==field];candidates=allowed or [t for t in candidates if t[i]==candidates[0][i]]
        assert len(candidates)==1 and (desired not in opts or candidates[0]==desired)
        trials+=1
assert (voice,chat)==(9,47) and local=={'lmstudio','ollama'}
assert choices['deepseek']['chat','nil','payg','anthropic'][0].endswith('/anthropic')
assert 'coding-intl' in choices['alibaba']['chat','.global','coding','openAI'][0]
assert 'zhipu-tts' in v and 'BailianEndpoint.markers' in v and 'maas.aliyuncs.com' in v
flow=ui.split('private func applyTemplate(',1)[1].split('private var voiceProviderSection:',1)[0]
assert 'store.addInstance(' not in flow and 'saveAPIKey(' not in flow and 'URLSession' not in flow
checks=[(flow,['template.settle(nil','template.settle(wanted','customBaseURLInput = endpoint.baseURL','selectedType = endpoint.providerType','appendV1SuffixInput = endpoint.appendV1','if !labelEdited','apiKeyInput = ""','template.keyApplyURL(for: endpoint)']),
 (ui,['templateSections','voiceProviderSection','templateEndpointSection','editableLabel','if !templateNeedsNoKey','selectedType?.isDomesticSubscription','showImportFile = true','chatAPIFormatMode: usesChatFormat','responsesCompatibilityMode: usesChatFormat','appendV1Suffix: appendV1SuffixInput','activeTemplateId = nil','templateSelection = nil','store.addInstance(instance)']),
 (read('Providers/ProviderConfigStore.swift'),['instance.appendV1Suffix','appendV1Suffix: appendV1','VoiceProviderTemplate.mockEntries']),
 (read('Agent/Chat/AIChatViewModel+ProviderFactory.swift'),['instance.appendV1Suffix','customBaseURL: customBase','basePath: customBase']),
 (read('Providers/OpenAI/OpenAIProvider.swift'),['ProviderEndpointTraits.isDashScope(baseURL: customBaseURL)']),
 (read('Providers/Thinking/ThinkingRuleResolver.swift'),['ProviderEndpointTraits.isDashScope(baseURL: base)']),
 (read('Providers/Voice/VoiceProviderFactory.swift'),['BailianEndpoint.matches(normalizedBase)']),
 (read('Views/Chat/ChatSearchView.swift'),['UserAskNotSentStore.shared.role(block.id) == .none','as? String == "answered"','case .resolvedLive:', 'case .resolvedStored:', 'case .pending, .notAsked, .waiting:', 'if block.isThinkingExpanded','if let value = answers[key]'])]
for source,markers in checks:
    for m in markers: assert m in source,m
print('PASS 27 presets, 47 chat + 9 voice endpoints,',trials,'synthetic selections and',sum(len(m) for _,m in checks),'source markers')
