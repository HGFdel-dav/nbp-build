"""Deterministic local source adaptation after fixed Reynard patches. Never builds or runs.
No SDK minimum falsification, no sandbox no-op and no decoder hook. Edits only an
explicit disposable candidate Gecko tree whose exact expected preimages match.
"""
from pathlib import Path
import hashlib,json
RUNTIME_HASH='3c3994723c3694c0b2893cadcc2a618db4859d9ef8c4b1aa8c19ed4d3facc44a'
def digest(p):return hashlib.sha256(p.read_bytes()).hexdigest()
def once(text,old,new):
 if text.count(old)!=1:raise ValueError('Fixed Gecko adaptation anchor differs: '+old[:100])
 return text.replace(old,new,1)
def adapt(tree,adapter_dir):
 tree=Path(tree);adapter_dir=Path(adapter_dir)
 p=tree/'toolkit/xre/IOSBootstrap.mm';assert digest(p)==RUNTIME_HASH
 s=p.read_text()
 sig='void ChildProcessInit(xpc_connection_t aXpcConnection,\n                      id<GeckoProcessExtension> aProcess,\n                      id<SwiftGeckoViewRuntime> aRuntime) {'
 s=once(s,sig,'static bool InstallChildReceiver(xpc_connection_t aXpcConnection,\n                      id<GeckoProcessExtension> aProcess,\n                      id<SwiftGeckoViewRuntime> aRuntime,\n                      void (^ended)(void), bool activate) {\n  if (!aXpcConnection || !aProcess || !aRuntime) return false;\n  static std::atomic<bool> receiverClaimed{false};\n  bool expected = false;\n  if (!receiverClaimed.compare_exchange_strong(expected, true)) return false;')
 s=once(s,'#include <stdio.h>','#include <stdio.h>\n#include <memory>\n#include <atomic>')
 s=once(s,'xpc_connection_set_event_handler(aXpcConnection, [](xpc_object_t aEvent) {','std::shared_ptr<void> terminal(ended ? (void*)[ended copy] : nullptr, [](void* p) { [(id)p release]; });\n  xpc_connection_set_event_handler(aXpcConnection, [terminal](xpc_object_t aEvent) {')
 block='''      if (!geckoViewStarted && type == XPC_TYPE_ERROR &&
          (aEvent == XPC_ERROR_CONNECTION_INVALID ||
           aEvent == XPC_ERROR_TERMINATION_IMMINENT)) {
        // FIXME: handle this more gracefully?
        MOZ_CRASH("Received XPC error event before bootstrap event");
      }'''
 replacement='''      if (type == XPC_TYPE_ERROR &&
          (aEvent == XPC_ERROR_CONNECTION_INVALID ||
           aEvent == XPC_ERROR_TERMINATION_IMMINENT ||
           aEvent == XPC_ERROR_CONNECTION_INTERRUPTED)) {
        if (terminal) ((void (^)(void))terminal.get())();
        else if (!geckoViewStarted) MOZ_CRASH("XPC error before bootstrap");
      }'''
 s=once(s,block,replacement)
 s=once(s,'  xpc_connection_activate(aXpcConnection);\n}', '''  if (activate) xpc_connection_activate(aXpcConnection);
  return true;
}
void ChildProcessInit(xpc_connection_t connection, id<GeckoProcessExtension> process,
                      id<SwiftGeckoViewRuntime> runtime) {
  (void)InstallChildReceiver(connection, process, runtime, nullptr, true);
}
MOZ_EXPORT bool MinisGeckoInstallChildReceiver(xpc_connection_t connection,
                      id<GeckoProcessExtension> process,
                      id<SwiftGeckoViewRuntime> runtime, void (^ended)(void)) {
  // A Foundation-created data connection has already resumed. The stable ended
  // block is copied by the XPC event handler; no callback to Foundation is used.
  if (!ended) return false;
  return InstallChildReceiver(connection, process, runtime, ended, false);
}''')
 outputs={'toolkit/xre/IOSBootstrap.mm':s}
 p=tree/'toolkit/xre/IOSBootstrap.h';s=p.read_text();s=once(s,'\nMOZ_END_EXTERN_C\n','\nMOZ_EXPORT bool MinisGeckoInstallChildReceiver(xpc_connection_t connection,\n    id<GeckoProcessExtension> process,id<SwiftGeckoViewRuntime> runtime,\n    void (^ended)(void));\n\nMOZ_END_EXTERN_C\n');outputs['toolkit/xre/IOSBootstrap.h']=once(s,'#  define MOZ_BEGIN_EXTERN_C\n#  define MOZ_END_EXTERN_C', '#  ifdef __cplusplus\n#    define MOZ_BEGIN_EXTERN_C extern "C" {\n#    define MOZ_END_EXTERN_C }\n#  else\n#    define MOZ_BEGIN_EXTERN_C\n#    define MOZ_END_EXTERN_C\n#  endif')
 p=tree/'ipc/glue/NSExtensionUtils.h';s=p.read_text();s=once(s,'void LockdownNSExtensionProcess(NSExtensionSandboxRevision aRevision);','enum class NSExtensionContentIsolation { Unavailable = 0, LegacyExtension = 1, RestrictedRevision1 = 2 };\n// Legacy policy is not an applyRestrictedSandbox result.\nNSExtensionContentIsolation ContentIsolationPolicyForCurrentProcess();');s=once(s,'  // The connection is returned in a suspended state, and must be resumed.','  // This owned data connection is already active after the verified handoff.\n  // The caller must not activate/resume it again.');outputs['ipc/glue/NSExtensionUtils.h']=s
 outputs['ipc/glue/NSExtensionUtils.mm']=(adapter_dir/'NSExtensionUtils.mm').read_text()
 p=tree/'dom/ipc/ContentChild.cpp';s=p.read_text();s=once(s,'  LockdownNSExtensionProcess(NSExtensionSandboxRevision::Revision1);','''  const auto policy = ContentIsolationPolicyForCurrentProcess();
  if (policy == NSExtensionContentIsolation::LegacyExtension) {
    // Explicitly approved old-system contract. The OS extension model remains
    // in force; we did not apply restricted-v1 or measure runtime boundaries.
    // Do not write ContentSandboxEnabled=true as if that call had succeeded.
    return IPC_OK();
  }
  if (policy != NSExtensionContentIsolation::RestrictedRevision1) {
    CrashReporter::RecordAnnotationBool(
        CrashReporter::Annotation::ContentSandboxEnabled, false);
    return IPC_FAIL(this, "Unknown or invalid iOS content isolation policy");
  }''');outputs['dom/ipc/ContentChild.cpp']=s
 p=tree/'toolkit/library/libxul.symbols';s=p.read_text()
 s=once(s,'ChildProcessInit\n','ChildProcessInit\nMinisGeckoInstallChildReceiver\n')
 outputs['toolkit/library/libxul.symbols']=s
 # Check all preconditions in memory before the first actual write.
 before={name:digest(tree/name) for name in outputs}
 for name,text in outputs.items():(tree/name).write_text(text)
 return {'before':before,'after':{name:digest(tree/name) for name in outputs},'sandbox_policy':'explicit legacy-extension-v1; restricted not applied; actual boundary unverified','child_receiver':'real XUL handler; no duplicate resume; ends forwarded','app_built':False}
