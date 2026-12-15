#!/usr/bin/env python3
"""Offline byte/semantic checks + EXACT production Swift policy/gate extraction.
No input commands are executed. Python checks are NOT Swift/iOS runtime proof.
--require-native without Apple Swift returns nonzero NOTRUN, never PASS.
"""
from pathlib import Path
import argparse, base64, hashlib, json, platform, re, shutil, subprocess, sys, tempfile
ROOT=Path(__file__).resolve().parents[1]
S=(ROOT/'src/ios/MiniSightSignal.swift').read_text()
P=(ROOT/'src/ios/Views/Settings/PluginDevView.swift').read_text()
A=(ROOT/'src/ios/Views/Chat/MCPApprovalDialog.swift').read_text()
T=(ROOT/'src/ios/Agent/Chat/AIChatViewModel+ConcurrentTools.swift').read_text()
F=ROOT/'scripts/fixtures/approval428'
DATA=json.loads((F/'cases.json').read_text())
CASES=DATA['cases']
for c in CASES:
    if 'command_repeat' in c:
        c['command']=c['command_repeat']['text']*c['command_repeat']['count']

def strings(text): return re.findall(r'"([^"\n]*)"',text)
def source_set(name):
    body=S.split(name,1)[1].split('[',1)[1].split(']',1)[0]
    return set(strings(body))
KNOWN=source_set('private static let knownHostTools')
DANGER=source_set('let dangerous: Set<String>')
HELPERS=set(strings(S.split('return ["cat",',1)[1].split('].contains(name)',1)[0]))|{'cat'}
IDENTIFIERS=source_set('let identifiers: Set<String>')
CALLS=source_set('let calls: Set<String>')
WRITABLE=source_set('let writableNames: Set<String>')
OPAQUE_KEYS=source_set('private static let opaqueEnvironmentKeys')
OPAQUE_PREFIXES=source_set('private static let opaqueEnvironmentPrefixes')
def safe_assignment(word):
    key=word.split('=',1)[0]
    return key not in OPAQUE_KEYS and not key.startswith(tuple(OPAQUE_PREFIXES))
SEP={10,13,59,124,38,40,41}
NATIVE={'mcp-root','mcp-appinst','mcp-ldid','mcp-logreader'}
ASSIGN=re.compile(r'^[A-Za-z_][A-Za-z0-9_]*=')

def statements(command):
    b=command.encode(); out=[]; words=[]; word=bytearray(); quote=None; started=False; i=0
    def finish_word():
        nonlocal word,started
        if started: words.append(word.decode(errors='replace'));word=bytearray();started=False
    def finish_statement():
        nonlocal words
        finish_word()
        if words: out.append(words);words=[]
    while i<len(b):
        c=b[i]
        if c==92 and quote!=39 and i+1<len(b):
            n=b[i+1]
            if quote==34 and n not in {36,96,34,92,10}:word.append(c);started=True
            else:
                i+=1
                if n!=10:word.append(n);started=True
        elif quote is not None:
            if c==quote:quote=None
            else:word.append(c)
        elif c in (39,34):quote=c;started=True
        elif c==35 and not started:
            while i<len(b) and b[i]!=10:i+=1
            finish_statement()
        elif c==60 and i+1<len(b) and b[i+1]==60:
            finish_statement();return out
        elif c in SEP:finish_statement()
        elif c in (32,9):finish_word()
        else:word.append(c);started=True
        i+=1
    if quote is not None:return []
    finish_statement();return out

def syntax(command):
    b=command.encode()
    if len(b)>65536 or 0 in b:return False
    quote=None;started=False;has_statement=False;pending=False;target=False;i=0
    while i<len(b):
        c=b[i]
        if quote==39:
            if c==39:quote=None
        elif c==92:
            if i+1>=len(b) or b[i+1]==13:return False
            if b[i+1]!=10:started=True;has_statement=True;pending=False;target=False
            i+=1
        elif quote==34:
            if c==34:quote=None
            elif c in (36,96):return False
        elif c in (39,34):quote=c;started=True;has_statement=True;pending=False;target=False
        elif c==35 and not started:
            while i<len(b) and b[i]!=10:i+=1
            if not pending:has_statement=False
            started=False
        elif c in (36,96,40,41,123,125,42,63,91,93,13):return False
        elif c in (60,62):
            if target:return False
            if i+1<len(b):
                if (c==60 and b[i+1]==60) or b[i+1]==38:return False
                if c==62 and b[i+1]==62:i+=1
            target=True;started=False
        elif c in SEP:
            if target:return False
            if c==10:
                if not pending:has_statement=False
            else:
                if not has_statement:return False
                paired=i+1<len(b) and b[i+1]==c and c in (38,124)
                if paired:i+=1
                pending=c==124 or paired;has_statement=False
            started=False
        elif c in (32,9):started=False
        else:started=True;has_statement=True;pending=False;target=False
        i+=1
    return quote is None and not pending and not target

