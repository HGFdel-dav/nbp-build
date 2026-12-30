#!/usr/bin/env python3
"""Offline contracts + labelled Python reference cases; native Swift is separate.
No URLSession, model requests, fake AgentStreamEvents, keys or device access.
"""
import difflib, hashlib, importlib.util, json, os, re, shutil, subprocess, sys, unittest
from pathlib import Path
ROOT = Path(__file__).resolve().parents[1]
IOS = ROOT / 'src/ios'
REPORT = Path(os.environ.get('FORMAT_CODEX_REPORT', str(ROOT.parent / 'reports/format-codex')))
BASE = '93e7c6200f93e4b0685221ea7b0218eff19aab13'
def read(p): return (IOS/p).read_text()
def sha(s): return hashlib.sha256(s.encode()).hexdigest()
API = read('Providers/ProviderChatAPI.swift')
RAW = read('Providers/OpenAI/OpenAIProvider.swift')
AGENT = read('Providers/OpenAI/OpenAIAgentProvider.swift')
INST = read('Providers/ProviderInstance.swift')
MULTI = read('Providers/ProviderMultiKeys.swift')
WRAPPER = read('Providers/AgentProvider.swift')
FALLBACK = read('Agent/Chat/AIChatViewModel+Fallback.swift')
FACTORY = read('Providers/LLMProviderFactory.swift')
ADD = read('Views/Providers/AddProviderView.swift')
DETAIL = read('Views/Providers/ProviderInstanceDetailView.swift')
DB = read('Providers/ProviderConfigDB.swift')
def declaration(text, start):
    i = text.index(start); a = text.index('{', i); depth = 1; b = a+1
    while depth:
        depth += (text[b] == '{') - (text[b] == '}'); b += 1
    return text[i:b]
MATCHER = declaration(API, 'struct ProviderChatEndpointRejection:')
STANDARD = declaration(API, 'enum ProviderResponsesCompatibility:')
NEGOTIATION = AGENT.split('    func streamChatAPINegotiated(', 1)[1].split('    private func streamChatCompletions(', 1)[0]
# Extract machine-code lists from the actual production method, not retype them.
def literals(fragment): return re.findall(r'"([a-z_]+)"', fragment)
DENIED = literals(MATCHER.split('let denied =',1)[1].split('guard !codes',1)[0])
SPEC = MATCHER.split('let specificCodes = fromChat',1)[1].split('let genericCode',1)[0]
SPECCHAT, SPECRESP = [literals(x) for x in SPEC.split(':',1)]
GENERIC = literals(MATCHER.split('let genericCode =',1)[1].split('let supported',1)[0])
NONFORMAT = re.findall(r'"([^"]+)"', MATCHER.split('let nonFormatReasons =',1)[1].split('guard !nonFormatReasons',1)[0])
def reference_target(status, error, chat):
    """Python reference semantics, explicitly NOT execution of Swift."""
    if status not in (400,403,404,405,422): return None
    codes = [str(error.get(k, '')).lower() for k in ('code','type')]
    if set(codes).intersection(DENIED): return None
    text = ' '.join(error.get('message','').lower().split())
    if any(reason in text for reason in NONFORMAT): return None
    current, other = ('/v1/chat/completions','/v1/responses') if chat else ('/v1/responses','/v1/chat/completions')
    cn, on = ('chat completions','responses api') if chat else ('responses api','chat completions')
    op = (other,other[1:],other[3:],on); cp = (current,current[1:],current[3:],cn)
    only = any(prefix+p in text for p in op for prefix in ('only supports ','only supports the ','only supported in the ','only supported on ')) or 'only the '+on+' is supported' in text
    disabled = any(p+s in text for p in cp for s in (' is disabled',' is not supported',' is unsupported',' is not available',' endpoint is disabled',' endpoint is not supported',' endpoint is unsupported')) or any('not in the '+p in text for p in cp)
    directs = any(prefix+p in text for p in op for prefix in ('use ','use the ','please switch to '))
    structured = bool(set(codes).intersection(SPECCHAT if chat else SPECRESP))
    supported = [error.get('supported_endpoint'),error.get('supported_api')]
    structured |= bool(set(codes).intersection(GENERIC)) and any(x in (other,other[3:], 'responses' if chat else 'chat_completions') for x in supported)
    pair = only and disabled
    if pair or structured or (status != 403 and (disabled and (only or directs) or only and (current in text or cn in text))):
        return 'responses' if chat else 'chatCompletions'
    return None
