// Offline test: execute the actual document-start script from the app, with
// synthetic DOM/WebKit interfaces. No browser, OS prompts or clipboard access.
'use strict';
const fs = require('node:fs'), path = require('node:path'), vm = require('node:vm');
const assert = require('node:assert/strict');
const read = file => fs.readFileSync(path.join(__dirname, '../src/ios', file), 'utf8');
const m = read('Agent/BrowserUse/BrowserUseManager.swift');
const w = read('Agent/BrowserUse/BrowserWindowPlacement.swift');
const template = w.match(/private static let template = #"""\n([\s\S]*?)\n"""#/)[1];
const channel = 'test-channel';
const script = new vm.Script(template.replaceAll('__MINIS_WINDOW_CHANNEL__', channel));
let checks = 0;
function check(ok, name) { assert.ok(ok, name); checks++; }
check(w.includes('injectionTime: .atDocumentStart, forMainFrameOnly: false') &&
      w.includes('applyMedia(isHeadless, force: true)') && w.includes('BrowserWindowMediaScript.call(headless)') &&
      w.includes(".setHidden('\\(channel)', \\(flag))"), 'all frames, one native visibility path');
check(m.includes('controller.add(HeadlessUIReporter.shared') && m.includes('controller.addUserScript(BrowserWindowMediaScript.userScript())') &&
      m.includes('$0.source == BrowserWindowMediaScript.source') && m.match(/registerPrintHandler\(on: webView\)\s+ensureBrowserWindow\(\)/g).length === 2,
      'normal and popup injection');
check(m.includes('source === webView, !browserWindowReleased') && m.includes('!placement.isHeadless, source.window != nil') &&
      m.includes('owner.allowsBrowserUI(source)'), 'unplaced/retired sources cannot show UI');
check(m.match(/decisionHandler\(permissionDecision\(for: webView, kind: /g).length === 3 &&
      m.includes('return .deny') && m.includes('return .prompt') && !m.includes('return .grant'), 'no automatic grant');
check(m.includes('if asksUser && !allowsBrowserUI(webView)') && m.includes('completionHandler(.performDefaultHandling, nil)') &&
      m.includes('completionHandler(.cancelAuthenticationChallenge, nil)'), 'auth prompts only; no trust override');
const reporter = m.split('private final class HeadlessUIReporter')[1].split('// MARK: - Weak')[0];
check(reporter.includes('Kind(rawValue: raw)') && reporter.includes('now - prior < 10') && !/\.host|\.url|absoluteString/.test(reporter), 'bounded, no host or payload logging');
check(!/HeadlessUIReporter|BrowserWindowMediaScript/.test(read('Views/Chat/WebPreviewSheet.swift')), 'previews excluded');
console.log(`PASS ${checks} source contracts`);
checks = 0;
function tab(child=false) {
  const log=[], calls=[], events={}, sent=[];
  function stub(name, value) { return function (...args) { calls.push([name,...args]); return value; }; }
  class HTMLInputElement { constructor(type) { this.type=type; } }
  class Element {} class HTMLMediaElement {} class HTMLVideoElement extends HTMLMediaElement {}
  class Clipboard {} class MediaDevices {} class Geolocation {}
  for (const [cls, keys] of [[HTMLInputElement,['click','showPicker']], [Clipboard,['read','readText','writeText']],
       [MediaDevices,['getUserMedia','getDisplayMedia']], [HTMLMediaElement,['play']], [Element,['requestFullscreen']],
       [Geolocation,['getCurrentPosition','watchPosition','clearWatch']]]) {
    for (const k of keys) cls.prototype[k] = stub(k, k==='watchPosition'?73:'native');
  }
  const ctx = {HTMLInputElement, Element, HTMLMediaElement, HTMLVideoElement, Geolocation, Clipboard, MediaDevices,
    DeviceMotionEvent:{requestPermission:stub('motion','user')}, DeviceOrientationEvent:{requestPermission:stub('orientation','user')},
    DOMException, setTimeout, frames:[], addEventListener:(k,f)=>events[k]=f,
    document:{querySelectorAll:()=>[]}, webkit:{messageHandlers:{minisHeadlessUI:{postMessage:k=>log.push(k)}}}};
  ctx.window=ctx; ctx.top=child?{}:ctx; ctx.parent=child?{postMessage:x=>sent.push(x)}:ctx;
  vm.createContext(ctx); script.runInContext(ctx); script.runInContext(ctx);
  return {ctx, log, events, calls, sent, set:x=>ctx.__minisBrowserWindow.setHidden(channel,x)};
}
async function blocked(p,name='NotAllowedError') { await assert.rejects(p,{name}); checks++; }
async function run() {
  const {ctx,events,calls,set,log}=tab();
  const cb = new ctx.Clipboard(), geo = new ctx.Geolocation(), media = new ctx.MediaDevices();
  const file = new ctx.HTMLInputElement('file'), text = new ctx.HTMLInputElement('text');
  const failures=[];
  geo.getCurrentPosition(null,e=>failures.push(e.code));
  const watch=geo.watchPosition(null,e=>failures.push(e.code)); geo.clearWatch(watch);
  check(!failures.length && watch<0,'async geo error and dummy watch');
  await new Promise(r=>setTimeout(r,10));
  check(failures.join(',')==='1,1','both callbacks denied');
  await blocked(media.getUserMedia({video:true})); await blocked(media.getDisplayMedia());
  for (const kind of ['DeviceMotionEvent','DeviceOrientationEvent']) check(await ctx[kind].requestPermission()==='denied',kind);
  await blocked(cb.read()); await blocked(cb.readText());
  await blocked(new ctx.HTMLMediaElement().play(),'AbortError');
  await blocked(new ctx.Element().requestFullscreen(),'AbortError');
  file.showPicker(); file.click(); let prevent=0;
  const click=(target,real)=>events.click({target,composedPath:()=>[real],preventDefault:()=>prevent++});
  click(file,file); click(text,file); click(text,text);
  check(prevent===2 && !calls.length,'hidden calls never reach host');
  check(['file_picker','clipboard','geolocation','media','motion'].every(k=>log.includes(k)), 'reports');
  check(text.click()==='native' && cb.writeText('fake')==='native','ordinary input and write unchanged');
  ctx.__minisBrowserWindow.setHidden('other',false); set('no'); await blocked(cb.read());
  const before=log.length;
  set(false); geo.clearWatch(watch);
  check(calls.length===2,'fake watch cleared after visibility change');
  check(geo.watchPosition(1,2)===73 && geo.getCurrentPosition(3,4)==='native','visible geo');
  geo.clearWatch(73); check(calls.at(-1)[1]===73,'real watch clears');
  check(media.getUserMedia('test')==='native' && media.getDisplayMedia()==='native','visible media');
  check(ctx.DeviceMotionEvent.requestPermission()==='user' && ctx.DeviceOrientationEvent.requestPermission()==='user','visible motion');
  check(cb.read()==='native' && cb.readText()==='native','visible clipboard');
  click(file,file); check(file.click()==='native' && file.showPicker()==='native' && prevent===2,'visible files');
  check(new ctx.HTMLMediaElement().play()==='native' && log.length===before,'visible play, no spurious reports');
  set(true); await blocked(cb.readText());
  const child=tab(true), other={};
  const receive=(source,hidden,tag=channel)=>child.events.message({source, data:{kind:'minis-browser-window-set-v1',channel:tag,hidden},stopImmediatePropagation(){}});
  const inside=new child.ctx.Clipboard();
  check(child.sent.length===1 && child.sent[0].channel===channel,'late frame asks once');
  child.set(false); receive(other,false); receive(child.ctx.parent,false,'unrelated'); await blocked(inside.readText());
  receive(child.ctx.parent,false); check(inside.read()==='native','child follows parent');
  receive(child.ctx.parent,true); await blocked(inside.read());
  const replies=[], kid={postMessage:d=>replies.push(d.hidden)};
  ctx.frames.push(kid); events.message({source:kid,data:child.sent[0],stopImmediatePropagation(){}});
  set(false); set(true); check(replies.join(',')==='true,false,true','parent responds then propagates both transitions');
  console.log(`PASS ${checks} simulated page assertions (not UIKit/WebKit)`);
}
run().catch(e=>{console.error(e);process.exitCode=1;});
