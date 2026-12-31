#!/usr/bin/env python3
"""Apply and verify the pinned iSH runtime-JIT safety patch (no submodule commit)."""
from __future__ import annotations
import argparse, subprocess
from pathlib import Path
BASE='8a61cd5d3a6e226d6a56cfd556123b8658225f69'
REL='asbestos/guest-arm64/jit.c'
OLD_INIT='''static pthread_once_t init_once = PTHREAD_ONCE_INIT;

static void jit_init(void) {
    if (env_off("ISH_JIT"))
        return;
    // Without a code region (-Djit_emit=false, or no executable memory at
    // run time) only AOT images run: PIC conventions, nothing translated.
    bool have_region = false;
    bool dual = !TARGET_OS_OSX || getenv("ISH_JIT_DUALMAP") != NULL;
#ifndef ISH_JIT_NO_EMIT
    have_region = dual ? map_dual() : map_jit();
#endif
    bool have_images = aot_nregistered > 0;
    if (!have_region && !have_images) {
        fprintf(stderr, "⚠️  JIT: no executable code region (%s), running gadgets only\\n",
                dual ? "dual mapping" : "MAP_JIT");
        return;
    }
    link_off = env_off("ISH_JIT_LINK");
    loop_off = env_off("ISH_JIT_LOOP");
    simd_on = !env_off("ISH_JIT_SIMD");
    pin_on = !env_off("ISH_JIT_PIN");
    // AOT images are PIC code, so PIC is the default once one is linked in.
    const char *pic = getenv("ISH_JIT_PIC");
    pic_on = pic ? pic[0] == '1' : have_images;
    if (!have_region)
        pic_on = true;
    pin_init(pin_on);
    cm_on = getenv("ISH_JIT_MAP") != NULL;
    rec_file = pic_on && have_region ? getenv("ISH_JIT_RECORD") : NULL;
    rec_mod = getenv("ISH_JIT_RECORD_MOD") ? getenv("ISH_JIT_RECORD_MOD") : "ld-musl";
    if (have_region) {
        make_exit_stub();
        if (pic_on && n_pinned && !env_off("ISH_JIT_STUBS"))
            make_stubs();
        jit_exec_ready();
    }
    if (pic_on)
        aot_init();
    const char *fam = getenv("ISH_AOT_FAMILY");
    aot_family = !(fam && fam[0] == '0');
    const char *ao = getenv("ISH_JIT_AOT_ONLY");
    aot_only = pic_on && (!have_region || (ao && ao[0] == '1'));
    if (aot_only && !aot_nimages)
        return;
    jit_on = true;
}'''
NEW_INIT='''static pthread_once_t init_once = PTHREAD_ONCE_INIT;
static pthread_mutex_t runtime_jit_lock = PTHREAD_MUTEX_INITIALIZER;
static bool runtime_jit_force_aot;

static bool process_is_debugged(void) {
    uint32_t flags = 0;
    return csops(getpid(), 0, &flags, sizeof(flags)) == 0 && (flags & CS_DEBUGGED) != 0;
}

static int runtime_jit_enable(void) {
    if (!process_is_debugged()) return -2;
    pthread_mutex_lock(&runtime_jit_lock);
    if (atomic_load_explicit(&runtime_jit_ready, memory_order_acquire)) {
        pthread_mutex_unlock(&runtime_jit_lock);
        return 0;
    }
    if (runtime_jit_force_aot || !jit_on) {
        pthread_mutex_unlock(&runtime_jit_lock);
        return -3;
    }
#ifndef ISH_JIT_NO_EMIT
    bool dual = !TARGET_OS_OSX || getenv("ISH_JIT_DUALMAP") != NULL;
    bool have_region = dual ? map_dual() : map_jit();
    if (!have_region) {
        pthread_mutex_unlock(&runtime_jit_lock);
        return -4;
    }
    make_exit_stub();
    if (pic_on && n_pinned && !env_off("ISH_JIT_STUBS")) make_stubs();
    jit_exec_ready();
    atomic_store_explicit(&aot_only, false, memory_order_release);
    atomic_store_explicit(&runtime_jit_ready, true, memory_order_release);
    pthread_mutex_unlock(&runtime_jit_lock);
    return 0;
#else
    pthread_mutex_unlock(&runtime_jit_lock);
    return -5;
#endif
}

static void jit_init(void) {
    if (env_off("ISH_JIT")) return;
    // AOT remains available before TrollStore attaches. Executable memory is
    // never mapped until CS_DEBUGGED is present, and explicit AOT-only keeps
    // the runtime emitter fully dormant even in a debugged process.
    const char *ao = getenv("ISH_JIT_AOT_ONLY");
    runtime_jit_force_aot = ao && ao[0] == '1';
    bool debugged = process_is_debugged();
    bool dual = !TARGET_OS_OSX || getenv("ISH_JIT_DUALMAP") != NULL;
    bool have_region = false;
#ifndef ISH_JIT_NO_EMIT
    if (debugged && !runtime_jit_force_aot) have_region = dual ? map_dual() : map_jit();
#endif
    bool have_images = aot_nregistered > 0;
    if (!have_region && !have_images && runtime_jit_force_aot) {
        fprintf(stderr, "⚠️  JIT: no executable code region (%s), running gadgets only\\n",
                dual ? "dual mapping" : "MAP_JIT");
        return;
    }
    link_off = env_off("ISH_JIT_LINK");
    loop_off = env_off("ISH_JIT_LOOP");
    simd_on = !env_off("ISH_JIT_SIMD");
    pin_on = !env_off("ISH_JIT_PIN");
    const char *pic = getenv("ISH_JIT_PIC");
    pic_on = pic ? pic[0] == '1' : (have_images || !TARGET_OS_OSX);
    if (!have_region && have_images) pic_on = true;
    pin_init(pin_on);
    cm_on = getenv("ISH_JIT_MAP") != NULL;
    rec_file = pic_on && have_region ? getenv("ISH_JIT_RECORD") : NULL;
    rec_mod = getenv("ISH_JIT_RECORD_MOD") ? getenv("ISH_JIT_RECORD_MOD") : "ld-musl";
    if (have_region) {
        make_exit_stub();
        if (pic_on && n_pinned && !env_off("ISH_JIT_STUBS")) make_stubs();
        jit_exec_ready();
    }
    if (pic_on)
        aot_init();
    const char *fam = getenv("ISH_AOT_FAMILY");
    aot_family = !(fam && fam[0] == '0');
    aot_only = pic_on && (!have_region || runtime_jit_force_aot);
    if (aot_only && !aot_nimages && runtime_jit_force_aot) return;
    jit_on = true;
    if (have_region && !aot_only)
        atomic_store_explicit(&runtime_jit_ready, true, memory_order_release);
}'''
OLD_CTL='''int jit_control(const char *cmd, size_t len) {
    while (len && (cmd[len - 1] == '\\n' || cmd[len - 1] == ' '))
        len--;
    if (len == 2 && !memcmp(cmd, "on", 2)) {
        aot_off = false;
        return 0;
    }
    if (len == 3 && !memcmp(cmd, "off", 3)) {
        aot_off = true;
        return 0;
    }
    return -1;
}'''
NEW_CTL='''static _Atomic bool runtime_jit_ready;
static _Atomic bool runtime_jit_request;
static _Atomic int runtime_jit_error;
static bool process_is_debugged(void);

int jit_control(const char *cmd, size_t len) {
    while (len && (cmd[len - 1] == '\\n' || cmd[len - 1] == ' ')) len--;
    if (len == 10 && !memcmp(cmd, "runtime-on", 10)) {
        if (!process_is_debugged()) return -2;
        // The UI may call from another thread while the guest is translating.
        // Only request work here; jit_units_begin performs all mapping and
        // trampoline setup on the iSH guest thread before it emits code.
        atomic_store_explicit(&runtime_jit_request, true, memory_order_release);
        return 0;
    }
    if (len == 2 && !memcmp(cmd, "on", 2)) { aot_off = false; return 0; }
    if (len == 3 && !memcmp(cmd, "off", 3)) { aot_off = true; return 0; }
    return -1;
}

int ish_runtime_jit_active(void) {
    return atomic_load_explicit(&runtime_jit_ready, memory_order_acquire) ? 1 : 0;
}'''
OLD_STATUS='''    OUT("AOT: %s (echo on|off > /proc/ish/jit; affects blocks compiled afterwards, i.e. new processes)\\n",
        aot_off ? "off" : "on");
    OUT("blocks translated or looked up: %llu, AOT installs: %llu (moved: %llu, with pc-relative immediates "'''