CASES = [
    (400, True, {'code':'chat_completions_not_supported'}, 'responses'),
    (422, False, {'code':'responses_not_supported'}, 'chatCompletions'),
    (403, True, {'code':'responses_api_required'}, 'responses'),
    (405, False, {'code':'unsupported_endpoint','supported_api':'chat_completions'}, 'chatCompletions'),
    (404, True, {'code':'endpoint_not_supported','supported_endpoint':'/v1/responses'}, 'responses'),
    (400, True, {'message':'/v1/chat/completions is not supported. Use /v1/responses.'}, 'responses'),
    (400, False, {'message':'Responses API is unsupported. Use Chat Completions.'}, 'chatCompletions'),
    (403, True, {'message':'Only supports /v1/responses; /v1/chat/completions is disabled.'}, 'responses'),
    (400, False, {'message':'Only supports /v1/chat/completions; /v1/responses is disabled.'}, 'chatCompletions'),
    (400, True, {'message':'This model is only supported in the v1/responses endpoint and not in the v1/chat/completions endpoint.'}, 'responses'),
    (405, False, {'message':'/responses endpoint is not supported. Please use /chat/completions.'}, 'chatCompletions'),
    (400, True, {'message':'Only supports the Responses API; /v1/chat/completions is disabled.'}, 'responses'),
    (403, True, {'code':'permission_denied','message':'Only supports /v1/responses; /v1/chat/completions is disabled'}, None),
    (403, True, {'message':'permission denied; use /v1/responses'}, None),
    (403, True, {'code':'client_not_allowed','message':'Only supports /v1/responses; /v1/chat/completions is disabled'}, None),
    (403, False, {'type':'client_not_allowed'}, None),
    (403, True, {'message':'Access denied'}, None),
    (400, True, {'code':'context_length_exceeded','message':'Only supports /v1/responses; /v1/chat/completions is disabled'}, None),
    (400, False, {'code':'insufficient_quota','message':'/v1/responses is disabled; use /v1/chat/completions'}, None),
    (429, True, {'code':'chat_completions_disabled'}, None),
    (502, False, {'code':'responses_disabled'}, None),
    (401, True, {'code':'responses_api_required'}, None),
    (400, True, {'code':'unsupported_endpoint'}, None),
    (400, True, {'message':'The response is invalid'}, None),
    (400, True, {'type':'invalid_request_error','message':'Context length exceeded; only supports /v1/responses; /v1/chat/completions is disabled'}, None),
    (403, True, {'message':'Access denied; only supports /v1/responses; /v1/chat/completions is disabled'}, None),
]
CASES.extend((403, True, {"code": "responses_api_required", "type": kind,
    "message": "Only supports /v1/responses; /v1/chat/completions is disabled"}, None)
    for kind in ("permission_error", "authorization_error", "insufficient_balance", "billing_error", "quota_exceeded"))

