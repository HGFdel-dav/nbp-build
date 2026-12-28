#!/usr/bin/env python3
"""Offline build438: execute the SQL extracted from Swift against synthetic data only.
UI and concurrency checks inspect wiring; they do not replace native or device tests.
"""
from pathlib import Path
import re, sqlite3, time
R = Path(__file__).resolve().parents[1] / 'src/ios'
def read(p): return (R / p).read_text()
s = read('Agent/Chat/ChatStore.swift')
app = read('MinisApp.swift')
home = read('Views/ContentView.swift')
checks = 0
def check(b, msg):
    global checks
    if not b: raise AssertionError(msg)
    checks += 1

def sql(after): return s.split(after, 1)[1].split('"""', 2)[1]
probe = sql('static let inversionProbeSQL =')
stale = sql('static let stalePreviewProbeSQL =')
repair = re.search(r'static let repairSelectSQL =\s*"([^"]+)"', s)[1]
tail = sql('private func readInterruptedTails()')
db = sqlite3.connect(':memory:')
db.executescript('''CREATE TABLE messages (id TEXT PRIMARY KEY,session_id TEXT NOT NULL,role TEXT,parts_json TEXT,created_at REAL,sort_order INTEGER NOT NULL);
CREATE INDEX idx_messages_session ON messages(session_id,sort_order);
CREATE TABLE sessions(id TEXT PRIMARY KEY,preview_sort_order INTEGER);
INSERT INTO sessions VALUES('A', 3000);
''')
for times, ranks, bad in [([1,2],[0,1],False),([1,2],[10,11],False),([1,2],[0,3],False),([1,1],[0,1],False),([2,1],[0,1],True),(range(2048),range(500,2548),False)]:
    db.execute('delete from messages')
    db.executemany("insert into messages values(?, 'A','user','[]',?,?)",((f'{9999-i:05}',t,n) for i,(t,n) in enumerate(zip(times,ranks))))
    check(bool(db.execute(probe,('A',)).fetchone())==bad,'real inversion probe')
    if not bad: check([v[1] for v in db.execute(repair,('A',))]==list(ranks),'stable tie/offset order')
check(db.execute(stale,('A',)).fetchone() is not None, 'stale preview')
db.execute('update sessions set preview_sort_order=2547')
check(not db.execute(stale,('A',)).fetchone(), 'healthy preview')
check('total != unique' in s and 'if hasDup { return true }' in s and 'first_kept_message_id IS NULL AND last_compacted_message_id IS NULL' in s,'duplicate/legacy vs compact-all')
check('newSoToId[base + idx]' in s and 'oldSoToId[lm.firstKeptSortOrder]' in s and 'max(0, oldMaxSortOrder - (rowCount - 1))' in s, 'marker + old max')
check('if storedPreviewIsStale(sessionId: sessionId)' in s and 'SessionOrderRules.inversionProbeSQL, -1' in s, 'probe wiring')
# Include pruned sessions, negative ranks, a large session and an empty parent.
db.executemany('insert into messages values(?,?,?,?,?,?)',((f's{i}-{j}',f's{i}','assistant' if j%2 else 'user','[]',100+j,j*2-1) for i in range(1457) for j in range(24)))
db.execute("insert into sessions values('empty',null)")
old = '''SELECT m.session_id,m.role,m.parts_json,m.created_at FROM messages m
WHERE m.sort_order=(SELECT MAX(m2.sort_order) FROM messages m2 WHERE m2.session_id=m.session_id)'''
def run(q):
    start = time.monotonic(); rows = sorted(db.execute(q)); return rows, round((time.monotonic()-start)*1000,2)