def invocations(command,depth=0):
    if depth>=6:return []
    out=[]
    for st in statements(command):
        w=list(st)
        while w:
            n=w[0].rsplit('/',1)[-1]
            if ASSIGN.match(w[0]) or n in {'env','command','exec','nohup','if','then','do','else','!'}:w.pop(0);continue
            if n=='timeout' and len(w)>2:
                w.pop(0)
                if w and w[0]=='--':w.pop(0)
                if w and not w[0].startswith('-'):w.pop(0);continue
            break
        if not w:continue
        n=w[0].rsplit('/',1)[-1]
        if n in {'sh','bash','ash','dash','zsh'}:
            for i in range(1,len(w)):
                if w[i].startswith('-') and not w[i].startswith('--') and 'c' in w[i]:
                    if i+1<len(w):out+=invocations(w[i+1],depth+1)
                    break
        elif n in NATIVE:
            if '--help' not in w[1:] and '--version' not in w[1:]:out.append(n)
        elif n=='minis-mcp-cli' and len(w)>=4 and w[1]=='call' and w[2] and w[3]:out.append(w[3])
        elif n=='mcp' and len(w)>=3 and w[1]=='call' and w[2]:out.append(w[2])
    return out

def python_handler(code):
    visible=[];quote=None;escaped=False
    for c in code:
        if quote is not None:
            visible.append(' ')
            if escaped:escaped=False
            elif c=='\\':escaped=True
            elif c==quote:quote=None
        elif c in "'\"":
            if visible and visible[-1].isalpha():return False
            quote=c;visible.append(' ')
        else:visible.append(c)
    v=''.join(visible)
    if quote is not None or any(x in v for x in ('__','#','\\',':=')) or not v.isascii():return False
    if re.search(r'[)\]]\s*\(',v) or re.search(r'\bopen\b(?!\s*\()',v):return False
    if any(x not in IDENTIFIERS for x in re.findall(r'[A-Za-z_][A-Za-z0-9_]*',v)):return False
    if any(x[:-1].strip() not in CALLS for x in re.findall(r'[A-Za-z_][A-Za-z0-9_.]*\s*\(',v)):return False
    if any(x not in WRITABLE for x in re.findall(r'\b([A-Za-z_][A-Za-z0-9_.]*)\s*=(?!=)',v)):return False
    reader=re.compile(r'''\bopen\s*\(\s*(?:"[^"\\\n]*"|'[^'\\\n]*')\s*(?:,\s*(?:"r"|'r'|"rb"|'rb')\s*)?\)''')
    return all(reader.match(code,m.start()) for m in re.finditer(r'\bopen\s*\(',v))

def trusted_path(first):
    n=first.rsplit('/',1)[-1]
    return n if first in {n,'/usr/bin/'+n,'/bin/'+n,'/usr/local/bin/'+n} else None

def supported_statement(st):
    w=list(st)
    while w:
        if ASSIGN.match(w[0]):
            if not safe_assignment(w[0]):return False
            w.pop(0)
        elif w[0] in {'env','command','exec','nohup'}:w.pop(0)
        elif w[0]=='timeout' and len(w)>2 and re.fullmatch(r'[0-9]+(?:\.[0-9]+)?[smhd]?',w[1]):w=w[2:]
        else:break
    if not w:return False
    if w[0] in {'minis-mcp-cli','/usr/local/bin/minis-mcp-cli'}:return len(w)>=4 and w[1]=='call' and bool(w[2]) and w[3]=='run_command'
    if w[0]=='mcp':return len(w)>=3 and w[1]=='call' and w[2]=='run_command'
    n=trusted_path(w[0])
    if n=='python3':return len(w)==3 and w[1]=='-c' and python_handler(w[2])
    if n=='rg' and any(x=='--pre' or x.startswith('--pre=') for x in w[1:]):return False
    if n=='sort' and any(x=='--compress-program' or x.startswith('--compress-program=') for x in w[1:]):return False
    return n in HELPERS