class Contracts(unittest.TestCase):
    def test_01_new_site_default_and_fixed_path(self):
        self.assertIn('chatAPIFormatMode: ProviderChatAPIMode = .automatic', ADD)
        self.assertIn('guard let mode=instance.chatAPIFormatMode else{return provider}', API)
        self.assertIn('if mode != .automatic', API)
        self.assertIn('hint = .responses', API); self.assertIn('hint = .chatCompletions', API)
        self.assertNotIn('URLSession', API)
    def test_02_explicit_endpoint_reference_table(self):
        for status, chat, error, result in CASES:
            with self.subTest(error=error,status=status):
                self.assertEqual(reference_target(status,error,chat),result)
    def test_03_single_pre_event_correction(self):
        self.assertEqual(NEGOTIATION.count('catch let rejection as ProviderChatEndpointRejection'),1)
        self.assertLess(NEGOTIATION.index('catch let rejection'), NEGOTIATION.index('for try await event'))
        for token in ('budget.take()', 'last.role == .user', 'case .toolUse, .toolResult: return true',
                      'worker(using: budget)', 'exposedEvents=true', 'exposedEvents || corrected',
                      'continuation.onTermination={_ in worker.cancel()}', 'Task.checkCancellation()'):
            self.assertIn(token, NEGOTIATION)
    def test_04_complete_text_only_and_tool_round(self):
        for token in ('if completed && content','case .endTurn: completed = !sawTool',
                      'case .maxTokens: completed=false','case .toolCallComplete:',
                      'context.acceptWorkingFormat(format)','workingFormat(scope)',
                      'acceptWorkingFormat(format, scope: scope)'):
            self.assertIn(token, NEGOTIATION+API)
        self.assertNotIn('instance.providerType =', NEGOTIATION)
        self.assertIn('ProviderTurnRun.current?.acceptWorkingChatFormat', API)
    def test_05_profile_missing_unknown_and_db_extras(self):
        for token in ('responsesCompatibilityMode: String? = nil','decodeIfPresent(String.self, forKey: .responsesCompatibilityMode)',
                      'encodeIfPresent(responsesCompatibilityMode','?? .legacy'):
            self.assertIn(token, INST)
        for token in ('object=value','object["responsesCompatibilityMode"]=mode','instance.responsesCompatibilityMode=raw'):
            self.assertIn(token, API)
        self.assertIn('ProviderChatAPIConfiguration.merging',DB); self.assertIn('ProviderChatAPIConfiguration.applying',DB)
        self.assertIn('guard !object.isEmpty else{return nil}', API)
        self.assertIn('legacyMaterial + profile', API)
        self.assertIn('responsesCompatibilityMode.map', API)
    def test_06_legacy_codex_template_exact_base_bytes(self):
        p='src/ios/Providers/OpenAI/OpenAIProvider.swift'
        base=subprocess.check_output(['git','show',BASE+':'+p],cwd=ROOT).decode()
        marker='// MARK: - Codex client mask'
        self.assertEqual(RAW.split(marker,1)[1],base.split(marker,1)[1])
        self.assertIn('codexClientMask && isResponsesAPI && !isCodexOAuth',RAW)
        switch=declaration(RAW, 'private func shouldApplyCodexClientMask(')
        self.assertEqual(switch, 'private func shouldApplyCodexClientMask(isResponsesAPI: Bool, isCodexOAuth: Bool) -> Bool {\n        codexClientMask && isResponsesAPI && !isCodexOAuth\n    }')
        standard_gate=declaration(RAW, 'private func shouldApplyStandardResponses(')
        self.assertIn('!codexClientMask', standard_gate)
        # Keyruo's custom-UA-only legacy path cannot gain standard metadata.
        self.assertIn('responsesCompatibilityMode == ProviderResponsesCompatibility.standard.rawValue',RAW)
        self.assertIn('request.value(forHTTPHeaderField: "User-Agent") == nil',RAW)
        self.assertNotIn('client_metadata',STANDARD)
        self.assertNotIn('sandbox',STANDARD)
        self.assertNotIn('codex_exec',STANDARD)
    def test_07_stable_cache_scopes(self):
        standard_scope=RAW.split('private func standardResponsesScope()',1)[1].split('private func applyStandardResponses',1)[0]
        for token in ('providerInstanceId','customBaseURL','appendV1Suffix','model.id','identity','responsesCompatibilityConfiguration',
                      'extraHeaders','overrideExtraBody','chatExtraBody'):
            self.assertIn(token,standard_scope)
        self.assertIn('ProviderTurnRun.current?.sessionForTrace',RAW)
        self.assertIn('Self.scope([scope, seed])',STANDARD)
        self.assertNotIn('UUID()',STANDARD)
        def scope(fields): return sha(''.join(str(len(x.encode()))+':'+x for x in fields))
        original=['instance','https://example.invalid','model','credential-hash','config-hash','session']
        self.assertEqual(scope(original),scope(original.copy()))
        for i in range(len(original)):
            changed=original.copy();changed[i]+='x';self.assertNotEqual(scope(original),scope(changed))
        self.assertEqual(FACTORY.count('p.responsesCompatibilityMode = instance.responsesCompatibilityMode'),2)
    def test_08_admission_terminal_across_layers(self):
        stream=RAW.split('    func streamRaw(',1)[1].split('// MARK: - Request Building',1)[0]
        self.assertLess(stream.index('ProviderClientAdmissionRejection.matches'),stream.index('ProviderChatEndpointRejection.target'))
        self.assertLess(stream.index('ProviderClientAdmissionRejection.matches'),stream.index('if identityRetry <'))
        self.assertIn('case .clientAdmissionDenied: return false',MULTI)
        self.assertIn('if error is ProviderClientAdmissionRejection { return .clientAdmissionDenied }',MULTI)
        self.assertIn('error is ProviderClientAdmissionRejection',WRAPPER)
        self.assertEqual(FALLBACK.count('if error is ProviderClientAdmissionRejection ||'),2)
        self.assertIn('catch let error as ProviderClientAdmissionRejection { throw error }',NEGOTIATION)
        self.assertIn('ProviderChatAPINoReplayFailure(underlying: error)',NEGOTIATION)
        self.assertIn('case .forbidden, .clientAdmissionDenied: return nil',MULTI)
        self.assertIn('if message.contains("identity rejected") { return .identityRejected }',MULTI)
    def test_09_capacity_block_and_old_tested_fields_unchanged(self):
        p='src/ios/Providers/ProviderChatAPI.swift'
        base=subprocess.check_output(['git','show',BASE+':'+p],cwd=ROOT).decode()
        from test_batch428_projection import project_capacity_declaration
        from test_error_preservation432_ordinary_projection_20261225 import project_unified_recovery438
        capacity_api=project_unified_recovery438(p,API)
        self.assertEqual(project_capacity_declaration(declaration(capacity_api,'struct ProviderContextCapacityRejection:')),declaration(base,'struct ProviderContextCapacityRejection:'))
        self.assertEqual(declaration(API,'final class ProviderChatAPIHistory:'),declaration(base,'final class ProviderChatAPIHistory:'))
        self.assertIn('catch let error as ProviderContextCapacityRejection { throw error }',NEGOTIATION)
    def test_10_final_diagnostic_is_redacted(self):
        diag=STANDARD.split('static func diagnostic',1)[1]
        for token in ('mode=','applied=','ua_source=','scope=','code=','type=','allowed.contains(value.lowercased())'):
            self.assertIn(token,diag)
        for token in ('detail["message"]','allHTTPHeaderFields','Authorization','UserDefaults','FileManager','logger.'):
            self.assertNotIn(token,diag)
        self.assertIn('[ResponsesCompatibilityDiag]',RAW)
        self.assertIn('Minis/\\(version) (iOS)',RAW)
        self.assertIn('CodexClientCompatibility.modeAfterToggle',DETAIL)
        self.assertIn('readback=\\(matched)',DETAIL)
        self.assertNotIn('Picker("Responses 兼容"', DETAIL)

