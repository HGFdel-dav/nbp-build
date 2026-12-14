#!/usr/bin/env python3
"""Post-build Apple/static gate; never runs or installs the iOS machine code.
A Runtime JIT setting is not sufficient: require actual native symbols, correct
architecture and exact generated offsets from the same iSH build. The original
IPA verifier separately checks the main App's minimum OS and linked dependencies.
"""
from pathlib import Path
import argparse,hashlib,json,os,platform,plistlib,re,subprocess,sys
ROOT=Path(__file__).resolve().parents[1]
def need(value,msg):
 if not value:raise ValueError(msg)
def file_hash(path):
 h=hashlib.sha256()
 with path.open('rb') as f:
  for block in iter(lambda:f.read(65536),b''):h.update(block)
 return h.hexdigest()
def check_inputs():
 lock=json.loads((ROOT/'deps/acceleration-lock.json').read_text())
 need(lock['engine_commit']=='8a61cd5d3a6e226d6a56cfd556123b8658225f69','unreviewed JIT engine')
 patch=(ROOT/'deps/patches/ish-runtime-startup.patch').read_bytes()
 need(hashlib.sha256(patch).hexdigest()==lock['patch_sha256'],'JIT startup patch changed')
 ent=plistlib.loads((ROOT/'src/ios/Minis.entitlements').read_bytes())
 need(ent.get('dynamic-codesigning') is True,'runtime permission missing from delivery source')
 for key in ['platform-application','com.apple.private.security.no-sandbox','com.apple.security.cs.disable-library-validation']:
  need(key not in ent,'unreviewed sandbox-disabling privilege')
 need(os.environ.get('MINIS_ISH_ACCELERATION')=='runtime','runtime library build not selected')
 return lock

def verify_native():
 lock=check_inputs()
 need(platform.system()=='Darwin','Apple native toolchain required; NOTRUN')
 library=ROOT/'deps/libs/libish_emu.a';need(library.is_file(),'actual iSH emulation library missing')
 native=ROOT/'deps/ish';need(native.is_dir(),'native source missing')
 need(subprocess.check_output(['git','rev-parse','HEAD'],cwd=native,text=True).strip()==lock['engine_commit'],'native source differs from reviewed pin')
 need(hashlib.sha256((native/'asbestos/guest-arm64/jit.c').read_bytes()).hexdigest()==lock['patched_jit_sha256'],'unreviewed native compile source')
 copied=ROOT/'deps/include/ish/cpu-offsets.h'
 need(copied.is_file(),'actual generated recovery header missing')
 raw=copied.read_bytes()
 for name in ['CPU_pc','CPU_segfault_addr','CPU_segfault_was_write','LOCAL_jit_exit_sp']:
  need(re.search(rb'\b'+name.encode()+rb'\b',raw) is not None,'recovery offset absent: '+name)
 result=subprocess.run(['/usr/bin/nm','-g',str(library)],capture_output=True,text=True,timeout=90)
 need(result.returncode==0,'could not inspect actual native symbols')
 for symbol in ['jit_runtime_built','jit_runtime_phase','jit_aot_images_built','jit_crash_sync','jit_control','jit_describe']:
  need(re.search(r'(?m)^.*\b[Tt]\s+_'+symbol+r'$',result.stdout) is not None,'actual native implementation missing: '+symbol)
 arch=subprocess.check_output(['/usr/bin/lipo','-archs',str(library)],text=True).strip()
 need(arch in ['arm64','arm64e'],'native iSH library contains a foreign architecture')
 need(lock.get('aojit_images') is None,'unreviewed AOT payload')
 return {'status':'ACTUAL_APPLE_LIBRARY_STATIC_GATE_PASS_NOT_RUNTIME',
         'engine_commit':lock['engine_commit'],'architecture':arch,
         'libish_emu_sha256':file_hash(library),
         'recovery_header_sha256':hashlib.sha256(raw).hexdigest(),
         'AOJIT':'NO_IMAGES_LINKED_RUNTIME_JIT_ONLY','device':'NOTRUN'}
if __name__=='__main__':
 p=argparse.ArgumentParser();p.add_argument('--native',action='store_true');p.add_argument('--result',type=Path);a=p.parse_args()
 try:
  data=verify_native() if a.native else {'status':'SOURCE_INPUTS_ONLY_NOT_COMPILED','engine':check_inputs()['engine_commit'],'device':'NOTRUN'}
  code=0
 except (ValueError,OSError,subprocess.SubprocessError) as error:
  data={'status':'BLOCKED','reason':str(error),'runtime':'NOTRUN'};code=2
 if a.result:a.result.parent.mkdir(parents=True,exist_ok=True);a.result.write_text(json.dumps(data,indent=2)+'\n')
 print(json.dumps(data,indent=2));raise SystemExit(code)
