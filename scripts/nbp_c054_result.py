"""Observe only the fixed c054 unittest suite; never changes its verdict.
No import-time IO. Original tests/HTTP peer and TextTestRunner run unchanged.
Private markers contain fixed IDs/enums and numeric Python version, no repr.
"""
import sys
import os
import unittest


def exception_kind(exc):
    # Order subclasses before bases. Never stringify exception/class/traceback.
    import subprocess
    groups=((AssertionError,'assertion'),(TimeoutError,'timeout'),
            (UnicodeError,'unicode'),(RecursionError,'recursion'),
            (FileNotFoundError,'os'),(OSError,'os'),(TypeError,'type'),
            (ValueError,'value'),(AttributeError,'attribute'),(KeyError,'key'),
            (IndexError,'index'),(ImportError,'import'),(MemoryError,'memory'),
            (OverflowError,'overflow'),(SystemError,'system'),
            (subprocess.SubprocessError,'process'),(SystemExit,'process'),
            (KeyboardInterrupt,'cancelled'))
    for cls,name in groups:
        if isinstance(exc,cls):return name
    return 'other'


class Recorder:
    def __init__(self, owner, ticket, writer, version):
        from nbp_c054_trace import ID_BY_METHOD
        self.owner=owner;self.ids=ID_BY_METHOD;self.ticket=ticket
        self.writer=writer;self.version=version;self.active=None
        self.outcome=None;self.kind='none';self.seen=set();self.count=0;self.disabled=False
    def emit(self, fields):
        if self.disabled:return
        try:
            self.writer('NBP_C054 v=1 ticket='+str(self.ticket)+' '+fields+'\n')
        except Exception:
            # Broken diagnostic output cannot pass a test or trigger a retry.
            self.disabled=True
    def begin(self):
        self.emit('event=runtime python='+'.'.join(map(str,self.version)))
    def start(self,test):
        method=getattr(test,'_testMethodName',None)
        identifier=self.ids.get(method) if type(test) is self.owner else None
        if identifier is None or identifier in self.seen or self.active is not None:
            self.disabled=True;return
        self.active=(test,identifier);self.seen.add(identifier);self.outcome=None;self.kind='none'
        self.emit('event=start test='+identifier)
    def result(self,test,outcome,err=None):
        if self.active is None or self.active[0] is not test:return
        kind=exception_kind(err[1]) if err is not None else 'none'
        # Preserve the first actual failure; a later pass/skip cannot hide it.
        if self.outcome not in ('failure','error','xpass'):
            if outcome in ('failure','error','xpass') or self.outcome is None:
                self.outcome,self.kind=outcome,kind
    def stop(self,test):
        if self.active is None or self.active[0] is not test:
            self.disabled=True;return
        identifier=self.active[1]
        self.emit('event=result test='+identifier+' outcome='+(self.outcome or 'interrupted')+' kind='+self.kind)
        self.count+=1;self.active=None;self.outcome=None;self.kind='none'
    def finish(self,result):
        self.emit('event=finish count='+str(self.count)+' exit='+str(0 if result.wasSuccessful() else 1))


def runner_class(owner,ticket,writer,version):
    """Explicit Python-only injection for offline fixtures; no environment bypass."""
    from nbp_c054_trace import validate_c054
    probe={'schema':1,'source':'private_log_derived','coverage':'partial','ticket':ticket,
           'python':list(version),'cases':[],'active':None,'exit_code':None}
    if not validate_c054(probe):raise ValueError('C054_TRACE_PARAMETERS_REFUSED')
    record=Recorder(owner,ticket,writer,list(version))
    class Result(unittest.TextTestResult):
        def startTest(self,test):
            record.start(test);super().startTest(test)
        def addSuccess(self,test):
            record.result(test,'pass');super().addSuccess(test)
        def addFailure(self,test,err):
            record.result(test,'failure',err);super().addFailure(test,err)
        def addError(self,test,err):
            record.result(test,'error',err);super().addError(test,err)
        def addSkip(self,test,reason):
            parent=getattr(test,'test_case',test)
            record.result(parent,'skip');super().addSkip(test,reason)
        def addExpectedFailure(self,test,err):
            record.result(test,'xfail',err);super().addExpectedFailure(test,err)
        def addUnexpectedSuccess(self,test):
            record.result(test,'xpass');super().addUnexpectedSuccess(test)
        def addSubTest(self,test,subtest,err):
            if err is not None:
                record.result(test,'failure' if issubclass(err[0],test.failureException) else 'error',err)
            super().addSubTest(test,subtest,err)
        def stopTest(self,test):
            record.stop(test);super().stopTest(test)
    class Runner(unittest.TextTestRunner):
        resultclass=Result
        def run(self,test):
            record.begin()
            # KeyboardInterrupt/SystemExit/termination propagate unchanged. No
            # terminal marker is emitted when the original runner is aborted.
            result=super().run(test)
            record.finish(result)
            return result
    return Runner


def private_runner(owner):
    """Only actual validated private c054 context emits; ordinary runs unchanged."""
    from pathlib import Path
    if os.environ.get('NBP_DIAGNOSTIC_COMMAND')!='c054' or not os.environ.get('NBP_CONTEXT_FILE'):
        return None
    ticket=os.environ.get('NBP_DIAGNOSTIC_TICKET','')
    if not ticket.isascii() or not ticket.isdecimal() or not 1<=int(ticket)<=4095 or str(int(ticket))!=ticket:
        return None
    try:
        import nbp_ci_context as ci
        ci.load(Path.cwd(),os.environ)  # before test mocks, no live network
        levels={'alpha':0,'beta':1,'candidate':2,'final':3}
        v=sys.version_info;version=[v.major,v.minor,v.micro,levels[v.releaselevel],v.serial]
        stream=sys.stderr
        def writer(text):
            # TextTestRunner's dots/status may not end with a newline. Start
            # every marker on its own physical line before strict parsing.
            stream.write('\n'+text);stream.flush()
        return runner_class(owner,int(ticket),writer,version)
    except Exception:
        # Missing diagnostic context is not test success; original suite still
        # runs with the original runner and retains its real exit/cancel result.
        return None