def emit_native(run_native=False):
    REPORT.mkdir(parents=True,exist_ok=True)
    starts=['enum ProviderChatAPIFormat:', 'struct ProviderChatEndpointRejection:',
            'enum ProviderResponsesCompatibility:', 'struct ProviderClientAdmissionRejection:', 'final class ProviderChatAPIBudget:']
    excerpts='import Foundation\nimport CryptoKit\n\n'+'\n\n'.join(declaration(API,s) for s in starts)+'\n'
    harness=[]
    # Additional inputs run against Swift itself, not a hand-written Python translation.
    directive = '本站当前仅开放 OpenAI Responses 协议（/v1/responses），请在客户端切换到 Responses 接口模式（如 Codex CLI / OpenCode）'
    generic = {'type':'invalid_request_error','code':'invalid_request_error'}
    relay_cases = [
        (400,True,dict(generic,message=directive),'responses'),
        (400,False,dict(generic,message=directive),None),
        (400,False,dict(generic,message='该渠道仅支持 Chat Completions 接口（/v1/chat/completions）'),'chatCompletions'),
        (404,True,{'message':'Only supports /v1/responses.'},'responses'),
        (422,False,{'message':'Please switch to /v1/chat/completions'},'chatCompletions'),
        (400,True,dict(generic,message='当前会话已达 100 轮上限，请新开会话继续（前面已完成对话不受影响）'),None),
        (400,True,dict(generic,message='本站只收文本，请去掉图片、音频、文件等非文本内容'),None),
        (400,True,dict(generic,message='Only supports /v1/responses and /v1/chat/completions'),None),
        (400,True,dict(generic,message='不支持v1'),None),
        (400,True,dict(generic,message=directive,param='tools'),None),
        (400,True,dict(generic,message=directive,supported_api='chat_completions'),None),
        (400,True,dict(generic,message='log: Only supports /v1/responses'),None),
        (400,True,dict(generic,message='仅支持 /v1/responses/batch'),None),
        (400,True,{'code':'unsupported_parameter','message':directive},None),
        (400,True,{'type':'permission_error','message':directive},None),
    ] + [(s,True,dict(generic,message=directive),None) for s in [200,401,403,408,409,429,503]]
    for status, chat, error, expected in CASES + relay_cases:
        body=json.dumps(json.dumps({'error':error}))
        want='nil' if expected is None else json.dumps(expected)
        harness.append(f'precondition(ProviderChatEndpointRejection.target(status: {status}, body: {body}, fromChat: {str(chat).lower()})?.rawValue == {want})')
    harness += [
        'let budget = ProviderChatAPIBudget()',
        'precondition(budget.take()); precondition(!budget.take())',
        'budget.acceptWorkingFormat(.responses, scope: "request-scope")',
        'precondition(budget.workingFormat("request-scope") == .responses)',
        'precondition(budget.workingFormat("other-scope") == nil)',
        'let a = ProviderResponsesCompatibility.scope(["station", "model", "credential", "config"])',
        'precondition(a == ProviderResponsesCompatibility.scope(["station", "model", "credential", "config"]))',
        'precondition(a != ProviderResponsesCompatibility.scope(["other", "model", "credential", "config"]))',
        'let one = ProviderResponsesCompatibility.apply(to: ["model": "example", "tools": []], scope: a, session: "session-one")',
        'let two = ProviderResponsesCompatibility.apply(to: ["model": "example", "tools": []], scope: a, session: "session-two")',
        'precondition((one["prompt_cache_key"] as? String) != (two["prompt_cache_key"] as? String))',
        'precondition(ProviderResponsesCompatibility.safeTag("secret-sensitive-value") == "other")',
        'precondition(ProviderClientAdmissionRejection.matches(status: 403, body: "{\\"error\\":{\\"code\\":\\"client_not_allowed\\"}}"))',
        'precondition(!ProviderClientAdmissionRejection.matches(status: 400, body: "{\\"error\\":{\\"code\\":\\"client_not_allowed\\"}}"))',
        'print("NATIVE_PURE_PRODUCTION_METHODS_PASS")']
    f=REPORT/'ProductionPureMethods.swift';f.write_text(excerpts+'\n'.join(harness)+'\n')
    event=declaration(WRAPPER,'enum AgentStreamEvent:')
    (REPORT/'ProductionAgentEvent.swift').write_text('// Exact production declaration; not a simulated stream.\n'+event+'\n')
    manifest={'file':f.name,'sha256':sha(f.read_text()),'declarations':{s:sha(declaration(API,s)) for s in starts},
              'event_declaration_sha256':sha(event)}
    (REPORT/'PRODUCTION-EXCERPTS.json').write_text(json.dumps(manifest,indent=2)+'\n')
    if not run_native: return 'NOTRUN_OFFLINE_MODE (exact excerpts prepared)'
    if not shutil.which('swiftc'): return 'NOTRUN (swiftc absent)'
    for version in ('5', '6'):
        executable = REPORT / ('pure-native-' + version)
        compile=subprocess.run(['swiftc','-swift-version',version,str(f),'-o',str(executable)],capture_output=True,text=True,timeout=180)
        log = REPORT / ('NATIVE-SWIFT' + version + '.log')
        log.write_text(compile.stdout+compile.stderr)
        if compile.returncode: return 'FAIL (native compile Swift'+version+'; see '+log.name+')'
        run=subprocess.run([str(executable)],capture_output=True,text=True,timeout=120)
        log.write_text(compile.stdout+compile.stderr+run.stdout+run.stderr)
        if run.returncode: return 'FAIL (native run Swift'+version+'; see '+log.name+')'
    return 'PASS_SWIFT5_SWIFT6_PURE_METHODS_ONLY'