NEW_STATUS='''    OUT("AOT: %s (echo on|off > /proc/ish/jit; affects blocks compiled afterwards, i.e. new processes)\\n",
        aot_off ? "off" : "on");
    if (atomic_load_explicit(&runtime_jit_ready, memory_order_acquire))
        OUT("runtime JIT: ready (debugged process, dual-map executable region)\\n");
    else if (atomic_load_explicit(&runtime_jit_request, memory_order_acquire))
        OUT("runtime JIT: requested; waiting for the next iSH execution step\\n");
    else {
        int rc = atomic_load_explicit(&runtime_jit_error, memory_order_acquire);
        OUT("runtime JIT: %s\\n", process_is_debugged() ? (rc ? "unavailable; AOT/gadgets fallback" : "debugged; waiting for iSH") : "waiting for TrollStore debugger");
    }
    OUT("blocks translated or looked up: %llu, AOT installs: %llu (moved: %llu, with pc-relative immediates "'''
OLD_UNITS='''struct jit_units *jit_units_begin(void) {
    pthread_once(&init_once, jit_init);
    if (!jit_on)'''
NEW_UNITS='''struct jit_units *jit_units_begin(void) {
    pthread_once(&init_once, jit_init);
    if (atomic_exchange_explicit(&runtime_jit_request, false, memory_order_acq_rel)) {
        int rc = runtime_jit_enable();
        atomic_store_explicit(&runtime_jit_error, rc, memory_order_release);
    }
    if (!jit_on)'''
