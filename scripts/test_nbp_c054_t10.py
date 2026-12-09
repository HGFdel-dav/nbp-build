"""Fixed t10 diagnostics only: original assertions and local HTTP peer retained."""
import contextlib
import copy
import inspect
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import textwrap
import unittest
from unittest.mock import patch

import nbp_c054_result as observer
import nbp_c054_trace as protocol
import nbp_evidence_note as note
import test_cm406_private_delivery as original
from test_nbp_c054_trace import journal, marker, EMPTY
from nbp_early_diagnostic import EarlyTrace

METHOD=protocol.CASE_METHODS[9]
VERSION=[3,12,16,3,0]
CANARY='PRIVATE_CANARY_NOT_EXPORTED'


def observed():
    lines=[]
    case=original.DeliveryTests(METHOD)
    result=observer.runner_class(original.DeliveryTests,1,lines.append,VERSION)(
        stream=io.StringIO()).run(unittest.TestSuite([case]))
    return result,lines,case


def parsed(lines,code=0):
    trace=protocol.C054Trace()
    for line in lines:trace.feed(line.rstrip('\n'))
    return trace.summary(journal(end=code))


def mutant(number):
    # Deliberately fail one original count assertion in a memory-only test copy.
    source=textwrap.dedent(inspect.getsource(getattr(original.DeliveryTests,METHOD)))
    source=source.replace('self.assertEqual(calls.count(path), 1)',
        f'self.assertEqual(calls.count(path) + int(number == {number}), 1)')
    scope=dict(vars(original));exec(compile(source,'<fixed-t10-mutant>','exec'),scope)
    return patch.object(original.DeliveryTests,METHOD,scope[METHOD])