def freeze_projection():
    # Candidate-only exact reverse hunks. Existing baseline/projections NEVER change.
    rows=[]
    for p in ['src/ios/Providers/OpenAI/OpenAIProvider.swift','src/ios/Providers/OpenAI/OpenAIAgentProvider.swift']:
        old=subprocess.check_output(['git','show',BASE+':'+p],cwd=ROOT).decode()
        new=(ROOT/p).read_text(); a=old.splitlines(True);b=new.splitlines(True);hunks=[]
        for g in difflib.SequenceMatcher(None,a,b,autojunk=False).get_grouped_opcodes(3):
            before=''.join(a[g[0][1]:g[-1][2]]);after=''.join(b[g[0][3]:g[-1][4]])
            if before != after:
                if new.count(after)!=1: raise AssertionError('Nonunique candidate reverse hunk '+p)
                hunks.append([after,before])
        projected=new
        for after,before in hunks: projected=projected.replace(after,before,1)
        assert projected==old
        rows.append({'path':p,'base_sha256':sha(old),'candidate_sha256':sha(new),'hunks':hunks})
    data=json.dumps({'base':BASE,'kind':'CANDIDATE_EXACT_REVERSE_HUNKS_ONLY','files':rows},indent=2)+'\n'
    (REPORT/'CANDIDATE-LEGACY-PROJECTION.json').write_text(data)
    (REPORT/'CANDIDATE-LEGACY-PROJECTION.sha256').write_text(sha(data)+'\n')