def known_statement(st):
    w=list(st)
    while w and ASSIGN.match(w[0]):
        if not safe_assignment(w[0]):return False
        w.pop(0)
    if not w:return True
    if len(w)>=3 and w[:2]==['command','-v']:return True
    n=trusted_path(w[0])
    if n=='minis-mcp-cli':
        if len(w)<2:return False
        if w[1] in {'tools','list','info','ping','--help','--version'}:return True
        return len(w)>=4 and w[1]=='call' and '$' not in w[2] and w[3] in KNOWN
    if n=='mcp':return len(w)>=3 and w[1]=='call' and w[2] in KNOWN
    if n=='mcp-logreader':return True
    if n=='python3':return len(w)==3 and w[1]=='-c' and python_handler(w[2])
    if n in {'ls','date'}:return True
    return supported_statement(st)

def analyze(command):
    if len(command.encode())>65536 or '\x00' in command:return False,True,False,[]
    st=statements(command);calls=invocations(command)
    scan=re.sub(r'\$[A-Za-z_][A-Za-z0-9_]*','VARIABLE',command)
    complete=syntax(scan) and bool(st) and all(known_statement(x) for x in st)
    required=not complete or any(x in DANGER for x in calls)
    only=complete and syntax(command) and bool(st) and all(supported_statement(x) for x in st) and 'run_command' in calls and all(x=='run_command' for x in calls)
    return complete,required,only,calls

def standalone(command):
    b=command.encode()
    if len(b)>65536 or 0 in b:return False
    quote=None;i=0
    while i<len(b):
        c=b[i]
        if quote==39:
            if c==39:quote=None
        elif c==92:
            if i+1>=len(b) or b[i+1] in (10,13):return False
            i+=1
        elif quote==34:
            if c==34:quote=None
            elif c in (36,96):return False
        elif c in (39,34):quote=c
        elif c in {10,13,59,124,38,40,41,60,62,96,36,35}:return False
        i+=1
    st=statements(command)
    return quote is None and len(st)==1 and supported_statement(st[0]) and st[0][0] in {'minis-mcp-cli','/usr/local/bin/minis-mcp-cli','mcp'}

def legacy_reader(raw):
    if not standalone(raw) or 'run_command' not in raw or any(x in raw for x in ('write_file','uninstall_app')):return False
    m=re.search(r'"command"\s*:\s*"((?:\\.|[^"\\])*)"',raw)
    if not m:return False
    try:inner=json.loads('"'+m[1]+'"')
    except ValueError:return False
    if not syntax(inner) or not inner or '`' in inner:return False
    if re.search(r'(?<![0-9&])>>?(?!\s*/dev/null)(?!&1)',inner):return False
    if '\r' in inner:return False
    scan=[];quote=None;i=0;b=inner.encode()
    while i<len(b):
        c=b[i]
        if quote is not None:
            scan.append(c)
            if c==quote:quote=None
        elif c in (39,34):quote=c;scan.append(c)
        elif c==38 and i+1<len(b) and b[i+1]==38:scan.append(10);i+=1
        elif c==124:
            scan.append(10)
            if i+1<len(b) and b[i+1]==124:i+=1
        elif c in (59,10):scan.append(10)
        else:scan.append(c)
        i+=1
    readers=set(strings(P.split('let readers: Set<String>',1)[1].split('[',1)[1].split(']\n',1)[0]))
    for line in bytes(scan).decode().splitlines():
        w=line.split()
        while w and w[0] in {'do','done','then','fi','else','{','}'}:w.pop(0)
        if not w:continue
        if w[0]=='for':return False
        name=w[0].rsplit('/',1)[-1];args=w[1:]
        for wrapper in ('timeout','env'):
            if name==wrapper:name=args[0].rsplit('/',1)[-1] if args else '';args=args[1:]
        if name=='git':
            if not args or args[0] not in {'status','diff','log','show','rev-parse','branch','ls-files','describe'}:return False
        elif name=='defaults':
            if not args or args[0]!='read':return False
        elif name=='sed':
            if '-i' in args:return False
        elif name=='find':
            if '-delete' in args or '-exec' in args:return False
        elif name.startswith(('$','{')) or '=' in name:return False
        elif name not in readers:return False
    return True

def method(source,signature):
    begin=source.index('    '+signature)
    end=source.index('\n    }',begin)+len('\n    }')
    return source[begin:end]