def once(s,o,n,label):
 c=s.count(o)
 if c!=1: raise ValueError(f'{label}: expected one exact base block, got {c}')
 return s.replace(o,n,1)
def patch_bytes(data):
 s=data.decode('utf-8')
 if 'MINIS-TROLLSTORE-RUNTIME-JIT-PATCH-v2' in s: raise ValueError('patch already present')
 s=once(s,'#include <sys/ucontext.h>\n','#include <sys/ucontext.h>\n#include <sys/types.h>\n\n#ifndef CS_DEBUGGED\n#define CS_DEBUGGED 0x10000000u\n#endif\nextern int csops(pid_t pid, unsigned int ops, void *useraddr, size_t usersize);\n','csops import')
 s=once(s,'static bool aot_only;     // ISH_JIT_AOT_ONLY=1: install AOT translations, translate nothing\n','static _Atomic bool aot_only; // atomic transition from safe AOT fallback to JIT\n','atomic mode')
 s=once(s,OLD_INIT,NEW_INIT,'gated init')
 s=once(s,OLD_CTL,NEW_CTL,'runtime-on command')
 s=once(s,OLD_STATUS,NEW_STATUS,'runtime status report')
 s=once(s,OLD_UNITS,NEW_UNITS,'deferred retry')
 return ('/* MINIS-TROLLSTORE-RUNTIME-JIT-PATCH-v2 */\n'+s).encode()
def git(root,*args):return subprocess.check_output(['git','-C',str(root),*args],text=True).strip()
def main():
 ap=argparse.ArgumentParser();g=ap.add_mutually_exclusive_group(required=True);g.add_argument('--apply',action='store_true');g.add_argument('--verify',action='store_true');ap.add_argument('root',type=Path);a=ap.parse_args();r=a.root.resolve();p=r/REL
 if git(r,'rev-parse','HEAD')!=BASE:raise SystemExit('FAIL pinned iSH SHA mismatch')
 base=subprocess.check_output(['git','-C',str(r),'show',f'{BASE}:{REL}']);want=patch_bytes(base);cur=p.read_bytes()
 if a.apply:
  if cur==want:print('ISH_RUNTIME_JIT_PATCH_PRESENT')
  elif cur==base:p.write_bytes(want);print('ISH_RUNTIME_JIT_PATCH_APPLIED')
  else:raise SystemExit('FAIL unexpected jit.c changes')
 else:
  if cur!=want:raise SystemExit('FAIL runtime JIT source patch mismatch')
  print('ISH_RUNTIME_JIT_PATCH_VERIFIED')
if __name__=='__main__':main()
