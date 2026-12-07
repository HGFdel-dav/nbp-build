"""Bounded private delivery trace. No import-time IO, no retry or metadata edit.
A second create-only note is allowed only after a verified original draft and
no unresolved asset POST. Unknown write outcomes remain local, never replayed.
"""
import os

class DeliveryTrace:
    def __init__(self):
        self.step='context';self.asset='none';self.http=None;self.failure=None
        self.cancelled=False;self.started=False;self.armed=False;self.post_pending=False
        self.cfg=None;self.primary=None;self.acknowledged={};self.files={}
        self.command={'coverage':'unavailable','state':'unavailable','command_id':None,'ticket':None,'returncode':None}
    def at(self,step,asset='none'):
        previous = self.http
        self.step,self.asset,self.http=step,asset,None
        if step in ('create_response','asset_response'):
            self.http = previous
    def observe_http(self,status):
        self.http=status if type(status) is int and 100<=status<=599 else None
    def bind(self,cfg,root_identity,source_identity,path,api,factory):
        self.cfg=cfg;self.root_identity=root_identity;self.source_identity=source_identity
        self.path=path;self.api=api;self.factory=factory
    def capture(self,exc):
        from nbp_private_evidence import Cancelled,Refused,_signal_cancelled
        if _signal_cancelled or isinstance(exc,(Cancelled,KeyboardInterrupt)):
            self.cancelled=True
        if self.failure is not None:return
        kind='unexpected';number=code=status=None
        if self.cancelled:kind='cancelled'
        elif self.http is not None and self.http>=300:kind='http';status=self.http
        elif isinstance(exc,TimeoutError):kind='timeout'
        elif isinstance(exc,OSError) and type(exc.errno) is int and 1<=exc.errno<=4095:
            kind='os';number=exc.errno
        elif isinstance(exc,Refused):kind='validation';status=self.http
        self.failure={'schema':1,'step':self.step,'asset':self.asset,'kind':kind,
                      'http_status':status,'errno':number,'exit_code':code}
    def active(self):
        from nbp_private_evidence import need,_signal_cancelled
        if _signal_cancelled:self.cancelled=True
        need(not self.cancelled and self.cfg is not None and
             self.cfg['runtime']['build_status'] not in ('cancelled','timeout'))
    def local_guard(self):
        from nbp_private_evidence import context,private_dir,need
        self.active();c,identity=context(self.path)
        need(c==self.cfg and identity==self.root_identity and
             private_dir(c['runtime']['source_root'],exact=False)==self.source_identity)
    def primary_guard(self):
        from nbp_private_evidence import private_head,unique,draft,listing,asset_set,need,RELEASES
        self.local_guard();s=self.cfg['source']['commit'];rid,tag,body=self.primary
        private_head(self.api,s);unique(self.api,tag,rid)
        row=self.api.request('GET',RELEASES+'/'+str(rid))
        draft(row,rid,tag,s,self.acknowledged,self.files);need(row.get('body')==body)
        asset_set(list(listing(self.api,RELEASES+'/'+str(rid)+'/assets?per_page=100&page=')),self.acknowledged,self.files)
        self.local_guard()
    def retain(self):
        # Never recurse or turn the original failure into success. Each new file
        # and POST uses an exclusive durable intent. No effect on replay paths.
        if not self.started or self.cfg is None or self.cancelled:return
        if self.cfg['runtime']['build_status'] in ('cancelled','timeout'):return
        from nbp_delivery_status import validate_delivery,validate_command,failure_body
        from nbp_private_evidence import (directory,new_record,MemoryBody,encode,need,
            private_head,unique,draft,FAILURE_PREFIX,RELEASES,Cancelled)
        try:
            self.local_guard();need(validate_delivery(self.failure) and validate_command(self.command))
            root=self.cfg['runtime']['private_root'];record={'schema':1,'command':self.command,'delivery':self.failure}
            with directory(root) as fd:
                need((os.fstat(fd).st_dev,os.fstat(fd).st_ino)==self.root_identity)
                self.active();new_record(fd,'delivery-failure.json',record)
                # Unknown original POSTs do not authorize another remote write.
                if not self.armed or self.primary is None or self.post_pending:return
                self.api.trace=None
                self.primary_guard()
                tag=FAILURE_PREFIX+self.cfg['source']['commit']+'-'+self.cfg['runtime']['run_id']+'-1'
                aux=self.factory(self.api.token,tag)
                private_head(aux,self.cfg['source']['commit']);unique(aux,tag)
                body=failure_body(self.command,self.failure)
                payload=encode({'tag_name':tag,'name':tag,'target_commitish':self.cfg['source']['commit'],
                    'draft':True,'prerelease':True,'make_latest':'false','generate_release_notes':False,'body':body})
                need(len(payload)<=8192)
                self.primary_guard();self.active()
                new_record(fd,'delivery-failure-intent.json',{'schema':1,'phase':'create_failure_note'})
                self.active()
                obj=aux.request('POST',RELEASES,payload,len(payload),'application/json')
                need(type(obj) is dict and type(obj.get('id')) is int and obj['id']>0)
                rid=obj['id'];draft(obj,rid,tag,self.cfg['source']['commit'],{},{});need(obj.get('body')==body)
                self.active();self.local_guard()
                # This confirms ONLY the small note, never original delivery.
                new_record(fd,'delivery-failure-result.json',{'schema':1,'status':'failure_note_confirmed','release_id':rid})
        except (Cancelled,KeyboardInterrupt):
            self.cancelled=True
            raise
        except Exception:
            # The first delivery failure remains authoritative. But a signal
            # can be raised by conn.close() after it was latched in the shared
            # module state; never silently turn that into a normal exit 1.
            from nbp_private_evidence import _signal_cancelled
            if _signal_cancelled:
                self.cancelled = True
                raise Cancelled() from None
            # Auxiliary failure is consumed; it never causes another request.
            return
