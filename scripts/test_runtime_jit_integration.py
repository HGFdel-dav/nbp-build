#!/usr/bin/env python3
"""Static wiring gate for TrollStore-controlled iSH runtime JIT; no runtime proof."""
from pathlib import Path
import re

# Extract an actual method body, not a selector appearing in a comment or a
# different method. This is a bounded source guard, not an Objective-C compiler.
_LEXICAL = re.compile(r'//[^\n]*|/\*.*?\*/|"(?:\\.|[^"\\])*"|\'(?:\\.|[^\'\\])*\'', re.S)
def _noncode(text, strings=False):
    def mask(match):
        value = match[0]
        if not strings and not value.startswith(('//', '/*')):
            return value
        return ''.join('\n' if c == '\n' else ' ' for c in value)
    return _LEXICAL.sub(mask, text)

def _method(text, signature):
    code = _noncode(text, strings=True)
    found = list(re.finditer(signature + r'\s*\{', code, re.M))
    if len(found) != 1:
        return ''
    start = found[0].end()
    depth = 1
    for end in range(start, len(code)):
        depth += (code[end] == '{') - (code[end] == '}')
        if depth == 0:
            return _noncode(text[start:end])
    return ''

def receiver_checks(header, implementation):
    hcode = _noncode(header, strings=True)
    mcode = _noncode(implementation, strings=True)
    compact = lambda body: re.sub(r'\s+', '', body)
    declared = lambda name: len(re.findall(r'^\s*\+\s*\(BOOL\)\s*' + name + r'\s*;', hcode, re.M)) == 1
    boot = compact(_method(implementation, r'^\s*-\s*\(int\)\s*bootWithRootPath:\s*\(NSString\s*\*\)\s*rootPath'))
    refresh = compact(_method(implementation, r'^\s*\+\s*\(BOOL\)\s*refreshRuntimeJIT'))
    debug = compact(_method(implementation, r'^\s*\+\s*\(BOOL\)\s*isRuntimeJITProcessDebugged'))
    built = compact(_method(implementation, r'^\s*\+\s*\(BOOL\)\s*isRuntimeJITBuildEnabled'))
    retry = 'if([ISHKernelisRuntimeJITProcessDebugged])(void)[ISHKernelrefreshRuntimeJIT];'
    return {
        'runtime debug and refresh APIs stay class methods in header and implementation':
            declared('isRuntimeJITProcessDebugged') and declared('refreshRuntimeJIT') and bool(debug) and bool(refresh) and
            not re.search(r'^\s*-\s*\(BOOL\)\s*(?:isRuntimeJITProcessDebugged|refreshRuntimeJIT)\b', hcode + '\n' + mcode, re.M),
        'instance boot sends the debug check and refresh to the class exactly once':
            boot.count(retry) == 1 and '[selfisRuntimeJITProcessDebugged]' not in boot and
            boot.count('[ISHKernelrefreshRuntimeJIT]') == 1,
        'boot still applies persisted AOJIT independently immediately after the guarded retry':
            retry + '[ISHKernelapplyAOJIT];' in boot,
        'class refresh keeps booted compile and debug guards on the class receiver':
            refresh.startswith('if(!ISHKernel.shared.isBooted||![selfisRuntimeJITBuildEnabled]||![selfisRuntimeJITProcessDebugged])returnNO;'),
        'debug state still fails closed on csops and requires CS_DEBUGGED':
            debug == 'uint32_tflags=0;if(csops(getpid(),0,&flags,sizeof(flags))!=0)returnNO;return(flags&MINIS_CS_DEBUGGED)!=0;',
        'runtime compile switch remains explicit and false when absent':
            built == '#ifdefined(MINIS_RUNTIME_JIT_COMPILED)&&MINIS_RUNTIME_JIT_COMPILEDreturnYES;#elsereturnNO;#endif',
        'class refresh retains the runtime-on engine request and return result':
            'constchar*command="runtime-on";intrc=jit_control(command,strlen(command));' in refresh and refresh.endswith('returnrc==0;'),
    }

R=Path(__file__).resolve().parents[1]; IOS=R/'src/ios'
def read(p): return p.read_text()
h=read(IOS/'iSH/ISHKernel.h'); m=read(IOS/'iSH/ISHKernel.m')
rootfs=read(IOS/'Views/Rootfs/RootfsManagementView.swift')
ui=read(IOS/'Views/Rootfs/RuntimeJITSettingsView.swift')
wf=read(R/'.github/workflows/openminis-app.yml'); build=read(R/'deps/build_ish.sh')
pbx=read(IOS/'Minis.xcodeproj/project.pbxproj'); ent=read(IOS/'Minis.entitlements')
patch=read(R/'scripts/patch_ish_runtime_jit.py')
checks={
 'TrollStore URL uses system apple-magnifier scheme and bundle ID': 'URLComponents(string: "apple-magnifier://enable-jit")' in ui and 'URLQueryItem(name: "bundle-id", value: bundleID)' in ui,
 'JIT status requires compile flag, CS_DEBUGGED and live engine mode': all(x in h for x in ['isRuntimeJITBuildEnabled','isRuntimeJITActive','isRuntimeJITProcessDebugged','refreshRuntimeJIT']) and all(x in m for x in ['MINIS_RUNTIME_JIT_COMPILED','MINIS_CS_DEBUGGED','csops(getpid(), 0','jit_control(command, strlen(command))','ish_runtime_jit_active()']),
 'Rootfs exposes separate runtime JIT and AOJIT sections': 'RuntimeJITSettingsSection()' in rootfs and 'AOJITSettingsSection()' in rootfs and rootfs.index('RuntimeJITSettingsSection()')<rootfs.index('AOJITSettingsSection()'),
 'page reports AOJIT fallback instead of claiming success': '当前构建未包含运行时 JIT' in ui and '继续使用 AOJIT' in ui and '等待 iSH 启动运行时 JIT' in ui,
 'app foreground and kernel boot both retry only after debug flag': 'ISHKernel.refreshRuntimeJIT()' in read(IOS/'MinisApp.swift') and '[ISHKernel refreshRuntimeJIT]' in m and '[self isRuntimeJITProcessDebugged]' in m,
 'runtime JIT emitter is built but existing AOT archive remains linked': '-Djit=true' in build and '-Djit_emit=true' in build and '-Djit_emit=false' not in build and 'libish_aot.a' in pbx,
 'iSH source patch has exact debug gating and post-attach retry': all(x in patch for x in ['process_is_debugged','CS_DEBUGGED','runtime-on','atomic_store_explicit(&aot_only, false','runtime_jit_request']),
 'no banned iOS runtime-code entitlements added': all(x not in ent for x in ['dynamic-codesigning','com.apple.private.cs.debugger','com.apple.private.skip-library-validation','get-task-allow']),
 'Xcode includes the new Rootfs section source': 'RuntimeJITSettingsView.swift in Sources' in pbx and 'path = RuntimeJITSettingsView.swift;' in pbx,
 'build applies the exact JIT patch after submodule init': 'patch_ish_runtime_jit.py" --apply "$ISH_DIR"' in build,
 'release remains build-only with incremented package version': '"build": 439' in read(R/'scripts/app-release.json') and '"build": 439' in read(R/'scripts/app-release-validation-only.json') and 'CURRENT_PROJECT_VERSION=160653' in wf,
}
checks.update(receiver_checks(h, m))
for n,v in checks.items(): print(('PASS' if v else 'FAIL')+' '+n)
print(f'checks={len(checks)} passed={sum(checks.values())} failed={len(checks)-sum(checks.values())}')
raise SystemExit(1 if not all(checks.values()) else 0)
