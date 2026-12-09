"""Small allowlisted private release-body note, never raw logs or exceptions."""
import json

PREFIX='Private sanitized diagnostic note; not build or device verification.\n'
BUILD_STATES=frozenset(('success','failed','cancelled','timeout','unknown'))

class Invalid(Exception):
    def __init__(self):super().__init__('PRIVATE_NOTE_REFUSED')

def need(ok):
    if not ok:raise Invalid()

def integer(value,lo,hi):return type(value) is int and lo<=value<=hi

def failure_value(value):
    if value is None:return None
    # Lazy use of the EXISTING strict stage whitelist and parser; no relaxed text.
    from nbp_private_evidence import parse_failure_summary
    need(type(value) is dict and set(value)=={'stage','kind','exit_code','errno'})
    stage,kind=value['stage'],value['kind']
    need(type(stage) is str and type(kind) is str)
    line='NBP_FAILURE no_retry=true stage='+stage+' kind='+kind
    if value['exit_code'] is not None:
        need(integer(value['exit_code'],-255,255));line+=' exit_code='+str(value['exit_code'])
    if value['errno'] is not None:
        need(integer(value['errno'],1,4095));line+=' errno='+str(value['errno'])
    result=parse_failure_summary(line);need(result is not None and result==value)
    return result

def early_value(value):
    from nbp_early_diagnostic import PHASES, KINDS
    keys={'schema','source','coverage','state','point','kind','exit_code','errno','completed','unfinished'}
    need(type(value) is dict and set(value)==keys)
    need(type(value['schema']) is int and value['schema']==1 and value['source']=='private_log_derived')
    need(value['coverage'] in ('unavailable','partial','complete'))
    need(value['state'] in ('unavailable','partial','passed','failed'))
    need(value['point'] is None or type(value['point']) is str and value['point'] in PHASES)
    need(value['unfinished'] is None or type(value['unfinished']) is str and value['unfinished'] in PHASES)
    need(value['kind'] is None or type(value['kind']) is str and value['kind'] in KINDS)
    need(integer(value['completed'],0,len(PHASES)))
    code,number,kind=value['exit_code'],value['errno'],value['kind']
    if kind in ('command_failed','process_exit'):
        need(integer(code,-255,255) and code!=0 and number is None)
    elif kind=='os_error':need(integer(number,1,4095) and code is None)
    else:need(code is None and number is None)
    if value['coverage']=='unavailable':need(value['state']=='unavailable')
    elif value['coverage']=='partial':need(value['state']=='partial' and kind is None)
    else:
        need(value['state'] in ('passed','failed') and value['unfinished'] is None)
        if value['state']=='passed':need(value['completed']==len(PHASES) and kind is None)
        else:need(kind in KINDS and value['point'] is not None)
    return {k:value[k] for k in sorted(keys)}

def render(build_status,failure,early,command=None,c054=None):
    need(type(build_status) is str and build_status in BUILD_STATES)
    value={'schema':1,'build_status':build_status,'failure':failure_value(failure),
           'early':early_value(early),'delivery':{'state':'unconfirmed_at_creation'}}
    if command is not None:
        from nbp_delivery_status import validate_command
        need(validate_command(command))
        value['schema']=2;value['command']=dict(command)
    if c054 is not None:
        from nbp_c054_trace import validate_c054
        need(command is not None and validate_c054(c054))
        value['schema']=4 if c054['schema']==2 else 3;value['c054']=c054
    body=PREFIX+json.dumps(value,sort_keys=True,separators=(',',':'),ensure_ascii=True)
    need(len(body.encode('ascii'))<=4096)
    return body

def validate_body(body):
    need(type(body) is str and body.startswith(PREFIX) and len(body)<=4096 and body.isascii())
    def pairs(items):
        out=dict(items);need(len(out)==len(items));return out
    value=json.loads(body[len(PREFIX):],object_pairs_hook=pairs)
    need(type(value) is dict and type(value.get('schema')) is int and value['schema'] in (1,2,3,4))
    keys={'schema','build_status','failure','early','delivery'}
    if value['schema']>=2:keys.add('command')
    if value['schema']>=3:keys.add('c054')
    need(set(value)==keys)
    need(value['delivery'] == {'state':'unconfirmed_at_creation'})
    command=value.get('command')
    if value['schema']>=2:
        from nbp_delivery_status import validate_command
        need(validate_command(command))
    c054=value.get('c054')
    if value['schema']>=3:
        from nbp_c054_trace import validate_c054
        need(validate_c054(c054))
    need(render(value['build_status'],value['failure'],value['early'],command,c054)==body)
    return value
