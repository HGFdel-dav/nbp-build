"""Host acceptance: call the SAME C archive entry compiled into Minis, not ZipFile.extract.
usage: python3 scripts/test_pet_website_zip.py REAL.zip OUTPUT_DIRECTORY
"""
import ctypes as C, hashlib, io, json, subprocess, sys, tempfile, zipfile
from pathlib import Path
from PIL import Image, ImageDraw

sha=lambda b:hashlib.sha256(b).hexdigest()
BASE=Path(__file__).resolve().parents[1]; src=Path(sys.argv[1]); out=Path(sys.argv[2]); out.mkdir(parents=True,exist_ok=True)

def archive(entries, method=zipfile.ZIP_DEFLATED):
    stream=io.BytesIO()
    with zipfile.ZipFile(stream,'w') as z:
        for n,b in entries:
            e=n if isinstance(n,zipfile.ZipInfo) else zipfile.ZipInfo(n); e.compress_type=method; z.writestr(e,b)
    return stream.getvalue()

def owl():
    im=Image.new('RGBA',(64,64)); pen=ImageDraw.Draw(im)
    pen.polygon([(5,5),(25,13),(39,13),(59,5),(56,43),(46,59),(17,59),(7,43)],fill='#954412');pen.ellipse((11,17,30,36),fill='white');pen.ellipse((34,17,53,36),fill='white');pen.ellipse((19,22,26,30),fill='black');pen.ellipse((37,22,44,30),fill='black');pen.polygon([(27,34),(37,34),(32,43)],fill='gold');png=io.BytesIO();im.save(png,format='PNG')
    model=dict(parts=[dict(id='body',tex='owl',z=1,box=[48,40,160,160])],outfits=[dict(id='night')],units=dict(S=1,X0=0,FEET=0),feat=dict(sprites={}),schemes=[])
    return [('originals/model.json',json.dumps(model).encode()),('originals/figure.json',b'{"id":"ember-owl","name":{"en":"Ember Owl"}}'),('live/model.json',b'{}'),('originals/tex/owl.png',png.getvalue())]

def reference(files):
    model=json.loads(files['originals/model.json']); fig=json.loads(files['originals/figure.json']); sheet=Image.new('RGBA',(560,560)); tiles=[]
    for i,o in enumerate(model['outfits']):
        cell=Image.new('RGBA',(280,280)); layers=[]
        for p in o.get('parts',model['parts']):
            if '_sit' not in p['id']: layers.append((p['z'],p.get('src','tex/'+p['tex']+'.png'),p['box']))
        for k in ('happy_eyeL','happy_eyeR','happy_mouth'):
            if k in model['feat']['sprites']:
                x,y,r,b=model['feat']['sprites'][k]; u=model['units']; s=u['S']; layers.append((9,'feat/'+k+'.png',[128+(x-u['X0'])*s,256+(y-u['FEET'])*s,(r-x)*s,(b-y)*s]))
        for _,name,(x,y,w,h) in sorted(layers,key=lambda row:row[0]):
            im=Image.open(io.BytesIO(files['originals/'+name])).convert('RGBA').resize((round(w),round(h)),Image.Resampling.LANCZOS);cell.alpha_composite(im,(round(x+12),round(y+8)))
        assert cell.getbbox();tiles.append(sha(cell.tobytes()));sheet.paste(cell,(i%2*280,i//2*280))
    assert len(set(tiles))==len(tiles);sheet.save(out/(fig['id']+'.png'));return fig['id'],fig['name'].get('zh') or fig['name']['en'],len(tiles),sha(sheet.tobytes())

with tempfile.TemporaryDirectory() as t:
    so=Path(t)/'visit.so';subprocess.run(['cc','-shared','-fPIC','-O0',str(BASE/'src/ios/Agent/Chat/MSPetZip.c'),'-o',str(so)],check=True)
    callback=C.CFUNCTYPE(C.c_int,C.c_void_p,C.c_char_p,C.c_void_p,C.c_size_t);visit=C.CDLL(str(so)).MSPetVisitZip;visit.argtypes=[C.c_void_p,C.c_size_t,callback,C.c_void_p];visit.restype=C.c_int
    def read(b,ok=True):
        files={}
        def sink(_,n,p,s):files[n.decode()]=C.string_at(p,s);return 1
        assert bool(visit(b,len(b),callback(sink),None))==ok;return files
    real=src.read_bytes();assert sha(real)=='ac63c7153a7c8caf00a7ce88ff598f8a72795487370bbc19096a6b6d43c8e8cd';a=read(real);assert len(a)==497
    with zipfile.ZipFile(src) as z:assert all(z.read(n)==b for n,b in a.items())
    repack=archive(sorted(a.items(),reverse=True));assert real!=repack and read(repack)==a
    second=archive(owl());other=read(second);assert other==dict(owl());r=reference(a);q=reference(other);assert r[:3]==('whale','DeepSeek 大肥鱼',4) and q[:3]==('ember-owl','Ember Owl',1) and r[-1]!=q[-1]
    for name,b in [('pet-release',real),('pet-repack',repack),('pet-owl',second)]: (out/(name+'.zip')).write_bytes(b);print(name,len(b),sha(b))
    print('role / title / tiles / Pillow atlas pixel SHA256:',r,q)
    def reject(entries):read(archive(owl()+entries),False)
    for name in ('originals/../no.png','/originals/no.png','originals//no.png','originals/no\\no.png','originals/%2e.png','originals/main.js','originals/foo.html','originals/tex/OWL.png','originals/'+('a'*257)+'.png'): reject([(name,b'x')])
    sym=zipfile.ZipInfo('originals/link.png');sym.external_attr=0o120777<<16;reject([(sym,b'target')]);reject([('originals/large.png',b'0'*(4*1024*1024+1))]);reject([('originals/z%d.png'%i,b'x') for i in range(510)]);reject([('originals/z%d.png'%i,b'x'*(4*1024*1024)) for i in range(8)])
    stored=bytearray(archive(owl(),zipfile.ZIP_STORED));stored[stored.index(b'ember-owl')]=ord('X');read(bytes(stored),False);read(second[:-12],False)
    print('PASS: actual C reader; 497 original payloads == 497 repacked; independent owl; 15 archive refusal cases. Reference compositing is not UIKit.')
    # Model-level failures: archive bytes can be valid while model references are invalid.
    base=dict(owl()); model=json.loads(base['originals/model.json']);model['parts'][0]['src']='../tex/owl.png'
    for name,files in [('pet-extra',{**base,'originals/tex/unused.png':base['originals/tex/owl.png']}),('pet-badsrc',{**base,'originals/model.json':json.dumps(model).encode()}),('pet-badpng',{**base,'originals/tex/owl.png':b'not an image'}),('pet-missing',{k:v for k,v in base.items() if not k.endswith('owl.png')})]:
        (out/(name+'.zip')).write_bytes(archive(files.items()))