class T10Tests(unittest.TestCase):
    def test_original_eight_and_plain_output_peer_calls_are_equal(self):
        snapshots=[]
        route=original.Peer.route
        def recording(peer,method,path,body):
            snapshots.append((method,path))
            return route(peer,method,path,body)
        plain=io.StringIO()
        with patch.object(original.Peer,'route',recording):
            a=unittest.TextTestRunner(stream=plain).run(unittest.TestSuite([original.DeliveryTests(METHOD)]))
        calls=list(snapshots);snapshots.clear();lines=[];private=io.StringIO()
        sentinel=sys.gettrace()
        with patch.object(original.Peer,'route',recording):
            b=observer.runner_class(original.DeliveryTests,1,lines.append,VERSION)(stream=private).run(unittest.TestSuite([original.DeliveryTests(METHOD)]))
        self.assertIs(sys.gettrace(),sentinel)
        self.assertTrue(a.wasSuccessful() and b.wasSuccessful());self.assertEqual(calls,snapshots)
        # Runner elapsed-time line differs naturally; status/dots are unchanged.
        self.assertEqual(plain.getvalue().splitlines()[0],private.getvalue().splitlines()[0])
        self.assertEqual(plain.getvalue().splitlines()[-1],private.getvalue().splitlines()[-1])
        value=parsed(lines);self.assertEqual(value['schema'],2)
        rows=value['t10']['cases'];self.assertEqual(len(rows),8)
        self.assertEqual([r['id'] for r in rows],[f'{n:02d}' for n in range(1,9)])
        self.assertEqual([r['n'] for r in rows],[1,1,1,7,7,11,11,11])
        self.assertEqual([r['redirect'] for r in rows],[False,False,True,True,False,True,False,False])
        self.assertTrue(all(r['m']==1 and r['last'] and r['at']=='done' and r['rc']==1 and r['kind']=='none' for r in rows))
        for poison in (original.TOKEN,original.POISON,CANARY,'/repos/'):
            self.assertNotIn(poison,''.join(lines))

    def test_all_eight_intentional_failures_keep_real_process_exit_one(self):
        for number in range(1,9):
            with self.subTest(number=number):
                proc=subprocess.run([sys.executable,'-B',__file__,'--mutant',str(number)],
                    stdout=subprocess.PIPE,stderr=subprocess.PIPE,timeout=120,env=dict(os.environ))
                self.assertEqual(proc.returncode,1);self.assertEqual(proc.stderr,b'')
                value=parsed(proc.stdout.decode('ascii').splitlines(),1)
                self.assertEqual(value['exit_code'],1)
                rows=value['t10']['cases'];self.assertEqual(len(rows),8)
                self.assertEqual([r['id'] for r in rows if r['kind']!='none'],[f'{number:02d}'])
                self.assertEqual(rows[number-1]['at'],'count');self.assertEqual(rows[number-1]['kind'],'assertion')

    def test_invoke_original_assertions_are_individually_identified(self):
        for at in ('token','poison','status','stdout','stop'):
            with self.subTest(at=at):
                def cli(*args,**kw):
                    text='STOP: fixture'
                    if at=='token':text+=original.TOKEN
                    if at=='poison':text+=original.POISON
                    if at=='stop':text='fixture'
                    print(text,file=sys.stdout if at=='stdout' else sys.stderr)
                    return 0 if at=='status' else 1
                with patch.object(original.d,'cli',cli):result,lines,_=observed()
                self.assertFalse(result.wasSuccessful());self.assertEqual(len(result.failures),8)
                rows=parsed(lines,1)['t10']['cases']
                self.assertTrue(all(r['at']==at and r['kind']=='assertion' for r in rows))
                for secret in (original.TOKEN,original.POISON):self.assertNotIn(secret,''.join(lines))

    def test_original_three_t10_assertions_keep_failure(self):
        invoke=original.DeliveryTests.invoke
        for at in ('redirect','count','last'):
            with self.subTest(at=at):
                def replaced(case,*args,**kw):
                    text=invoke(case,*args,**kw)
                    if at=='redirect':return 'STOP: fixture'
                    if at=='count':case.peer.calls.append(case.peer.calls[-1])
                    else:case.peer.calls.append(('fixture','GET','fixture'))
                    return text
                with patch.object(original.DeliveryTests,'invoke',replaced):result,lines,_=observed()
                self.assertFalse(result.wasSuccessful())
                rows=parsed(lines,1)['t10']['cases']
                failed=[r for r in rows if r['kind']!='none']
                self.assertEqual(len(failed),3 if at=='redirect' else 8)
                self.assertTrue(all(r['at']==at and r['kind']=='assertion' for r in failed))
                if at=='count':self.assertTrue(all(r['m']==2 for r in rows))
                if at=='last':self.assertTrue(all(not r['last'] for r in rows))

    def test_cli_generalization_is_not_misreported_as_underlying_capture(self):
        # Deliberately NO sys.settrace: only the later real assertion is known.
        for cls in (ValueError,AssertionError,TimeoutError):
            with self.subTest(kind=cls.__name__):
                with patch.object(original.d.GitHub,'request',side_effect=cls(CANARY)):
                    result,lines,_=observed()
                self.assertFalse(result.wasSuccessful())
                rows=parsed(lines,1)['t10']['cases']
                self.assertEqual(len(rows),8)
                self.assertTrue(all(r['kind']=='assertion' and r['rc']==1 and r['n']==0 and r['m']==0 for r in rows))
                self.assertEqual([r['at'] for r in rows],['count','count','redirect','redirect','count','redirect','count','count'])
                self.assertNotIn(CANARY,''.join(lines));self.assertNotIn(cls.__name__,''.join(lines))

    def test_failfast_preserves_partial_subcases_and_exit_one(self):
        lines=[]
        with mutant(3):
            result=observer.runner_class(original.DeliveryTests,1,lines.append,VERSION)(stream=io.StringIO(),failfast=True).run(unittest.TestSuite([original.DeliveryTests(METHOD)]))
        self.assertFalse(result.wasSuccessful())
        value=parsed(lines,1);self.assertEqual(value['exit_code'],1)
        self.assertEqual(len(value['t10']['cases']),3)
        self.assertEqual(value['t10']['cases'][-1]['at'],'count')

    def test_bad_observation_cannot_leak_or_change_real_failure(self):
        point=original.t10_point
        def corrupt(case,at=None,**values):
            point(case,CANARY)
            point(case,at,**values)
        with mutant(1),patch.object(original,'t10_point',corrupt):
            result,lines,_=observed()
        self.assertFalse(result.wasSuccessful());self.assertEqual(parsed(lines,1),EMPTY)
        self.assertNotIn(CANARY,''.join(lines))

    def test_cancel_and_writer_failure_never_pass_or_leave_observer(self):
        case=original.DeliveryTests(METHOD);lines=[];prior=sys.gettrace()
        try:
            with patch.object(original.d,'cli',side_effect=KeyboardInterrupt(CANARY)):
                with self.assertRaises(KeyboardInterrupt):
                    observer.runner_class(original.DeliveryTests,1,lines.append,VERSION)(stream=io.StringIO()).run(unittest.TestSuite([case]))
        finally:
            case.doCleanups()  # Fixture cleanup only, not a cancelled runner retry.
        self.assertIs(sys.gettrace(),prior);self.assertFalse(hasattr(case,'_nbp_c054_record'))
        self.assertFalse(any('event=finish' in line for line in lines))
        value=parsed(lines,None);self.assertIsNone(value['exit_code'])
        self.assertEqual(value['t10']['cases'][0]['kind'],'cancelled')
        self.assertNotIn(CANARY,''.join(lines))
        def broken(_):raise OSError(CANARY)
        with mutant(3):
            result=observer.runner_class(original.DeliveryTests,1,broken,VERSION)(stream=io.StringIO()).run(unittest.TestSuite([original.DeliveryTests(METHOD)]))
        self.assertFalse(result.wasSuccessful())