def legacy_projected():
    file=ROOT/'scripts/fixtures/format_codex428.projection.json';data=file.read_text()
    assert sha(data)=='e0ec89593f0710ae285a2274aa4838e763703026398558b1fa0b6320ff2b1276', 'changed frozen C projection'
    # Keep the independently sealed C-only fixture as immutable provenance;
    # actual providers now also carry approved capacity/notice changes.
    from test_batch428_projection import legacy_sources, fixture as merged_fixture
    assert merged_fixture()['preserved_C_only_fixture_sha256']==sha(data)
    restored=legacy_sources()
    sys.path.insert(0,str(ROOT/'scripts'))
    spec=importlib.util.spec_from_file_location('legacy_diag',ROOT/'scripts/test_request_failure_diagnostic.py')
    module=importlib.util.module_from_spec(spec);spec.loader.exec_module(module)
    module.S=restored['src/ios/Providers/OpenAI/OpenAIProvider.swift']
    module.AGENT_SOURCE=restored['src/ios/Providers/OpenAI/OpenAIAgentProvider.swift']
    result=unittest.TextTestRunner(verbosity=2).run(unittest.defaultTestLoader.loadTestsFromTestCase(module.Contracts))
    return result.wasSuccessful()

if __name__=='__main__':
    if '--freeze-candidate' in sys.argv:
        raise SystemExit('Refusing dynamic projection generation during validation; use the reviewed fixed fixture')
    require_native = '--require-native' in sys.argv
    if require_native and '--offline' in sys.argv:
        raise SystemExit('Choose offline OR required native, not both')
    native=emit_native(run_native=require_native); print('NATIVE:',native)
    suite=unittest.defaultTestLoader.loadTestsFromTestCase(Contracts)
    result=unittest.TextTestRunner(verbosity=2).run(suite)
    legacy=legacy_projected() if '--legacy-projected' in sys.argv or require_native else None
    code=1 if not result.wasSuccessful() or legacy is False or native.startswith('FAIL') else 0
    if code==0 and require_native and not native.startswith('PASS'): code=2
    checks={'portable_source_contracts':result.wasSuccessful(),'portable_reference_cases':len(CASES),
            'native':native,'native_required':require_native,'legacy_exact_candidate_projection':legacy,
            'real_model_requests':'NOTRUN / prohibited','device':'NOTRUN / prohibited','exit_code':code}
    (REPORT/'NEW-TEST-CHECKS.json').write_text(json.dumps(checks,indent=2)+'\n')
    if '--result' in sys.argv:
        destination=Path(sys.argv[sys.argv.index('--result')+1]);destination.parent.mkdir(parents=True,exist_ok=True)
        destination.write_text(json.dumps(checks,indent=2)+'\n')
    raise SystemExit(code)