def contracts(s=S,p=P,a=A,t=T):
    danger=method(p,'static func isDangerous(')
    shell=t.split('case "shell_execute":',1)[1].split('case "file_read":',1)[0]
    gate=method(a,'func mcpApprovalGateAllows(')
    confirm=method(a,'static func confirm(')
    return {
        'complete-result-reaches-dangerous':'MiniSightSignal.requiresHostApproval(command)' in danger and '.contains(' not in danger,
        'incomplete-is-not-safe':'return !isComplete || invocations.contains' in s,
        'host-analysis-validates-every-head':'statements.allSatisfy { isKnownHostStatement($0) }' in s,
        'opt-in-also-needs-complete-result':'guard hostCommandAnalysis(command).isComplete else { return false }' in s,
        'common-tool-entry-uses-policy':'let needsHostApproval = HostAccessPermission.needsApproval(for: command)' in shell,
        'both-dialog-entries-use-policy':all('guard HostAccessPermission.needsApproval(for: command) else { return true }' in x for x in (gate,confirm)),
        'both-dialog-entries-preserve-denial':all('return approved && !Task.isCancelled' in x for x in (gate,confirm)),
        'both-dialog-entries-reread':all('permitsExecutionAfterApproval(for: command, individuallyApproved: approved)' in x for x in (gate,confirm)),
        'executor-rereads-after-waits':shell.index('guard HostAccessPermission.permitsExecutionAfterApproval(')>shell.index('// Delay execution.') and shell.index('guard HostAccessPermission.permitsExecutionAfterApproval(')<shell.index('result = try await executeCommand(command'),
        'auto-opt-in-is-not-individual-consent':'var individuallyApprovedHostCommand = false' in shell and shell.index('individuallyApprovedHostCommand = true')>shell.index('if !approved {'),
        'first-warning-ack-enforced':'isEnabled && isCommandExecutionAlwaysAllowed && hasAcknowledgedCommandExecutionWarning' in p,
        'python-calls-not-arbitrary':'isLocalPythonResultHandler(words[2])' in s and 'calls.contains(name)' in s,
        'python-aliases-refused':'writableNames.contains(String(visible[r]))' in s and '!visible.contains(":=")' in s,
        'python-open-is-positional-read-only':'readerRE.firstMatch(in: code, options: .anchored, range: tail)' in s,
        'legacy-reader-unknown-refused':'guard MiniSightSignal.isSupportedMCPCommandChain(inner) else { return false }' in p and 'if words[0] == "for" { return false }' in p,
        'second-marker-no-substring':'!MiniSightSignal.hostCommandAnalysis(command).invocations.isEmpty' in a,
        'cancel-before-dialog':all('guard !Task.isCancelled' in x for x in (gate,confirm)),
        'independent-offload-still-present':'OffloadPermissionManager.shared.checkPermission' in shell,
        'chain-and-redirect-complete':'return quote == nil && !pendingChain && !needsRedirectTarget' in s,
        'python-unicode-code-refused':'visible.unicodeScalars.allSatisfy({ $0.value < 128 })' in s,
        'python-indirect-call-refused':'visible.range(of: #"[)\\]]\\s*\\("#' in s,
        'opaque-environment-refused':s.count('guard isSafeLocalAssignment(first) else { return false }') == 2,
    }

MUTANTS=[
 ('raw-contains','permission','MiniSightSignal.requiresHostApproval(command)','command.contains("run_command")','complete-result-reaches-dangerous'),
 ('incomplete-bypass','signal','return !isComplete || invocations.contains','return invocations.contains','incomplete-is-not-safe'),
 ('unused-parser','tools','let needsHostApproval = HostAccessPermission.needsApproval(for: command)','let needsHostApproval = false','common-tool-entry-uses-policy'),
 ('second-layer-bypass','approval','guard HostAccessPermission.needsApproval(for: command) else { return true }','guard false else { return true }','both-dialog-entries-use-policy'),
 ('deny-to-allow','approval','return approved && !Task.isCancelled','return !Task.isCancelled','both-dialog-entries-preserve-denial'),
 ('revocation-bypass','tools','guard HostAccessPermission.permitsExecutionAfterApproval(','guard fixtureUnsafeAlwaysAllow(','executor-rereads-after-waits'),
 ('unack-opt-in','permission',' && hasAcknowledgedCommandExecutionWarning','', 'first-warning-ack-enforced'),
 ('opaque-python','signal','calls.contains(name)','true','python-calls-not-arbitrary'),
 ('open-data-masks-write','signal','readerRE.firstMatch(in: code, options: .anchored, range: tail)','readerRE.firstMatch(in: code, range: codeRange)','python-open-is-positional-read-only'),
 ('partial-chain','signal','return quote == nil && !pendingChain && !needsRedirectTarget','return quote == nil','chain-and-redirect-complete'),
 ('unicode-executor','signal','visible.unicodeScalars.allSatisfy({ $0.value < 128 })','true','python-unicode-code-refused'),
 ('opaque-environment','signal','guard isSafeLocalAssignment(first) else { return false }','if false { return false }','opaque-environment-refused'),
]

def swift_string(text):
    return 'b64("'+base64.b64encode(text.encode()).decode()+'")'

