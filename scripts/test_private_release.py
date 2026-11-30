#!/usr/bin/env python3
"""Fake GitHub metadata/HTTP only; no credentials from environment and NO network."""
from pathlib import Path
import unittest,unittest.mock as mock,urllib.error,io,email.message
import app_release as p
class Response:
 def __init__(self):self.status=200;self.headers={'Content-Length':'100'}
 def __enter__(self):return self
 def __exit__(self,*a):pass
class Tests(unittest.TestCase):
 def host(self,private=True):
  h=p.GitHub();h.api=lambda path:{'id':1392495730,'full_name':p.REPOSITORY,'private':private}
  asset={'id':7,'name':'app.ipa','state':'uploaded','size':100,'digest':'sha256:'+'a'*64}
  h.release=lambda:{'assets':[asset,{'id':8,'name':'latest.json'}]}
  h.content=lambda a:b'private fixed manifest'
  return h,{'ipa':'app.ipa','size':100,'sha256':'a'*64}
 def test_private_manifest_readback_and_public_repo_rejected(self):
  h,_=self.host();self.assertEqual(h.public_manifest(),b'private fixed manifest')
  h,_=self.host(False)
  with self.assertRaises(ValueError):h.public_manifest()
 def test_private_binary_redirect_never_forwards_authorization(self):
  h,m=self.host();requests=[]
  class Opener:
   def open(self,req,timeout):
    requests.append(req)
    if len(requests)==1:
     headers=email.message.Message();headers['Location']='https://release-assets.githubusercontent.com/github-production-release-asset/1392495730/fixture?sig=synthetic&se=2099&spr=https'
     raise urllib.error.HTTPError(req.full_url,302,'redirect',headers,io.BytesIO())
    return Response()
  with mock.patch.dict(p.os.environ,{'GH_TOKEN':'synthetic-ci-fixture'},clear=True),mock.patch.object(p.urllib.request,'build_opener',return_value=Opener()):h.public_ipa(m)
  self.assertEqual(len(requests),2)
  self.assertEqual(requests[0].get_header('Authorization'),'Bearer synthetic-ci-fixture')
  self.assertIsNone(requests[1].get_header('Authorization'));self.assertIsNone(requests[1].get_header('Cookie'))
  self.assertTrue(requests[1].full_url.startswith('https://release-assets.githubusercontent.com/'))
 def test_untrusted_asset_redirect_stops_before_second_request(self):
  h,m=self.host();requests=[]
  class Opener:
   def open(self,req,timeout):
    requests.append(req);headers=email.message.Message();headers['Location']='https://evil.invalid/file?sig=synthetic&se=2099&spr=https'
    raise urllib.error.HTTPError(req.full_url,302,'redirect',headers,io.BytesIO())
  with mock.patch.dict(p.os.environ,{'GH_TOKEN':'synthetic-ci-fixture'},clear=True),mock.patch.object(p.urllib.request,'build_opener',return_value=Opener()):
   with self.assertRaises(ValueError):h.public_ipa(m)
  self.assertEqual(len(requests),1)
 def test_build_validation_guard_still_precedes_any_publish_network(self):
  s=Path(p.__file__).read_text();main=s.split('def main():',1)[1]
  self.assertLess(main.index('policy.authorize(a.action)'),main.index('host = GitHub()'))
if __name__=='__main__':unittest.main(verbosity=2)
