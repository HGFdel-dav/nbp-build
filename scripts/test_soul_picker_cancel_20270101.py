#!/usr/bin/env python3
"""Run the real presenter + delegate with fake UIKit and a manual main queue.
No UIKit rendering/typecheck, real photos, App build or device claim.
"""
from pathlib import Path
import argparse,hashlib,json,shutil,subprocess,tempfile
ROOT=Path(__file__).resolve().parents[1]
VIEW='src/ios/Views/Settings/SoulSettingsView.swift';COMPAT='src/ios/iOS15Compat.swift'
def block(text, marker):
 assert text.count(marker)==1,marker
 a=text.index(marker);end=text.index('{',a);depth=1;end+=1
 while depth:
  if text[end]=='{':depth+=1
  elif text[end]=='}':depth-=1
  end+=1
 return text[a:end]
def main():
 p=argparse.ArgumentParser();p.add_argument('--evidence-dir',type=Path);args=p.parse_args()
 out=args.evidence_dir or Path(tempfile.mkdtemp(prefix='soul-picker-cancel-'));out.mkdir(parents=True,exist_ok=True)
 data={q:(ROOT/q).read_bytes() for q in [VIEW,COMPAT]};view,compat=[data[x].decode() for x in [VIEW,COMPAT]]
 presenter=block(compat,'enum UIKitPickerPresenter {')
 state=block(view,'struct SoulIconSelectionState {')
 delegate=block(view,'private final class SoulIconPhotoPicker:')
 checks=[]
 def check(n,b):checks.append({'name':n,'passed':bool(b),'kind':'source'})
 for marker,owner in [('    private func presentIconPhotoPicker()', 'iconPhotoPicker'),('    private func presentUserPhotoPicker()', 'userIconPhotoPicker')]:
  part=block(view,marker);check(owner+'_gates_presentation','[weak owner = '+owner+']' in part and 'owner?.isActive(picker) == true' in part)
 check('default_callers_remain_ungated','isRequestValid: @escaping () -> Bool = { true }' in presenter)
 check('all_four_retries_keep_same_gate',presenter.count('isRequestValid: isRequestValid)')==4)
 check('checks_at_queue_and_before_actual_present',presenter.count('guard isRequestValid() else { return }')==2)
 check('post_present_mount_check_is_cancelable','guard isRequestValid(), vc.presentingViewController != nil else { return }' in presenter)
 check('active_picker_and_generation_required','activePicker === picker && selection.isLoading' in delegate)
 fixture=(ROOT/'scripts/fixtures/soul_picker_cancel_20270101.swift').read_text()
 source=fixture.replace('// PRODUCTION_TYPES_HERE',presenter+'\n'+state+'\n'+delegate)
 assert source!=fixture
 swift=out/'PickerNative.swift';swift.write_text(source)
 compiler=shutil.which('swiftc');assert compiler,'No static-only runtime pass'
 command=[compiler,'-parse-as-library','-swift-version','5',str(swift),'-o',str(out/'picker-native')]
 compiled=subprocess.run(command,capture_output=True,text=True,timeout=100);(out/'build.log').write_text(compiled.stdout+compiled.stderr)
 result={'source':checks,'compile_returncode':compiled.returncode,'compile_command':command,'source_sha256':{k:hashlib.sha256(v).hexdigest() for k,v in data.items()},'limits':['Manual queue and fake UIKit/Photo provider only; real production presenter and delegate extracted unchanged.','Not Apple typecheck/rendering or real Photos callback/cancellation acceptance.']}
 if compiled.returncode==0:
  run=subprocess.run([str(out/'picker-native')],capture_output=True,text=True,timeout=30);(out/'run.log').write_text(run.stdout+run.stderr);result['run_returncode']=run.returncode
  if run.returncode==0:result['runtime']=json.loads(run.stdout)
 result['stable']={k:(ROOT/k).read_bytes()==v for k,v in data.items()}
 (out/'EVIDENCE.json').write_text(json.dumps(result,ensure_ascii=False,indent=2)+'\n')
 print(json.dumps(result,ensure_ascii=False,indent=2))
 assert all(x['passed'] for x in checks) and compiled.returncode==0 and result.get('run_returncode')==0 and all(result['stable'].values())
if __name__=='__main__':main()