def native_source():
    policy=S[S.index('    struct HostCommandAnalysis {'):S.index('    @discardableResult\n    func begin(')]
    permission=P[P.index('enum HostAccessPermission {'):P.index('\nenum PluginProjectStatus:')]
    permission=permission.replace('UserDefaults.standard','fixtureDefaults')
    gate=method(A,'func mcpApprovalGateAllows(')
    confirm=method(A,'static func confirm(')
    marker=method(A,'static func isMCPCommand(')
    code=['import Foundation',
          '// EXACT production policy + gate bodies; ONLY storage/prompt/summary dependencies injected.',
          '// This is a native policy fixture, NOT a UIKit/device execution simulation.',
          'enum MiniSightSignal {\n'+policy+'\n}',
          'let suite = "Approval428Fixture." + UUID().uuidString',
          'let fixtureDefaults = UserDefaults(suiteName: suite)!',permission,
          '@MainActor final class AIChatViewModel {',
          '    var userDidCancel = false',
          '    static func describeMCPCommand(_ command: String) -> String { command }',marker,gate,'}',
          '@MainActor final class MCPApprovalDialog {',
          '    static var promptCount = 0',
          '    static var nextApproval = false',
          '    static var fixtureMutation: (() -> Void)?',
          '    static func present(usage: String) async -> Bool {',
          '        promptCount += 1; fixtureMutation?(); return nextApproval',
          '    }',confirm,'}',
          'func b64(_ s: String) -> String { String(data: Data(base64Encoded: s)!, encoding: .utf8)! }',
          '@main struct Approval428Fixture {',
          ' @MainActor static func main() async {',
          '  defer { fixtureDefaults.removePersistentDomain(forName: suite) }',
          '  var assertions = 0',
          '  func check(_ value: Bool, _ expected: Bool, _ id: String) { precondition(value == expected, id); assertions += 1 }',
          '  func checkCalls(_ value: [String], _ expected: [String], _ id: String) { precondition(value == expected, id); assertions += 1 }',
          '  let vm = AIChatViewModel()']
    def check(expr,expected,label):code.append('  check('+expr+', '+str(expected).lower()+', '+swift_string(label)+')')
    # Avoid asking swiftc to lower 568 copies of the same async calls in one
    # state machine. Keep expected results as independent data from cases.json.
    phases=[(False,True,True),(True,False,True),(True,True,False),(True,True,True)]
    rows=[]
    for c in CASES:
        needs=c['requiresHostApproval'] and not c['legacyReader']
        expected=[]
        for master,opt,ack in phases:
            skip=master and opt and ack and c['runCommandOnly']
            expected.append(dict(allowed=not needs or skip,prompts=int(needs and master and not skip)))
        repeat=c.get('command_repeat')
        if repeat: assert c['command']=='x'*65537
        rows.append(dict(id=c['id'],command=None if repeat else c['command'],complete=c['complete'],
                         required=c['requiresHostApproval'],only=c['runCommandOnly'],reader=c['legacyReader'],
                         needs=needs,invocations=c['invocations'],expected=expected))
    assert len(rows)==len({x['id'] for x in rows})==71
    assert sum(x['invocations'] is not None for x in rows)==66
    payload=base64.b64encode(json.dumps(dict(rows=rows,phases=phases),separators=(',',':')).encode()).decode()
    code += ['''  struct Expected: Decodable { let allowed: Bool; let prompts: Int }
  struct Row: Decodable {
    let id: String
    let command: String?
    let complete, required, only, reader, needs: Bool
    let invocations: [String]?
    let expected: [Expected]
    var input: String { command ?? String(repeating: "x", count: 65537) }
  }
  struct Matrix: Decodable { let rows: [Row]; let phases: [[Bool]] }
  let encoded = "'''+payload+'''"
  let table = try! JSONDecoder().decode(Matrix.self, from: Data(base64Encoded: encoded)!)
  precondition(table.rows.count == 71 && table.phases.count == 4)
  precondition(Set(table.rows.map { $0.id }).count == 71)
  for row in table.rows {
    let command = row.input
    check(MiniSightSignal.hostCommandAnalysis(command).isComplete, row.complete, row.id + " complete")
    check(MiniSightSignal.requiresHostApproval(command), row.required, row.id + " required")
    check(MiniSightSignal.isMCPRunCommandOnly(command), row.only, row.id + " only")
    check(HostAccessPermission.isDangerous(command), row.required, row.id + " dangerous")
    check(HostAccessPermission.isReadOnlyShell(command), row.reader, row.id + " read-only")
    check(HostAccessPermission.needsApproval(for: command), row.needs, row.id + " needs")
    if let calls = row.invocations {
      checkCalls(MiniSightSignal.hostCommandAnalysis(command).invocations, calls, row.id + " invocations")
    }
  }
  precondition(assertions == 492)
  for (phase, flags) in table.phases.enumerated() {
    precondition(flags.count == 3)
    fixtureDefaults.set(flags[0], forKey: HostAccessPermission.key)
    fixtureDefaults.set(flags[1], forKey: HostAccessPermission.commandExecutionAlwaysAllowKey)
    fixtureDefaults.set(flags[2], forKey: HostAccessPermission.commandExecutionWarningAcknowledgedKey)
    for row in table.rows {
      precondition(row.expected.count == 4)
      let command = row.input
      let expected = row.expected[phase]
      let label = String(phase) + " " + row.id
      MCPApprovalDialog.promptCount = 0
      let directResult = await MCPApprovalDialog.confirm(command)
      check(directResult, expected.allowed, label + " confirm")
      check(MCPApprovalDialog.promptCount == expected.prompts, true, label + " confirm count")
      MCPApprovalDialog.promptCount = 0
      let vmResult = await vm.mcpApprovalGateAllows(command)
      check(vmResult, expected.allowed, label + " gate")
      check(MCPApprovalDialog.promptCount == expected.prompts, true, label + " gate count")
    }
    precondition(assertions == 492 + (phase + 1) * 284)
  }''']
    code += ['  let direct = '+swift_string("mcp call run_command '{\"command\":\"sh -c true\"}'"),
             '  let opaque = '+swift_string('/tmp/opaque.sh'),
             '  HostAccessPermission.setEnabled(false)',
             '  fixtureDefaults.set(false, forKey: HostAccessPermission.commandExecutionWarningAcknowledgedKey)',
             '  HostAccessPermission.confirmCommandExecutionAlwaysAllowed()']
    check('HostAccessPermission.hasAcknowledgedCommandExecutionWarning',False,'master OFF cannot ack')
    code += ['  HostAccessPermission.setEnabled(true)','  HostAccessPermission.setCommandExecutionAlwaysAllowed(true)']
    check('HostAccessPermission.shouldSkipCommandExecutionConfirmation(for: direct)',False,'stale preference cannot replace first ack')
    code.append('  HostAccessPermission.confirmCommandExecutionAlwaysAllowed()')
    check('HostAccessPermission.shouldSkipCommandExecutionConfirmation(for: direct)',True,'first explicit ack')
    code.append('  HostAccessPermission.setCommandExecutionAlwaysAllowed(false)')
    check('HostAccessPermission.permitsExecutionAfterApproval(for: direct, individuallyApproved: false)',False,'revoked after auto-approval snapshot')
    check('HostAccessPermission.permitsExecutionAfterApproval(for: opaque, individuallyApproved: true)',True,'individual approval of opaque script retains meaning')
    code.append('  HostAccessPermission.setEnabled(false)')
    check('HostAccessPermission.permitsExecutionAfterApproval(for: opaque, individuallyApproved: true)',False,'master OFF revokes individual approval')
    code.append('  HostAccessPermission.setEnabled(true)')
    check('HostAccessPermission.shouldSkipCommandExecutionConfirmation(for: direct)',False,'master reenable does not restore opt-in')
    # Explicit refusal wins even if opt-in becomes ON during the prompt.
    code += ['  MCPApprovalDialog.nextApproval = false',
             '  MCPApprovalDialog.fixtureMutation = { HostAccessPermission.setCommandExecutionAlwaysAllowed(true) }']
    check('await MCPApprovalDialog.confirm(direct)',False,'explicit refusal cannot turn into auto approval')
    code.append('  HostAccessPermission.setCommandExecutionAlwaysAllowed(false)')
    check('await vm.mcpApprovalGateAllows(direct)',False,'second-entry refusal cannot turn into auto approval')
    code += ['  HostAccessPermission.setCommandExecutionAlwaysAllowed(false)',
             '  MCPApprovalDialog.nextApproval = true',
             '  MCPApprovalDialog.fixtureMutation = { HostAccessPermission.setEnabled(false) }']
    check('await MCPApprovalDialog.confirm(direct)',False,'master revoked while prompt awaited')
    code.append('  HostAccessPermission.setEnabled(true)')
    check('await vm.mcpApprovalGateAllows(direct)',False,'second entry master revoked while prompt awaited')
    code += ['  HostAccessPermission.setEnabled(true)',
             '  MCPApprovalDialog.fixtureMutation = { vm.userDidCancel = true }']
    check('await vm.mcpApprovalGateAllows(direct)',False,'user cancel during prompt')
    code += ['  MCPApprovalDialog.fixtureMutation = nil','  vm.userDidCancel = false',
             '  let cancelled = Task { @MainActor in',
             '    withUnsafeCurrentTask { $0?.cancel() }',
             '    return await MCPApprovalDialog.confirm(direct)', '  }']
    check('await cancelled.value',False,'task cancelled before confirm')
    code += ['  let cancelledSecond = Task { @MainActor in',
             '    withUnsafeCurrentTask { $0?.cancel() }',
             '    return await vm.mcpApprovalGateAllows(direct)', '  }']
    check('await cancelledSecond.value',False,'task cancelled before second gate')
    code.append('  precondition(assertions == 1642, "incomplete approval matrix")')
    code += ['  print("APPROVAL428_NATIVE_PASS assertions=\\(assertions); POLICY_ONLY; UI_NOTRUN")',' }','}']
    return '\n'.join(code)+'\n'

