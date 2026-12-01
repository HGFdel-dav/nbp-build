/* Executes shipped extension scripts with explicit browser/DOM seams only.
 * No real Gecko, cookie store, website, network or credentials are accessed. */
const assert = require('assert');
const fs = require('fs');
const vm = require('vm');
const path = require('path');
const root = path.resolve(__dirname, '../../src/ios/Agent/BrowserUse/Gecko/Resources/BrowserAutomation');
const wire = 'minis-gecko-browser-v1', ext = 'browser-automation@openminis.local';
const flush = () => new Promise(resolve => setImmediate(resolve));
let passed = 0;
function done(label) { passed++; console.log('PASS ' + label); }
function content() {
  let receive, disconnected, stop;
  const sent = [];
  const port = {postMessage: m => sent.push(m),disconnect() {},
    onMessage: {addListener: f => {receive=f;}}, onDisconnect: {addListener: f => {disconnected=f;}}};
  const win = {}; win.top=win;
  const context = {window:win,location:new URL('https://example.com/profile'),
    document:{title:'fixture-title'},crypto:{randomUUID:()=> 'document-fixture'},
    AbortController,setTimeout,clearTimeout,Uint8Array,
    addEventListener:(name,f)=>{if(name==='pagehide')stop=f;},
    browser:{runtime:{connectNative: name=>{assert.equal(name,'minis-browser');return port;},sendMessage:async()=>{throw Error('unexpected background request');}}}};
  vm.createContext(context); vm.runInContext(fs.readFileSync(path.join(root,'content.js'),'utf8'),context);
  return {context,sent,receive,disconnected,stop,port};
}
async function testContent() {
  const c=content(); assert.equal(c.sent.length,1); assert.equal(c.sent[0].type,'hello');
  const request=(id,doc,script)=>({protocol:wire,id,document_id:doc,action:'evaluate',args:{script}});
  c.receive(request('wrong','old-doc','globalThis.wrong=true; return 1;')); await flush();
  assert.equal(c.context.wrong,undefined); assert.equal(c.sent.length,1);
  done('old document command is rejected before any script effect');
  c.receive(request('read','document-fixture','return document.title;')); await flush();
  assert.equal(c.sent.length,2);assert.equal(c.sent[1].result.realm,'gecko-content-script');assert.equal(c.sent[1].result.value,'fixture-title');
  c.receive(request('read','document-fixture','globalThis.replayed=true; return 2;'));await flush();
  assert.equal(c.context.replayed,undefined);assert.equal(c.sent.length,2);
  done('real evaluate bridge returns explicit realm and never repeats the same ID');
  c.receive(request('delayed','document-fixture','return await new Promise(r => {globalThis.releaseFixture=r;});'));await flush();
  assert.equal(typeof c.context.releaseFixture,'function');
  c.receive({protocol:wire,id:'delayed',document_id:'document-fixture',action:'cancel'});
  c.context.releaseFixture('late-result');await flush();assert.equal(c.sent.length,2);
  done('cancelled asynchronous script cannot publish a late receipt');
  if(c.stop)c.stop();
}
async function testBackground() {
  let callback,cookieWrites=0,fetches=0;
  const store=[{name:'session_fixture',value:'synthetic-only',domain:'.example.com',path:'/',httpOnly:true,secure:true,hostOnly:false},
    {name:'other',value:'synthetic-only',domain:'evil.net',path:'/',hostOnly:false}];
  const context={URL,AbortController,Uint8Array,setTimeout,clearTimeout,btoa:s=>Buffer.from(s,'binary').toString('base64'),
    fetch:async()=>{fetches++;throw Error('network must not execute');},
    browser:{runtime:{id:ext,onMessage:{addListener:f=>{callback=f;}}},tabs:{get:async id=>({id,url:'https://example.com/profile',cookieStoreId:'firefox-default'})},
      cookies:{getAll:async()=>store,set:async()=>{cookieWrites++;return null;}}}};
  vm.createContext(context);vm.runInContext(fs.readFileSync(path.join(root,'background.js'),'utf8'),context);
  const sender={id:ext,frameId:0,url:'https://example.com/profile',tab:{id:7}};
  const req=(id,action,args)=>({protocol:wire,type:'request',id,document_id:'doc',page_url:'https://example.com/profile',action,args});
  let r=await callback(req('read','get_cookies',{}),sender);
  assert(r.ok);assert.equal(r.result.cookies.length,1);assert(r.result.cookies[0].http_only);
  done('current-host HttpOnly cookies use browser API and never leak an unrelated domain');
  r=await callback(req('batch','set_cookies',{cookies:[{name:'valid',value:'fixture'},{name:'bad',value:'fixture',domain:'evil.net'}]}),sender);
  assert(!r.ok);assert.equal(cookieWrites,0);
  done('entire cookie batch validates before its first write');
  r=await callback(req('fetch','fetch',{url:'https://evil.net/file'}),sender);
  assert(!r.ok);assert.equal(r.error.code,'CROSS_ORIGIN');assert.equal(fetches,0);
  done('cross-origin fetch refuses before a network call');
  r=await callback(req('frame','get_cookies',{}),{...sender,frameId:1});assert(!r.ok);
  done('subframe cannot access privileged background commands');
  await callback({...req('cancelled','get_cookies',{}),type:'cancel'},sender);
  r=await callback(req('cancelled','get_cookies',{}),sender);assert(!r.ok);assert.equal(r.error.code,'ABORTED');
  done('cancel-before-start ID cannot be executed later');
}
(async()=>{await testContent();await testBackground();console.log('PASS_COUNT='+passed+'; NODE_VM_ONLY_NOT_GECKO');})().catch(e=>{console.error(e);process.exitCode=1;});