a,oldms=run(old); b,newms=run(tail)
check(len(b)==1458 and a==b,'tail parity before ties')
print('synthetic 1458 chats /',db.execute('select count(*) from messages').fetchone()[0],'messages, SQLite ms only:',oldms,'->',newms)
db.executemany("insert into messages values(?, 'A','assistant',?,?,2547)",[('z','winner',4000),('y','other',4000),('zz','earlier',3999)])
rows = list(db.execute(tail)); check(len(rows)==1458 and ('A','assistant','winner',4000) in rows,'stable same-rank tie')
check('status == SQLITE_DONE ? rows : nil' in s and 'guard let dates else' in app,'query failure preserves badges')
check('Task.detached(priority: .utility) { Self.classifyTails(rows) }' in s and 'if isInterruptedTail(role: role, parts: parts)' in s,'decode out of actor')
check('ticket == epoch' in app and 'ForegroundBadgeRefresh.invalidate()' in app and 'guard !running' in app,'active bursts + background')
check(app.index('let dates = await')<app.index('let activeNow =')<app.index('repairPollutedPausedStamps')<app.index('reconcileInterruptedSessions'),'live exclusion and repair order')
check(home.count('.accessibilityHidden(!didInitialLoad)')==2 and home.count('ProgressView().progressViewStyle(.circular).padding(20)')==2,'both list layouts')
check('listSessions().filter { !$0.isChild }, listFolders()' in s and home.index('folders = sidebar.folders')<home.index('applySessions(sidebar.sessions)')<home.index('if let notificationTarget = nnsTakePending()')<home.index('didInitialLoad = true'),'sidebar and launch routing')
cost=read('Agent/Chat/ChatLifecycleSupport.swift').split('final class CostLedger')[1].split('struct CostDetailSheet')[0]
vm=read('Agent/Chat/AIChatViewModel+Persistence.swift')
check('dispatchPrecondition(condition: .onQueue(queue))' in cost and 'init() { load() }' not in cost,'queue-only ledger')
check('if !diskLoaded' in cost and 'for (id, amount) in totals' in cost and 'catch { return }' in cost and 'pendingSave = false' in cost,'merge pending, preserve unreadable file')
check('CostLedger.shared.whenLoaded' in vm and 'guard let self, self.sessionId == sessionId' in vm and 'var updated = self.costSnapshot' in vm,'cost callback isolation')
mount=read('Views/Settings/MountedFoldersManager.swift')
check(mount.count('MountResolveRace.run(')==1 and 'timer.cancel()' in mount and 'timeoutNanos: 5_000_000_000' in mount,'single timer + fast return')
check('current.bookmark == entry.bookmark' in mount and 'current.createdAt == entry.createdAt' in mount and 'manager.activationStates[id] == expected' in mount and 'manager.activeURLs[id] == nil' in mount,'late reply guards')
check('url.stopAccessingSecurityScopedResource()' in mount and 'guard url.startAccessingSecurityScopedResource() else' in mount and 'activationStates[entry.id] = .permissionDenied' in mount,'folder permissions')
page=read('Views/MCP/SessionMCPsView.swift')
check('SessionMCPDetailView(server: server)' in page and 'setOverride(server, $0)' in page and 'applyToAll(scope, enabled: newValue)' in page,'read-only detail plus both toggles')
detail=page.split('private struct SessionMCPDetailView')[1]
check('server.headers?.keys.sorted()' in detail and 'server.env?.keys.sorted()' in detail and all(t not in detail for t in ['.transportSummary','url.path','url.query','UIPasteboard','server.command','setOverride(']),'no raw secrets or command')
sub=read('Providers/SubAgentDefinition.swift')
check('held.isPristineBuiltIn != def.isPristineBuiltIn' in sub and 'if held.isPristineBuiltIn { winners[key] = def }' in sub,'keep custom instructions')
ai=read('Providers/OpenAI/OpenAIProvider.swift')
check(ai.count('static func applyCodexRoutingHint(')==1 and ai.count('Self.applyCodexRoutingHint(')==2,'both routing paths')
pbx=read('Minis.xcodeproj/project.pbxproj')
ids=set(re.findall(r'^\s*([A-Za-z0-9_]+)(?: /\*.*?\*/)? = \{',pbx,re.M)); refs=re.findall(r'fileRef = (\w+)',pbx)
check(len(refs)>600 and not set(refs)-ids and pbx.count('VOICEFZ0011 /* VoiceProvider+FishZhipu.swift */ = {isa = PBXFileReference;')==1,'complete PBX fileRefs')
print('PASS',checks,'SQLite + source checks; no native execution')

# Exercise the shipped pool against in-memory stubs: no daemons, pipes or settings.
import logging, threading, types
mcp='default_mount/usr/local/lib/minis-mcp-cli/'
server=read(mcp+'daemon.py')
class Fake:
    def __init__(self): self.inflight=0; self.last_activity=time.time(); self.alive=True
    def is_alive(self): return self.alive
    def stop(self): self.alive=False
class PoolError(Exception):
    def __init__(self,code,msg): self.code=code
class Remote(Fake): pass
params={}; cfgsrc=read(mcp+'utils/config.py')
exec(cfgsrc[cfgsrc.index('MAX_STDIO_SERVERS_ENV ='):cfgsrc.index('def _timeout_warning(')],params)
key=params['MAX_STDIO_SERVERS_ENV']; resolve=params['resolve_max_stdio_servers']
check(resolve(3,{key:'0'})[0]==3 and resolve(3,{key:'17'})[0]==3 and resolve(3,{key:'5'})[0]==5,'cap bounds')
cfg=types.SimpleNamespace(get_server=lambda n:{'name':n},is_stdio=lambda c:c['name']!='web',resolve_max_stdio_servers=lambda d:resolve(d,{}),MAX_STDIO_SERVERS_ENV=key)
log=logging.getLogger('test');log.disabled=True
ns=dict(time=time,threading=threading,config=cfg,MAX_STDIO_SERVERS=3,TTL_SECONDS=600,SLOT_WAIT_SECONDS=0,log=log,MCPServerProcess=Fake,MCPError=PoolError)
exec(server[server.index('class MCPPool:'):server.index('class DaemonServer:')],ns)
pool=ns['MCPPool'](lambda:None)
class HTTP:
    def __init__(self):self.inflight=0;self.last_activity=time.time();self.alive=True
    is_alive=Fake.is_alive;stop=Fake.stop
pool._make_session=lambda n,c: HTTP() if n=='web' else Fake()
web=pool.get('web');a=pool.get('A',lease=True);b=pool.get('B');c=pool.get('C',lease=True)
a.last_activity=0;b.last_activity=1
x=pool.get('X',lease=True)
check(not b.alive and a.alive and c.alive and web.alive,'idle LRU only; HTTP independent')
pool.gc();check(a.alive and a.inflight==1,'long operation protected')
try: pool.get('full')
except PoolError as e: check(e.code=='POOL_FULL','bounded wait')
else: raise AssertionError('pool exceeded cap')
pool.release(a);y=pool.get('Y');check(y.alive and not a.alive,'release makes space')
try:pool.call_with_retry('Y',lambda _:1/0)
except ZeroDivisionError:pass
check(y.inflight==0,'error always releases lease')
check(re.search(r'(?m)^\s*var limit: Int\?\s*$',read('Providers/ProviderTurnCompaction.swift')),'numeric limit not commented out')
check('anchor < nsText.length,' in read('Agent/Chat/AIChatViewModel+MentionMenu.swift'),'stale anchor')
print('PASS',checks,'including mocked pool; no native execution')