def route(command,master,opt,ack,cancel=False):
    complete,required,only,_=analyze(command)
    if cancel:return 'CANCEL'
    if not required or legacy_reader(command):return 'ALLOW_NO_HOST_APPROVAL'
    if not master:return 'BLOCK_MASTER_OFF'
    if opt and ack and only:return 'ALLOW_OPT_IN'
    return 'ASK'

def offline():
    results=[];assertions=0
    for c in CASES:
        complete,required,only,calls=analyze(c['command'])
        actual={'complete':complete,'requiresHostApproval':required,'runCommandOnly':only,'legacyReader':legacy_reader(c['command'])}
        if c['invocations'] is not None:actual['invocations']=calls
        failed=[k for k,v in actual.items() if v!=c[k]];assertions+=len(actual)
        results.append({'id':c['id'],'status':'FAIL' if failed else 'PASS','mismatches':{k:{'expected':c[k],'actual':actual[k]} for k in failed}})
        print(('FAIL_OFFLINE ' if failed else 'PASS_OFFLINE ')+c['id']+((' '+json.dumps(results[-1]['mismatches'],ensure_ascii=False)) if failed else ''))
    source=contracts()
    for key,passed in source.items():print(('PASS_SOURCE ' if passed else 'FAIL_SOURCE ')+key)
    mutants={}
    for name,key,old,new,check in MUTANTS:
        inputs={'signal':S,'permission':P,'approval':A,'tools':T}
        assert old in inputs[key],name
        inputs[key]=inputs[key].replace(old,new)
        try:rejected=not contracts(inputs['signal'],inputs['permission'],inputs['approval'],inputs['tools'])[check]
        except ValueError as e:
            # Only deliberate missing-safety-source variants reach this path.
            # Baseline exceptions and all behavioral failures are NOT swallowed.
            rejected='substring not found' in str(e)
        mutants[name]=rejected
        print(('PASS_MUTANT_REJECTED ' if rejected else 'FAIL_MUTANT_ACCEPTED ')+name)
    states=[]
    for c in CASES:
        for master,opt,ack in [(False,True,True),(True,False,True),(True,True,False),(True,True,True)]:
            for role in ('main','helper'):
                for cancel in (False,True):
                    need=c['requiresHostApproval'] and not c['legacyReader']
                    expected=('CANCEL' if cancel else 'ALLOW_NO_HOST_APPROVAL' if not need else 'BLOCK_MASTER_OFF' if not master else 'ALLOW_OPT_IN' if opt and ack and c['runCommandOnly'] else 'ASK')
                    actual=route(c['command'],master,opt,ack,cancel)
                    states.append(actual==expected)
                    if actual!=expected:print('FAIL_OFFLINE_STATE',c['id'],role,master,opt,ack,cancel,expected,actual)
    scene=CASES[0]['command'];sha=hashlib.sha256(scene.encode()).hexdigest()
    provenance=sha==DATA['provenance']['command_sha256'] and scene in (F/'scene-051343.txt').read_text()
    false_positive='minis-mcp-cli' in scene and 'run_command' in scene and not analyze(scene)[1]
    print('OFFLINE_STATES',sum(states),'/',len(states),'(not Swift/UI execution)')
    return {'scope':'OFFLINE_PYTHON_SEMANTICS_AND_SOURCE_ONLY','case_results':results,
            'case_assertions':assertions,'cases_passed':sum(x['status']=='PASS' for x in results),'cases_total':len(results),
            'source_contracts':source,'mutants_rejected':mutants,
            'state_checks_passed':sum(states),'state_checks_total':len(states),
            'scene_provenance_valid':provenance,'old_contains_false_positive_reproduced_as_data':false_positive,
            'passed':all(x['status']=='PASS' for x in results) and all(source.values()) and all(mutants.values()) and all(states) and provenance and false_positive}

