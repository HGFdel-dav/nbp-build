"""OFFLINE ONLY: synthetic PATs/ZIP/HTTP, no real grants, signatures or cloud."""
from pathlib import Path
import contextlib,http.client,io,json,socket,tempfile,unittest
from unittest.mock import patch
import cm406_private_delivery as d
import test_cm406_private_delivery as old
CLASSIC='ghp_'+'A'*36
FINE='github_pat_'+'B'*22+'_'+'C'*59
INVALID=[None,'',0,False,{},[],b'ghp_bytes','ghp_','github_pat_','legacy-unknown','gho_'+'D'*36,'ghu_'+'D'*36,'ghs_'+'D'*36,'ghr_'+'D'*36,'Bearer '+CLASSIC,CLASSIC+' ', ' '+CLASSIC,CLASSIC+'\r\nX-Test: value',CLASSIC+'\n',CLASSIC+'\x00',CLASSIC+'\t',CLASSIC+'é','https://other.invalid/'+CLASSIC,'ghp_'+'A'*4097]

class ClassicDeliveryTests(old.DeliveryTests):
 """Run every original16 receipt/route/draft/failure regression with classic PAT."""
 def setUp(self):
  p=patch.object(old,'TOKEN',CLASSIC);p.start();self.addCleanup(p.stop);super().setUp()

class PersonalAccessTokenCompatibility(unittest.TestCase):
 def test_both_personal_PAT_types_are_syntax_supported_not_grant_proof(self):
  for token in [CLASSIC,FINE,old.TOKEN]:
   with self.subTest(kind='synthetic-personal-PAT'):
    self.assertTrue(d.supported_personal_access_token(token));self.assertEqual(d.GitHub(token).token,token)
 def test_unknown_token_types_and_header_injection_are_rejected(self):
  for i,token in enumerate(INVALID):
   with self.subTest(case=i):
    self.assertFalse(d.supported_personal_access_token(token))
    with self.assertRaises(d.Stop):d.GitHub(token)
 def test_invalid_pat_stops_before_metadata_or_any_transport_without_fallback(self):
  with patch.object(d,'small',side_effect=AssertionError('metadata read')),patch.object(http.client,'HTTPSConnection',side_effect=AssertionError('network')):
   for i,token in enumerate(INVALID):
    out,err=io.StringIO(),io.StringIO()
    with self.subTest(case=i),contextlib.redirect_stdout(out),contextlib.redirect_stderr(err):
     status=d.cli(['check'],Path('/not-a-checkout'),{d.SECRET:token,'GITHUB_TOKEN':CLASSIC,'GH_TOKEN':FINE})
    self.assertEqual(status,1);self.assertEqual(out.getvalue(),'');self.assertTrue(err.getvalue().startswith('STOP: '))
    if isinstance(token,str) and token:self.assertNotIn(token,err.getvalue())
 def test_syntax_supported_but_unauthorized_PAT_does_not_bypass_server(self):
  for token in [CLASSIC,FINE]:
   case=old.DeliveryTests();case.setUp()
   try:
    case.env[d.SECRET]=token
    case.peer.filter=lambda m,p,s,o:(401,{'message':'unauthorized'})
    with patch.object(old,'TOKEN',token):text=case.invoke('check')
    self.assertIn('HTTP 401',text);self.assertFalse(case.posts());self.assertEqual(len(case.peer.calls),1)
   finally:case.doCleanups()
 def test_syntax_supported_PAT_with_scope_denied_stops_at_first_response(self):
  for token in [CLASSIC,FINE]:
   case=old.DeliveryTests();case.setUp()
   try:
    case.env[d.SECRET]=token
    case.peer.filter=lambda m,p,s,o:(403,{'message':'denied'})
    with patch.object(old,'TOKEN',token):text=case.invoke()
    self.assertIn('HTTP 403',text);self.assertFalse(case.posts());self.assertEqual(len(case.peer.calls),1)
   finally:case.doCleanups()
 def test_cancel_before_or_during_draft_never_replays_request(self):
  for token in [CLASSIC,FINE]:
   for point in [d.BASE,d.RELEASES,d.RELEASES+'/75/assets?name='+d.IPA]:
    case=old.DeliveryTests();case.setUp()
    try:
     case.env[d.SECRET]=token
     def cancel(m,p,s,o):
      if p==point:raise KeyboardInterrupt('synthetic cancellation')
      return s,o
     case.peer.filter=cancel
     with patch.object(old,'TOKEN',token),self.assertRaises(KeyboardInterrupt):case.invoke()
     self.assertEqual(sum(path==point for _,_,path in case.peer.calls),1)
     self.assertEqual(case.peer.calls[-1][2],point)
    finally:case.doCleanups()
 def test_readable_repo_but_draft_or_asset_POST_denied_never_retries(self):
  for token in [CLASSIC,FINE]:
   for point in [d.RELEASES,d.RELEASES+'/75/assets?name='+d.IPA]:
    case=old.DeliveryTests();case.setUp()
    try:
     case.env[d.SECRET]=token
     case.peer.filter=lambda m,p,s,o:(403,{'message':'write denied'}) if p==point else (s,o)
     with patch.object(old,'TOKEN',token):text=case.invoke()
     self.assertIn('HTTP 403',text)
     self.assertEqual(sum(path==point for _,_,path in case.peer.calls),1)
     self.assertEqual(case.peer.calls[-1][2],point)
     self.assertEqual(case.posts(),[d.RELEASES] if point==d.RELEASES else [d.RELEASES,point])
    finally:case.doCleanups()
 def test_cancelled_partial_draft_blocks_later_invocation_without_writes(self):
  for token in [CLASSIC,FINE]:
   for point in [d.RELEASES,d.RELEASES+'/75/assets?name='+d.IPA]:
    case=old.DeliveryTests();case.setUp()
    try:
     case.env[d.SECRET]=token
     def cancel(m,p,s,o):
      if p==point:raise KeyboardInterrupt('synthetic cancellation after server side effect')
      return s,o
     case.peer.filter=cancel
     with patch.object(old,'TOKEN',token),self.assertRaises(KeyboardInterrupt):case.invoke()
     self.assertIsNotNone(case.peer.release)
     before_release=old.copy.deepcopy(case.peer.release);before_assets=old.copy.deepcopy(case.peer.by_id)
     case.peer.calls.clear();case.peer.filter=lambda m,p,s,o:(s,o)
     with patch.object(old,'TOKEN',token):text=case.invoke()
     self.assertIn('release exists',text);self.assertFalse(case.posts())
     self.assertEqual(case.peer.release,before_release);self.assertEqual(case.peer.by_id,before_assets)
    finally:case.doCleanups()
 def test_context_or_bad_IPA_still_blocks_classic_PAT_before_any_write(self):
  case=old.DeliveryTests();case.setUp()
  try:
   case.env[d.SECRET]=CLASSIC;case.env[d.APPROVAL]='publish-407-beta-latest:'+old.SHA
   with patch.object(old,'TOKEN',CLASSIC):case.invoke()
   self.assertFalse(case.peer.calls)
   case.env[d.APPROVAL]='static-only:'+old.SHA
   (case.root/d.RECEIPT).write_text('{}')
   with patch.object(old,'TOKEN',CLASSIC):case.invoke()
   self.assertFalse(case.posts())
  finally:case.doCleanups()

if __name__=='__main__':unittest.main(verbosity=2)
