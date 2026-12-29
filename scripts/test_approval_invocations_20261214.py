#!/usr/bin/env python3
"""430: exercise the actual cancellation and offload branches with a stubbed
permission answer and no command executor, network, device or persistent writes.
Old custom approval decisions no longer exist. Keep mandatory Apple execution.
"""
import argparse,base64,hashlib,json,platform,shutil,subprocess,sys,tempfile
from pathlib import Path
from test_mcp_always_allow_entries_20261213 import contracts,ROOT,PATHS
T=(ROOT/PATHS['tools']).read_text()
CASES=json.loads((ROOT/'scripts/fixtures/approval428/cases.json').read_text())['cases']
SHELL=T.split('case "shell_execute":',1)[1].split('case "file_read":',1)[0]

def extracted():
    a=SHELL.index('            try Task.checkCancellation()', SHELL.index('// One owned indicator token'))
    b=SHELL.index('            // Delay execution.',a)
    execution_anchor = '                result = try await withTaskCancellationHandler(operation: {'
    if execution_anchor not in SHELL:
        execution_anchor = '                result = try await executeCommand('
    execution_start = SHELL.index(execution_anchor)
    c=SHELL.rindex('                try Task.checkCancellation()',b,execution_start)
    d=execution_start
    return SHELL[a:b]+'            if stopLate { self.userDidCancel = true }\n'+SHELL[c:d]

def offline():
    assert __debug__ and len(CASES)==71
    audit=contracts()
    assert extracted().count('try Task.checkCancellation()')==2
    assert 'UserDefaults' not in extracted() and 'executeCommand(' not in extracted()
    return dict(scope='SOURCE_ONLY',passed=True,source_contracts=audit,
                cases_total=len(CASES),native_fixture_assertions=len(CASES)*2*2*2*2)

def native_source():
    # This checks forwarding, not the retired reader grammar. Use a large
    # opaque string for generated records without a literal command.
    samples=[x['command'] if 'command' in x else 'x'*(65537+i) for i,x in enumerate(CASES)]
    assert all(isinstance(x,str) for x in samples)
    rows=base64.b64encode(json.dumps(samples).encode()).decode()
    return """import Foundation
struct MiniSightSignal {
    enum Phase { case waiting, executing }
    static let shared = MiniSightSignal()
    static var active = 0
    static var launched = 0
    static func shouldSignal(tool: String, args: String) -> Bool { true }
    func begin(phase: Phase, tool: String, args: String) -> Int { Self.active += 1; return 1 }
    func update(_ token: Int, phase: Phase) { precondition(phase == .executing); Self.launched += 1 }
    func end(_ token: Int) { Self.active -= 1 }
}
struct OffloadPermissionManager {
    enum Permission { case allowed, denied(String) }
    enum Level: String { case read }
    static let shared = OffloadPermissionManager()
    static var deny = false
    static func extractOffloadCommand(from: String) -> String? { from }
    func permissionLevel(for cmd: String) -> Level { .read }
    func checkPermission(for cmd: String, sessionId: String, fullCommand: String) async -> Permission {
        precondition(cmd == fullCommand && !sessionId.isEmpty)
        return Self.deny ? .denied("denied") : .allowed
    }
}
struct Log { func info(_ text: String) {} }
struct Block { var content = "" }
final class MarkerBatch { var wasCancelled = false }
struct Message { var blocks = [Block()] }
struct Tool { let name = "shell_execute" }
final class Runner {
    var messages = [Message()]
    var userDidCancel = false
    var commandCancelledByUser = false
    var sessionId = "main"
    let markerBatch = MarkerBatch()
    let fsSessionId: String? = "main"
    var openerSession: String { fsSessionId ?? sessionId }
    func run(_ command: String, stopLate: Bool) async throws -> Bool {
        let ctLogger = Log(), tu = Tool(), argsJson = "{}"
        let msgIdx = 0, blockIdx = 0
        var toolOutput = "", toolSuccess = true
        switch tu.name {
        case "shell_execute":
"""+extracted()+"""
            return true
        default: fatalError()
        }
        precondition(!toolSuccess && messages[0].blocks[0].content == "denied")
        return false
    }
}
@main struct Verify {
    static func main() async throws {
        let commands = try JSONDecoder().decode([String].self, from:Data(base64Encoded:"""+'"'+rows+'"'+""")!)
        var tested = 0
        for cmd in commands {
            for n in 0..<16 {
                let r = Runner()
                r.sessionId = (n & 1) == 0 ? "main" : "helper"
                r.userDidCancel = (n & 2) != 0
                OffloadPermissionManager.deny = (n & 4) != 0
                let before = MiniSightSignal.launched
                let expected = (n & 14) == 0
                do {
                    let didRun = try await r.run(cmd,stopLate:(n & 8) != 0)
                    precondition(didRun == expected && (n & 2) == 0)
                } catch is CancellationError { precondition((n & 10) != 0) }
                precondition(MiniSightSignal.active == 0)
                precondition(MiniSightSignal.launched == before + (expected ? 1 : 0))
                tested += 1
            }
        }
        precondition(tested == 1136)
        print("MCP430_NATIVE_PASS dispatch-boundary; UI_NOTRUN")
    }
}
"""

def main():
    p=argparse.ArgumentParser(description=__doc__)
    modes=p.add_mutually_exclusive_group(required=True)
    modes.add_argument('--offline',action='store_true')
    modes.add_argument('--require-native',action='store_true')
    p.add_argument('--emit-native',type=Path)
    p.add_argument('--result',type=Path)
    args=p.parse_args()
    result=offline();native=native_source()
    result['native_fixture_sha256']=hashlib.sha256(native.encode()).hexdigest()
    result['production_extraction_sha256']=hashlib.sha256(extracted().encode()).hexdigest()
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
            with tempfile.TemporaryDirectory(prefix='mcp430-native-') as d:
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
                        receipt='MCP430_NATIVE_PASS dispatch-boundary; UI_NOTRUN'
                        if proc.stdout.splitlines().count(receipt)!=1:
                            result['native_status']='FAIL_RECEIPT';code=1;break
                        result['native_status']='PASS_DISPATCH_BOUNDARY_ONLY'
    result['exit_code']=code
    if args.result:
        args.result.parent.mkdir(parents=True,exist_ok=True);args.result.write_text(json.dumps(result,ensure_ascii=False,indent=2)+'\n')
    print('OFFLINE_RESULT', 'PASS' if result['passed'] else 'FAIL','NATIVE='+result['native_status'],'EXIT='+str(code))
    return code
if __name__=='__main__':sys.exit(main())