def main():
    p=argparse.ArgumentParser(description=__doc__)
    modes=p.add_mutually_exclusive_group(required=True)
    modes.add_argument('--offline',action='store_true')
    modes.add_argument('--require-native',action='store_true')
    p.add_argument('--emit-native',type=Path)
    p.add_argument('--result',type=Path)
    args=p.parse_args()
    result=offline();native=native_source()
    # Count logical checks, not the number of call sites in a loop.
    boundary=native.split('  let direct = ',1)[1].count('\n  check(')
    assert boundary==14 and result['state_checks_total']==1136
    result['native_fixture_assertions']=len(CASES)*(6+4*2*2)+sum(c['invocations'] is not None for c in CASES)+boundary
    assert result['native_fixture_assertions']==1642
    result['native_fixture_sha256']=hashlib.sha256(native.encode()).hexdigest()
    result['production_extraction_sha256']={
        'signal_policy':hashlib.sha256(S[S.index('    struct HostCommandAnalysis {'):S.index('    @discardableResult\n    func begin(')].encode()).hexdigest(),
        'host_permission':hashlib.sha256(P[P.index('enum HostAccessPermission {'):P.index('\nenum PluginProjectStatus:')].encode()).hexdigest(),
        'mcp_gate':hashlib.sha256(method(A,'func mcpApprovalGateAllows(').encode()).hexdigest(),
        'dialog_confirm':hashlib.sha256(method(A,'static func confirm(').encode()).hexdigest(),
    }
    result['native_status']='NOT_EXECUTED_OFFLINE_MODE'
    if args.emit_native:
        args.emit_native.parent.mkdir(parents=True,exist_ok=True);args.emit_native.write_text(native)
        result['native_fixture_sha256']=hashlib.sha256(native.encode()).hexdigest()
        print('NATIVE_EXACT_SOURCE_PREPARED_NOT_EXECUTED assertions='+str(result['native_fixture_assertions']))
    code=0 if result['passed'] else 1
    if args.require_native:
        swift=shutil.which('swiftc')
        if platform.system()!='Darwin' or not swift:
            result['native_status']='NOTRUN';result['native_reason']='Apple Swift unavailable; no swiftc on this host'
            print('NATIVE_NOTRUN: Apple Swift unavailable; NOTRUN is nonzero, not native PASS')
            code=2 if code==0 else code
        else:
            with tempfile.TemporaryDirectory(prefix='approval428-native-') as d:
                f=Path(d)/'main.swift';out=Path(d)/'fixture';f.write_text(native)
                # Preserve the original phase limits. Fail closed if either
                # process times out or a partial run emits no valid receipt.
                for stage,command,limit in [('compile',[swift,'-swift-version','5','-parse-as-library',str(f),'-o',str(out)],180),
                                            ('run',[str(out)],120)]:
                    result['native_status']='RUNNING_'+stage.upper()
                    if args.result:
                        args.result.parent.mkdir(parents=True,exist_ok=True)
                        args.result.write_text(json.dumps(result,ensure_ascii=False,indent=2)+'\n')
                    print('APPROVAL428_NATIVE_STAGE',stage,'timeout',limit,flush=True)
                    try:
                        proc=subprocess.run(command,capture_output=True,text=True,timeout=limit)
                    except subprocess.TimeoutExpired as error:
                        result.update(native_status='TIMEOUT_'+stage.upper(),timeout_seconds=limit)
                        code=124
                        print('APPROVAL428_NATIVE_TIMEOUT',stage,limit,file=sys.stderr)
                        if error.stderr:
                            tail=error.stderr[-2500:]
                            print(tail.decode(errors='replace') if isinstance(tail,bytes) else tail,file=sys.stderr)
                        break
                    print(proc.stdout,end='');print(proc.stderr,end='',file=sys.stderr)
                    result['native_'+stage+'_exit']=proc.returncode
                    if proc.returncode:
                        result['native_status']='FAIL_'+stage.upper();code=1;break
                    if stage=='run':
                        receipt='APPROVAL428_NATIVE_PASS assertions=1642; POLICY_ONLY; UI_NOTRUN'
                        if proc.stdout.splitlines().count(receipt)!=1:
                            result['native_status']='FAIL_RECEIPT';code=1;break
                        result['native_status']='PASS_POLICY_ONLY'
    result['exit_code']=code
    if args.result:
        args.result.parent.mkdir(parents=True,exist_ok=True);args.result.write_text(json.dumps(result,ensure_ascii=False,indent=2)+'\n')
    print('OFFLINE_RESULT', 'PASS' if result['passed'] else 'FAIL','NATIVE='+result['native_status'],'EXIT='+str(code))
    return code
if __name__=='__main__':sys.exit(main())