class LateWriterTests(unittest.TestCase):
    def owner(self, failure=False, cancel=False):
        def body(case):
            for number in range(1,9):
                with observer.t10_scope(case,number):
                    observer.t10_point(case,'invoke',rc=1,n=1,m=1,last=True,redirect=number in (3,4,6))
                    if cancel:raise KeyboardInterrupt(CANARY)
                    if failure:case.assertTrue(False)
        return type('FixedOwner',(unittest.TestCase,),{METHOD:body})

    def test_late_writer_errors_preserve_success_or_failure_and_partial(self):
        for event in ('t10end','result','finish'):
            for failure in (False,True):
                with self.subTest(event=event,failure=failure):
                    lines=[];owner=self.owner(failure=failure);case=owner(METHOD)
                    def writer(line):
                        if 'event='+event+' ' in line:raise OSError(CANARY)
                        lines.append(line)
                    result=observer.runner_class(owner,1,writer,VERSION)(stream=io.StringIO()).run(unittest.TestSuite([case]))
                    self.assertEqual(result.wasSuccessful(),not failure)
                    self.assertFalse(hasattr(case,'_nbp_c054_record'))
                    value=parsed(lines,int(failure));self.assertEqual(value['coverage'],'partial');self.assertIsNone(value['exit_code'])
                    self.assertNotIn(CANARY,''.join(lines))

    def test_cancel_unwind_writer_failure_preserves_cancel_and_no_finish(self):
        lines=[];owner=self.owner(cancel=True);case=owner(METHOD)
        def writer(line):
            if 'event=t10end ' in line:raise OSError(CANARY)
            lines.append(line)
        with self.assertRaises(KeyboardInterrupt):
            observer.runner_class(owner,1,writer,VERSION)(stream=io.StringIO()).run(unittest.TestSuite([case]))
        self.assertFalse(hasattr(case,'_nbp_c054_record'))
        self.assertFalse(any('event=finish' in line for line in lines))
        self.assertIsNone(parsed(lines,None)['exit_code']);self.assertNotIn(CANARY,''.join(lines))

    def test_truncated_late_marker_never_claims_valid_complete(self):
        lines=[];owner=self.owner();case=owner(METHOD)
        def writer(line):lines.append(line[:30] if 'event=t10end ' in line else line)
        result=observer.runner_class(owner,1,writer,VERSION)(stream=io.StringIO()).run(unittest.TestSuite([case]))
        self.assertTrue(result.wasSuccessful());self.assertEqual(parsed(lines),EMPTY)


