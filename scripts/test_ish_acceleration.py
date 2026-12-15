#!/usr/bin/env python3
"""Host fixtures only: never executes Minis/iSH or compiles Apple machine code."""
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
NATIVE = ROOT / 'deps/ish/asbestos/guest-arm64/jit.c'
POLICY = ROOT / 'src/ios/iSH/ISHAccelerationPolicy.h'

class AccelerationTests(unittest.TestCase):
    def test_exact_input_and_aojit_block(self):
        command = ['python3', str(ROOT / 'scripts/prepare_ish_acceleration.py')]
        good = subprocess.run(command + ['--check'], capture_output=True, text=True)
        self.assertEqual(good.returncode, 0, good.stderr)
        self.assertEqual(json.loads(good.stdout)['native_compile'], 'NOTRUN')
        for args in (['--mode', 'aojit'], ['--mode', 'invented']):
            bad = subprocess.run(command + args, capture_output=True, text=True)
            self.assertEqual(bad.returncode, 78)
            self.assertFalse(json.loads(bad.stderr)['compiled'])

    def test_cancel_does_not_mutate(self):
        before = NATIVE.read_bytes()
        out = subprocess.run(['python3', str(ROOT / 'scripts/prepare_ish_acceleration.py'),
                              '--cancel'], capture_output=True, text=True)
        self.assertEqual(out.returncode, 130)
        self.assertFalse(json.loads(out.stdout)['mutated'])
        self.assertEqual(before, NATIVE.read_bytes())

    def test_linux_cannot_build_apple_code(self):
        if os.uname().sysname == 'Darwin': self.skipTest('Linux-only guard')
        before = NATIVE.read_bytes()
        out = subprocess.run(['bash', str(ROOT / 'deps/build_ish.sh'), 'release'],
                             capture_output=True, text=True)
        self.assertEqual(out.returncode, 78, out.stdout + out.stderr)
        self.assertEqual(before, NATIVE.read_bytes())

    def test_abi_checks_unmodified(self):
        original = subprocess.check_output(['git', '-C', str(ROOT / 'deps/ish'),
            'show', 'HEAD:asbestos/guest-arm64/jit.c'], text=True)
        changed = NATIVE.read_text()
        for begin, end in [('static uint32_t jit_abi(void)', 'static void aot_init(void)'),
                           ('static void aot_init(void)', '// ----')]:
            a = original.index(begin); b = original.index(end, a + len(begin))
            self.assertIn(original[a:b], changed)
        self.assertIn('aot_rejected[aot_nrejected++] = m;', changed)

    def test_native_initialization_extracted_with_fake_platform(self):
        cc = shutil.which('cc') or shutil.which('clang')
        self.assertIsNotNone(cc, 'Host C compiler required (not an iOS toolchain).')
        native = NATIVE.read_text()
        begin = native.index('static pthread_once_t init_once = PTHREAD_ONCE_INIT;')
        end = native.index('// Per-thread scratch:', begin)
        extracted = native[begin:end]
        prefix = '''#include <assert.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdatomic.h>
#include <pthread.h>
#define TARGET_OS_OSX 0
static bool jit_on,link_off,loop_off,simd_on,pin_on,pic_on,aot_only,cm_on,aot_family;
static unsigned aot_nregistered,aot_nimages;
static int map_calls,map_ok,n_pinned;
static const char *rec_file,*rec_mod;
static bool env_off(const char *name) { const char *v=getenv(name);return v&&(!strcmp(v,"0")||!strcmp(v,"off")); }
static bool map_dual(void) {map_calls++;return map_ok;}
static bool map_jit(void) {map_calls++;return map_ok;}
static void pin_init(bool on) {(void)on;}
static void make_exit_stub(void) {}
static void make_stubs(void) {}
static void jit_exec_ready(void) {}
static void aot_init(void) {aot_nimages=aot_nregistered;} // fake images, not ABI proof
'''
        main = '''int main(int argc,char **argv) {
assert(argc==4);int allowed=atoi(argv[1]);aot_nregistered=atoi(argv[2]);map_ok=atoi(argv[3]);
setenv("MINIS_ISH_RUNTIME_ALLOWED",allowed?"1":"0",1);
setenv("ISH_JIT_AOT_ONLY",allowed?"0":"1",1);setenv("ISH_JIT_PIC","1",1);
assert(jit_runtime_phase()==0);pthread_once(&init_once,jit_init);assert(jit_runtime_phase()==2);
#ifdef ISH_JIT_NO_EMIT
assert(jit_runtime_built()==0);int expect_map=0;
#else
assert(jit_runtime_built()==1);int expect_map=allowed;
#endif
assert(map_calls==expect_map);
bool have_region=expect_map&&map_ok;
assert(jit_on==(have_region||aot_nregistered>0));
if(jit_on) assert(aot_only==!have_region);
setenv("MINIS_ISH_RUNTIME_ALLOWED",allowed?"0":"1",1);
pthread_once(&init_once,jit_init);assert(map_calls==expect_map); // saved later choice is not a recompile
return 0;
}
'''
        with tempfile.TemporaryDirectory() as d:
            c = Path(d) / 'fixture.c'; binary = Path(d) / 'fixture'
            c.write_text(prefix + extracted + main)
            for no_emit in (False, True):
                command = [cc, '-std=c11', '-D_POSIX_C_SOURCE=200809L', '-pthread', str(c), '-o', str(binary)]
                if no_emit: command.insert(1, '-DISH_JIT_NO_EMIT=1')
                built = subprocess.run(command, capture_output=True, text=True, timeout=120)
                output = ROOT.parent / 'checks'
                output.mkdir(exist_ok=True)
                (output / ('c-init-' + str(int(no_emit)) + '.log')).write_text(built.stdout + built.stderr)
                self.assertEqual(built.returncode, 0, built.stderr)
                for allowed in (0, 1):
                    for images in (0, 1):
                        for maps in (0, 1):
                            subprocess.run([str(binary), str(allowed), str(images), str(maps)], check=True)

    def test_real_host_chain_and_no_fake_aojit(self):
        host = (ROOT / 'src/ios/iSH/ISHAcceleration.inc').read_text()
        header = (ROOT / 'src/ios/iSH/ISHKernel.h').read_text()
        kernel = (ROOT / 'src/ios/iSH/ISHKernel.m').read_text()
        screen = (ROOT / 'src/ios/Views/Rootfs/RootfsManagementView.swift').read_text()
        self.assertIn('setBool:enabled forKey:RuntimeJITEnabledDefaultsKey', host)
        self.assertIn('[self applyRuntimeJITEnvironment]', host)
        self.assertIn('jit_runtime_phase() != 0', host)
        self.assertIn('MINIS_ISH_RUNTIME_ALLOWED', host)
        self.assertIn('jit_aot_images_built() != 0', host)
        self.assertIn('nativeActive', host)
        self.assertIn('[ISHKernel applyRuntimeJITEnvironment]', kernel)
        self.assertIn('[ISHKernel applyAOJIT]', kernel)
        # The Objective-C constant remains valid in the header, but Swift
        # imports it as a member of NSNotification.Name. Check both endpoints.
        self.assertIn('extern NSNotificationName const ISHAccelerationDidChangeNotification;', header)
        self.assertIn('ISHAccelerationDidChangeNotification = @"ISHAccelerationDidChange";', host)
        self.assertIn('postNotificationName:ISHAccelerationDidChangeNotification object:nil', host)
        self.assertNotIn('ISHAccelerationDidChangeNotification', screen)
        listener = ('.onReceive(NotificationCenter.default.publisher(for: '
                    'NSNotification.Name.ISHAccelerationDidChange)) { _ in '
                    'Task { await model.refresh() } }')
        self.assertEqual(' '.join(screen.split()).count(listener), 1)
        self.assertIn('requested = ISHKernel.isRuntimeJITEnabled()', screen)
        self.assertIn('.disabled(!ISHKernel.isAOJITBuilt())', screen)
        self.assertIn('AOJIT images are not linked', screen)
        self.assertNotIn('SecItemDelete', host)
        self.assertNotIn('apk add', screen)

    def test_recovery_uses_same_engine_offsets_and_safe_frame(self):
        kernel = (ROOT / 'src/ios/iSH/ISHKernel.m').read_text()
        builder = (ROOT / 'deps/build_ish.sh').read_text()
        self.assertIn('#include "ish/cpu-offsets.h"', kernel)
        self.assertIn('#define CRASH_LOCAL_jit_exit_sp LOCAL_jit_exit_sp', kernel)
        self.assertNotIn('#define CRASH_LOCAL_jit_exit_sp 920', kernel)
        self.assertIn('cpu_ptr != (uint64_t)jit_frame', kernel)
        self.assertIn('exit_sp < stack_top - stack_size', kernel)
        self.assertIn('if (jit_crash_sync) (void)jit_crash_sync(ctx)', kernel)
        self.assertIn('cmp "$BUILD_DIR/cpu-offsets.h"', builder)

    def test_shared_status_policy(self):
        cc = shutil.which('cc') or shutil.which('clang')
        c = '#include <assert.h>\n#include "' + str(POLICY) + '"\nint main(void){\n'
        cases = [(0,1,1,2,1,1,1,'MISSING'), (1,1,0,2,0,1,0,'DENIED'),
                 (1,1,1,0,0,1,1,'WAITING'), (1,1,1,1,0,1,1,'STARTING'),
                 (1,1,1,2,1,1,1,'ACTIVE'), (1,0,1,2,1,1,1,'ACTIVE'),
                 (1,1,1,2,0,1,0,'RELAUNCH'), (1,1,1,2,0,1,1,'FALLBACK'),
                 (1,0,1,2,0,1,0,'OFF')]
        for *args, expected in cases:
            c += 'assert(minis_jit_status_for(' + ','.join(map(str,args)) + ')==MINIS_JIT_' + expected + ');\n'
        c += 'assert(minis_jit_needs_relaunch(2,1,1,0));assert(!minis_jit_needs_relaunch(0,1,0,1));return 0;}\n'
        with tempfile.TemporaryDirectory() as d:
            source = Path(d)/'status.c'; binary = Path(d)/'status'
            source.write_text(c)
            subprocess.run([cc, '-std=c11', str(source), '-o', str(binary)], check=True)
            subprocess.run([str(binary)], check=True)

if __name__ == '__main__':
    unittest.main(verbosity=2)
