#!/usr/bin/env python3
"""Catalog semantics + byte-exact inverse + negative tamper tests.
No Apple compilation, phone UI, language-switching or feature-runtime proof.
"""
from pathlib import Path
import hashlib,json,re,unittest
from zh_hans_ui_20261231 import before_zh_hans_ui,CURRENT,PRIOR,DELTA
ROOT=Path(__file__).resolve().parents[1]
def sha(b):return hashlib.sha256(b.encode() if isinstance(b,str) else b).hexdigest()
def unique(pairs):
    d=dict(pairs)
    if len(d)!=len(pairs):raise ValueError('duplicate JSON key')
    return d
def signature(s):
    return sorted((int(p) if p else i,k) for i,(p,k) in enumerate(re.findall(r'%(?:(\d+)\$)?[-+ #0]*\d*(?:\.\d+)?(lld|llu|ld|lu|@|d|u|f|g|s|c)',s.replace('%%','')),1))
class ChineseCatalogTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        from zh_hans_ui_20261231 import AVATAR439, before_avatar439
        cls.live=(ROOT/'src/ios/Localizable.xcstrings').read_bytes()
        if sha(cls.live) != AVATAR439:
            raise AssertionError('unknown or incomplete 439 catalog')
        cls.raw=before_avatar439(cls.live)
        cls.old=before_zh_hans_ui(cls.live)
        cls.current=json.loads(cls.raw,object_pairs_hook=unique)
        cls.prior=json.loads(cls.old,object_pairs_hook=unique)
    def test_avatar_translation_layer(self):
        from zh_hans_ui_20261231 import before_avatar439
        expected = {
            'Your Picture': '你的头像', 'Change your picture': '更换你的头像',
            'Choose Your Picture…': '选择你的头像…', 'Remove Picture': '移除头像',
            'Shown beside your messages. Never sent to the model.': '显示在你发出的消息旁，不会发送给模型。',
        }
        start = self.live.index(b'    "Your Picture":')
        end = self.live.index(b'    "Mark as Read":')
        rows = json.loads(b'{' + self.live[start:end].rstrip()[:-1] + b'}', object_pairs_hook=unique)
        self.assertEqual(set(rows),set(expected))
        self.assertTrue(set(rows).isdisjoint(self.current['strings']))
        for key,value in expected.items():
            self.assertEqual(rows[key],{'localizations':{'zh-Hans':{'stringUnit':{'state':'translated','value':value}}}})
        self.assertEqual(before_avatar439(self.live.decode()), self.raw.decode())
        self.assertEqual(before_zh_hans_ui(self.raw), self.old)
    def test_avatar_and_unrelated_edits_not_accepted(self):
        from zh_hans_ui_20261231 import before_avatar439
        for old,new in [('你的头像','改变'),('Your Picture','Your Pic'),('Mark as Read','Read'),
                        ('"sourceLanguage": "en"','"sourceLanguage": "fr"')]:
            wrong=self.live.replace(old.encode(),new.encode(),1)
            self.assertNotEqual(wrong,self.live)
            self.assertEqual(before_avatar439(wrong),wrong)
            self.assertEqual(before_zh_hans_ui(wrong),wrong)
    def test_exact_inverse_and_no_source_key_changes(self):
        self.assertEqual(sha(self.raw),CURRENT);self.assertEqual(sha(self.old),PRIOR)
        self.assertEqual({k:v for k,v in self.current.items() if k!='strings'},
                         {k:v for k,v in self.prior.items() if k!='strings'})
        self.assertEqual(len(self.prior['strings']),2908)
        self.assertEqual(len(self.current['strings']),4889)
    def test_all_original_non_chinese_members_are_untouched(self):
        for key,before in self.prior['strings'].items():
            after=self.current['strings'][key]
            self.assertEqual({k:v for k,v in before.items() if k!='localizations'},
                             {k:v for k,v in after.items() if k!='localizations'},key)
            self.assertEqual({k:v for k,v in before.get('localizations',{}).items() if k!='zh-Hans'},
                             {k:v for k,v in after.get('localizations',{}).items() if k!='zh-Hans'},key)
    def test_added_chinese_and_format_signatures(self):
        changed=0
        for key,after in self.current['strings'].items():
            before=self.prior['strings'].get(key,{})
            if before.get('localizations',{}).get('zh-Hans')==after.get('localizations',{}).get('zh-Hans'):continue
            changed+=1
            unit=after['localizations']['zh-Hans']['stringUnit']
            self.assertEqual(unit['state'],'translated',key)
            self.assertRegex(unit['value'],r'[\u3400-\u9fff]',key)
            en=after['localizations'].get('en',{}).get('stringUnit',{}).get('value',key)
            self.assertEqual(signature(en),signature(unit['value']),key)
        self.assertEqual(changed,1997)
    def test_reported_settings_and_speed_keys(self):
        expected={'Screen Saver':'屏幕保护','Standard':'标准','Fast':'快速','Ultrafast':'超快',
          'Auto Context Compression Settings':'自动压缩设置','Recent / Unread':'最近会话／未读'}
        for key,zh in expected.items():self.assertEqual(self.current['strings'][key]['localizations']['zh-Hans']['stringUnit']['value'],zh)
        key='Ask before stopping the current reply when no sub agents or scheduled tasks are running. Long-press the Stop button to switch this option quickly.'
        self.assertIn('停止当前回复前先询问',self.current['strings'][key]['localizations']['zh-Hans']['stringUnit']['value'])
    def test_unknown_source_or_locale_mutations_are_not_projected(self):
        source=self.raw
        variants=[source+b'\n',b' '+source,source[1:],source.replace(b'\n',b'\r\n'),
          source.replace('屏幕保护'.encode(),'屏幕设置'.encode(),1),
          source.replace(b'"sourceLanguage": "en"',b'"sourceLanguage": "fr"',1),
          source.replace(b'"Speed"',b'"Wrong speed"',1),
          source.replace(b'"version": "1.0"',b'"version": "2.0"',1)]
        for wrong in variants:
            self.assertNotEqual(wrong,source)
            self.assertEqual(before_zh_hans_ui(wrong),wrong)
            self.assertNotEqual(sha(before_zh_hans_ui(wrong)),PRIOR)
        self.assertEqual(before_zh_hans_ui(self.old),self.old)
if __name__=='__main__':unittest.main(verbosity=2)