class ProtocolTests(unittest.TestCase):
    def rows(self):
        rows=[marker('runtime python=3.15.2.3.0'),marker('start test=t10')]
        for n in range(1,9):
            rows += [marker(f't10begin case={n:02d}'),marker(f't10end case={n:02d} at=done kind=none rc=1 n=1 m=1 last=1 redirect={int(n in (3,4,6))}')]
        return rows+[marker('result test=t10 outcome=pass kind=none'),marker('finish count=1 exit=0')]

    def test_partial_and_ticket_exit_binding(self):
        rows=self.rows();self.assertEqual(parsed(rows)['schema'],2)
        for end in (None,1,130,-9):
            value=parsed(rows[:3],end)
            self.assertEqual(value['coverage'],'partial');self.assertIsNone(value['exit_code'])
            self.assertEqual(value['t10'],{'cases':[],'active':'01'})
        self.assertEqual(parsed(rows,1),EMPTY)
        trace=protocol.C054Trace()
        for line in rows:trace.feed(line)
        self.assertEqual(trace.summary(journal(ticket=2)),EMPTY)
        self.assertEqual(parsed(rows[:-1])['coverage'],'partial')

    def test_bad_extra_duplicate_order_truncation_and_canary_poison(self):
        rows=self.rows()
        variants=[rows[:3]+[rows[2]]+rows[3:],rows[:3]+rows[5:],
                  rows[:2]+[rows[3]]+rows[4:],rows[:4]+[rows[3]]+rows[4:],
                  rows[:2]+rows[4:6]+rows[2:4]+rows[6:],
                  rows[:3]+rows[-2:],rows+[rows[2]],
                  [line.replace('ticket=1','ticket=2') if 't10' in line and 'case=' in line else line for line in rows]]
        for bad in (' rc=256',' n=64',' m=2',' last=2',' at='+CANARY,' kind=ValueError',
                    ' case=09',' rc=01',' n=-1',' kind=none extra='+CANARY,
                    ' redirect=true',' at=done\u200b'):
            key=bad.strip().split('=')[0]
            parts=rows[3].split();badline=' '.join(p for p in parts if not p.startswith(key+'='))+bad
            variants.append(rows[:3]+[badline]+rows[4:])
        variants.extend([rows[:3]+[rows[3][:-1]]+rows[4:],rows[:3]+[rows[3]+' '+CANARY]+rows[4:]])
        for sequence in variants:
            with self.subTest(index=variants.index(sequence)):
                parser=protocol.C054Trace()
                for line in sequence:parser.feed(line)
                self.assertEqual(parser.summary(journal()),EMPTY)
                self.assertNotIn(CANARY,repr(vars(parser)))

    def test_structural_invalid_types_and_pass_contradictions(self):
        value=parsed(self.rows());self.assertTrue(protocol.validate_c054(value))
        for key,bad in [('rc',True),('n',64),('m',2),('last',1),('redirect','false'),
                        ('id','09'),('at',CANARY),('kind','ValueError')]:
            clone=copy.deepcopy(value);clone['t10']['cases'][0][key]=bad
            self.assertFalse(protocol.validate_c054(clone))
        for bad in (None,{},[],{'cases':[],'active':None}, {'cases':[],'active':'01'},
                    dict(value['t10'],extra=CANARY)):
            clone=copy.deepcopy(value);clone['t10']=bad
            self.assertFalse(protocol.validate_c054(clone))
        clone=copy.deepcopy(value);clone['t10']['cases'][0].update(at='count',kind='assertion')
        self.assertFalse(protocol.validate_c054(clone))

    def test_note_four_legacy_roundtrip_and_bounded_size(self):
        rows=self.rows()
        # Real full16 shape, maximum valid numeric widths; no summary expansion.
        value=parsed(rows)
        value['cases']=[dict(id=identifier,outcome='pass',kind='none') for identifier in protocol.CASE_IDS]
        value['coverage']='complete';value['ticket']=4095;value['python']=[99,999,999,2,999]
        for row in value['t10']['cases']:row['n']=63
        command={'coverage':'complete','state':'no_failure_recorded','command_id':None,'ticket':None,'returncode':None}
        body=note.render('failed',None,EarlyTrace().summary(),command,value)
        self.assertEqual(note.validate_body(body)['schema'],4);self.assertLessEqual(len(body.encode('ascii')),4096)
        for state in ('cancelled','timeout'):
            self.assertEqual(note.validate_body(note.render(state,None,EarlyTrace().summary(),command,value))['build_status'],state)
        for schema in (1,2,3):
            old=copy.deepcopy(value);old.pop('t10');old['schema']=1
            text=note.render('failed',None,EarlyTrace().summary(),command if schema>=2 else None,old if schema==3 else None)
            self.assertEqual(note.validate_body(text)['schema'],schema)
        with self.assertRaises(note.Invalid):note.validate_body(body.replace('"schema":4','"schema":3'))
        for bad in (body.replace('"m":1','"m":1,"m":1',1),body.replace('"done"','"'+CANARY+'"',1)):
            with self.assertRaises(note.Invalid):note.validate_body(bad)

    def test_actual_receipt_and_sticky_private_redaction(self):
        import test_nbp_c054_result as integration
        helper=integration.IntegrationTests();case=helper.fixture()
        try:
            receipt,body=helper.deliver(case,self.rows(),0)
            self.assertEqual(body['schema'],4)
            self.assertEqual(body['c054'],receipt['c054_diagnostics'])
            self.assertEqual(receipt['diagnostics']['testcase_coverage'],'c054_only')
            self.assertEqual(len(body['c054']['t10']['cases']),8)
            self.assertNotIn(b'NBP_C054',case.server.payloads['build.log'])
            for payload in case.server.payloads.values():
                self.assertNotIn(original.TOKEN.encode(),payload);self.assertNotIn(b'SECRET_CANARY',payload)
        finally:helper.doCleanups()


if __name__=='__main__':
    if len(sys.argv)==3 and sys.argv[1]=='--mutant':
        with mutant(int(sys.argv[2])):result,lines,_=observed()
        sys.stdout.write(''.join(lines))
        raise SystemExit(0 if result.wasSuccessful() else 1)
    unittest.main(verbosity=2)
