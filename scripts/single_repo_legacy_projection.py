"""Exact reviewed inverse for historical-only tests, NEVER current-runtime proof.
New public updater/workflow tests cover shipping code; these inverse locks retain
all old assertions without accepting unrelated drift or arbitrary replacements.
"""
from pathlib import Path
import hashlib,json
ROOT=Path(__file__).resolve().parents[1]
FIXTURE=ROOT/'scripts/fixtures/single_repo435_projection.json'
BASE_SHA={
 'src/ios/Views/Settings/AboutView.swift':'e9c599d6ded2e805d603424892d29b5fe7f7a18a13f2c8399c9adfc98f67c98b',
 '.github/workflows/openminis-app.yml':'fc2d488268f50c173dca81cbae2eafe53016e4ee887f125752f2bc8d72cf7c96',
 '.github/workflows/openminis-cloud-release.yml':'937e250e772bb7dc167cef77c8822d6a5a7ac5e383758f20185b9b646e96ca04'}
CURRENT_PATH={n:n for n in BASE_SHA}
CURRENT_PATH['.github/workflows/openminis-cloud-release.yml']='.github/archived-workflows/openminis-cloud-release.yml.disabled'

def sha(raw):return hashlib.sha256(raw).hexdigest()

def historical_bytes(path):
    path=Path(path)
    relative=path.resolve().relative_to(ROOT.resolve()).as_posix()
    fixture=json.loads(FIXTURE.read_text())
    if fixture.get('schema')!=1 or fixture.get('base')!='9960eff8ca12f7f2616ea4b1ad77533824eb1960':
        raise ValueError('unreviewed single-repo legacy projection identity')
    if relative not in BASE_SHA or set(fixture.get('files',{}))!=set(BASE_SHA):
        raise ValueError('unknown historical projection path set')
    row=fixture['files'][relative]
    if row['base_sha256']!=BASE_SHA[relative] or row.get('current_path',relative)!=CURRENT_PATH[relative]:
        raise ValueError('historical base/path is not reviewed')
    current=ROOT/CURRENT_PATH[relative]
    if current.is_symlink() or not current.is_file():raise ValueError('historical projection input missing/unsafe')
    raw=current.read_bytes()
    if relative == '.github/workflows/openminis-app.yml':
        from priority_six436_projection import reviewed435_workflow
        raw = reviewed435_workflow(raw)
    if sha(raw)!=row['current_sha256']:raise ValueError('unreviewed shipping change before historical inverse: '+relative)
    for edit in reversed(row['edits']):
        start,end=edit['start'],edit['end'];new=edit['new'].encode();old=edit['old'].encode()
        if raw[start:end]!=new:raise ValueError('historical inverse exact span mismatch')
        raw=raw[:start]+old+raw[end:]
    if sha(raw)!=row['base_sha256']:raise ValueError('historical inverse differs from verified base')
    return raw

def historical_text(path):return historical_bytes(path).decode()

def projection_inventory():
    f=json.loads(FIXTURE.read_text())
    return {name:{'base_sha256':row['base_sha256'],'current_sha256':row['current_sha256'],
                  'edits':len(row['edits']),'bytes_restored':len(historical_bytes(ROOT/name))}
            for name,row in f['files'].items()}
