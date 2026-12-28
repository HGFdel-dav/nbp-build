"""M-C04/05: offline synthetic SQLite and source checks; never loads a user DB or builds Swift."""
from pathlib import Path
import json, re, sqlite3
import test_official_chat_search_port_20261213 as old
root=Path(__file__).resolve().parents[1]
s={k:(root/p).read_text() for k,p in old.FILES.items()}
for checks in (old.guards(s),dict(old.synthetic_checks())):
    assert all(checks.values()), [key for key,v in checks.items() if not v]
    print('PASS prior search subset:',len(checks))
store=s['store'].split('enum SearchKeywords {',1)[1]
view=s['view']; v3=s['v3']; sidebar=(root/'src/ios/Views/ContentView.swift').read_text()
def template(fn): return store.split('static func '+fn+'(',1)[1].split('"""')[1]
def expand(fn,n):
    def likes(m):
        return '('+' OR '.join(f"{m[1]} LIKE ?{i+1} ESCAPE '\\'" for i in range(n))+')'
    sql=template(fn)
    if fn=='visibleSQL': sql=sql.replace(r'\(visibleHitClause(termCount: n))', template('visibleHitClause'))
    return re.sub(r'\\\(anyLike\("([^"]+)", termCount: n\)\)',likes,sql)
db=sqlite3.connect(':memory:')
db.executescript('CREATE TABLE sessions(id,title,model_id,created_at,updated_at,category,parent_session_id);CREATE TABLE messages(session_id,sort_order,parts_json);')
def seed(sid,body,title='',parent=None):
    db.execute('INSERT INTO sessions VALUES (?,?,0,0,0,0,?)',(sid,title,parent))
    for i,part in enumerate(body):
        db.execute('INSERT INTO messages VALUES (?,?,?)',(sid,i,json.dumps([part],ensure_ascii=False) if isinstance(part,dict) else part))
def txt(t):return dict(type='text', value=t)
seed('A',[txt('older apple'),txt('new apple'),dict(type='mediaRef',value='apple')])
seed('B',[txt('banana 100% a_b 中文')]); seed('C',[txt('1000 axb')]);seed('D',[],title='APPLE')
seed('E',[dict(type='toolUse',value=dict(input='fruitA',thoughtSignature='banana'))])
seed('F',[dict(type='toolResult',value=dict(output='fruitB',toolUseId='banana'))]);seed('G',[txt('apple')],title='banana',parent='A')
seed('H',['{apple','["apple"]']); seed('I',[txt('\\')]);seed('J',[txt("a'b")]);seed('K',[txt('\\\\')]);
def query(q,fn='visibleSQL'):
    terms=list(dict.fromkeys(q.lower().split()))[:10]
    patterns=['%'+re.sub(r'([\\%_])',r'\\\1',t)+'%' for t in terms]
    return {r[0]:r[-1] for r in db.execute(expand(fn,len(terms)),patterns)}
cases={'apple':{'A','D'},'BANANA　apple apple':{'A','B','D'},'fruitA fruitB':{'E','F'},'%':{'B'},'_':{'B'},'a_b':{'B'},'\\':{'I','K'},'中文':{'B'},"a'b":{'J'},'nil '*2+'none':set(),'1q 2q 3q 4q 5q 6q 7q 8q 9q 0q apple':set()}
for q,want in cases.items(): assert set(query(q))==want,(q,query(q))
assert 'new apple' in query('apple')['A']
assert 'G' not in query('apple banana','legacySQL')
assert 'E' in query('banana','legacySQL') # SQL candidate still requires Swift decoding.
print('PASS synthetic SQLite:',len(cases)+3)
checks=[(store,['static let maxTerms = 10',r'if ch == "\\" || ch == "%" || ch == "_"', 'guard !excludedIds.contains(id)', 'guard titleMatched || snippet != nil','RawMessage.stripAttachmentMarkers(t)','olderSearchSnippet(sessionId: id','LIMIT 20','fallbackBudget = 40','EnvVarRedactor.redactIfEnabled','!RawMessage.isInternalBridgeText(t)']),
 (sidebar,['searchMatchedFolderIds','searchCollapsedFolderIds','searchFolderPages','!searchLocks.isVisuallyLocked(row.id)','!locks.showPrivacyScreen','query == input.wrappedValue','SearchKeywords.hitRanges']),
 (s['chat'],['inline: true','!locks.isVisuallyLocked($0.id)','searchLink: searchLink','j.sessionId == vm.sessionId']),
 (view,['displayed?.contains(.assistantBlock','!message.isInternalBridge','case .text, .thinking: continue','UserAskCardText.digest','callback.title','attachmentName(i)','match: hit.id','query == link.seed','guard allowed else { return }']),
 (v3,['jump.match.key.blockId','matches[jump.match.ordinal]','ds.indexPath(for: jump.item)','self.lastHandledSearchJump == jump','ChatSearchLink.allowed(jump.sessionId)','self.vm?.sessionId == jump.sessionId'])]
for source,keywords in checks:
    for key in keywords: assert key in source,key
print('PASS current search wiring:',sum(len(k) for _,k in checks))
