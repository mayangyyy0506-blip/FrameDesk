import { readFileSync } from 'node:fs';
import { runInNewContext } from 'node:vm';
import { test } from 'node:test';
import assert from 'node:assert/strict';

const html = readFileSync(new URL('../apps/mobile-web/index.html', import.meta.url), 'utf8');
const extract = (start,end) => html.slice(html.indexOf(start),html.indexOf(end,html.indexOf(start)));
const source = extract('function sendControl(obj)', 'function enterLive(')
  + extract('const MOVE_WATERMARK', '/* ============================================================================\n * 8.');
function fixture(mode = 'direct') {
  let now = 1000, id = 0;
  const timers = new Map(), packets = [], handlers = {};
  const element = { addEventListener: (type, f) => {handlers[type] = f}, classList:{contains:()=>true} };
  const dc = { readyState:'open', bufferedAmount:0, send(data) { packets.push({t:now-1000,...JSON.parse(data)}); } };
  const session = { live:true, controlling:true, touchMode:mode, dc };
  const noop = () => {};
  const scope = {document:{getElementById:()=>element, addEventListener:noop}, window:{innerWidth:1000,addEventListener:noop},
    session, performance:{now:()=>now}, vp:{scale:1,cursorU:0.5,cursorV:0.5},
    ensureAudioUnlocked:noop, closeOrbPanel:noop, updateCursorDOM:noop, haptic:noop, showToast:noop, showTouchpadRipple:noop,
    getBaseVideoRect:()=>({w:1000,h:1000}),screenToRemoteUV:(x,y)=>({u:x/1000,v:y/1000}),zoomAround:noop,
    setTimeout(fn,ms){timers.set(++id,{at:now+ms,fn});return id}, clearTimeout(key){timers.delete(key)}
  };
  runInNewContext(source, scope);
  function at(t) {
    while (timers.size) {
      const [key,e]=[...timers.entries()].sort((a,b)=>a[1].at-b[1].at)[0];
      if (e.at>1000+t) break;
      now=e.at; timers.delete(key); e.fn();
    }
    now=1000+t;
  }
  function fire(t,type,...points){
    at(t);
    const fingers=points.map(x=>({clientX:x,clientY:300}));
    const end=type==='end'||type==='cancel';
    handlers['touch'+type]({preventDefault:noop,touches:end?[]:fingers,changedTouches:fingers});
  }
  return {at,fire,scope,dc,packets,buttons:()=>packets.filter(p=>p.type==='button')};
}

for (const [hz, step, maxMs] of [[60, 8, 34], [120, 4, 17], [60, 3, 34], [120, 1.5, 34]]) {
  test(`direct drag at ${hz} Hz, ${step}px per sample`, () => {
    const {fire, buttons, packets} = fixture();
    fire(0, 'start', 300);
    for (let n = 1; n <= 15; n++) fire(n * 1000 / hz, 'move', 300 + step * n);
    fire(300, 'end', 461);
    assert.deepEqual(buttons().map(p => p.down), [true, false]);
    assert.ok(buttons()[0].t <= maxMs);
    assert.equal(buttons()[0].x, 0.3);
    assert.equal(packets.at(-2).x, 0.461);
    assert.equal(buttons()[1].x, 0.461);
  });
}

test('a quick stroke can start without another move event', () => {
  const {fire, at, buttons} = fixture();
  fire(0, 'start', 300);
  fire(5, 'move', 321);
  at(20);
  assert.equal(buttons()[0].t, 16);
  fire(70, 'end', 321);
  assert.equal(buttons()[1].x, 0.321);
});

test('a short drag reported only at touchend still moves before releasing', () => {
  const {fire, packets} = fixture();
  fire(0, 'start', 300);
  fire(14, 'end', 325);
  assert.deepEqual(packets.map(p => p.type), ['move','button','move','button']);
  assert.equal(packets[2].x, 0.325);
});

test('jitter and fast double tap stay anchored, even within a button dwell', () => {
  const {fire, at, buttons} = fixture();
  fire(0, 'start', 300);
  fire(10, 'move', 307);
  fire(44, 'end', 303);
  fire(49, 'start', 315);
  fire(58, 'end', 315);
  at(500);
  assert.deepEqual(buttons().map(p => p.down), [true,false,true,false]);
  assert.ok(buttons().every(p => p.x === 0.3));
});

test('only the newest move waits for buffer space and release flushes it first', () => {
  const {fire, dc, at, packets} = fixture();
  fire(0, 'start', 300);
  fire(20, 'move', 320);
  dc.bufferedAmount = 24000;
  const count = packets.length;
  for (let t = 21; t <= 200; t++) fire(t, 'move', 300 + t);
  assert.equal(packets.length, count);
  dc.bufferedAmount = 0;
  at(209);
  assert.equal(packets.length, count + 1);
  assert.equal(packets.at(-1).x, 0.5);
  dc.bufferedAmount = 24000;
  fire(210, 'move', 510);
  fire(222, 'end', 522);
  at(500);
  assert.deepEqual(packets.slice(-2).map(p => [p.type,p.x]), [['move',0.522],['button',0.522]]);
  assert.equal(packets.at(-1).down, false);
});

test('second finger cancels a pending drag, scroll never clicks', () => {
  const {fire, buttons, packets} = fixture();
  fire(0, 'start', 300);
  fire(8, 'move', 312);
  fire(12, 'start', 312, 400);
  fire(100, 'move', 350, 438);
  fire(121, 'end', 350, 438);
  assert.equal(buttons().length, 0);
  assert.equal(packets.at(-1).type, 'wheel');
});

test('edge swipe, three fingers and view-only never press', () => {
  const {fire, buttons, scope} = fixture();
  fire(0, 'start', 5);
  fire(30, 'move', 55);
  fire(50, 'end', 60);
  fire(100, 'start', 190, 250, 330);
  fire(120, 'end', 190, 250, 330);
  scope.session.controlling = false;
  fire(600, 'start', 200);
  fire(660, 'move', 220);
  fire(730, 'end', 230);
  assert.equal(buttons().length, 0);
});

test('touch cancellation releases exactly once and cancels delayed work', () => {
  const {fire, at, buttons} = fixture();
  fire(0, 'start', 300);
  fire(22, 'move', 350);
  fire(24, 'cancel');
  fire(25, 'cancel');
  at(700);
  assert.deepEqual(buttons().map(p => p.down), [true,false]);
});

test('an old release or drag timer cannot enter the next session', () => {
  for (const action of ['end', 'move']) {
    const {fire, scope, at, packets} = fixture();
    fire(0, 'start', 300);
    fire(8, action, action === 'move' ? 320 : 300);
    const count = packets.length;
    runInNewContext('resetTouch(false)', scope);
    scope.session = { live:true, controlling:true, touchMode:'direct', dc:scope.session.dc };
    at(600);
    assert.equal(packets.length, count);
  }
});

test('long press and touchpad drag retain their button semantics', () => {
  for (const mode of ['direct', 'touchpad']) {
    const {fire, buttons} = fixture(mode);
    fire(0, 'start', 300);
    fire(520, 'move', 322);
    fire(540, 'end', 322);
    assert.deepEqual(buttons().map(p => p.down), [true, false]);
    assert.ok(buttons().every(p => p.button === (mode === 'direct' ? 1 : 0)));
  }
});

test('only double tapping an editable target requests a keyboard, including late replies', () => {
  for(const [mode, late, editable] of [['direct',false,true],['direct',true,true],['direct',false,false],['touchpad',false,true]]) {
    const {scope, fire, at, buttons} = fixture(mode);
    let opened=0;
    scope.openIME=()=>{opened++;scope.session.imeProbe.opened=true};
    const reply=seq=>scope.acceptIMEProbe(scope.session,{seq,editable});
    fire(0,'start',300);fire(20,'end',300);at(45);
    const seq=buttons()[1].imeProbe;
    assert.ok(seq);
    if (!late) reply(seq);
    assert.equal(opened,0);
    fire(100,'start',300);fire(125,'end',300);at(170);
    if(late) reply(seq);
    reply(buttons()[3].imeProbe);
    assert.equal(opened,editable ? 1 : 0);
  }
});
test('a stale editor reply never opens the keyboard on a new target or in view-only mode', () => {
  const {scope,fire,at,buttons}=fixture();
  scope.openIME=()=>assert.fail('stale keyboard');
  for(const t of [0,100,300]){fire(t,'start', t===300?700:300);fire(t+20,'end', t===300?700:300)}
  at(350);
  scope.acceptIMEProbe(scope.session,{seq:buttons()[3].imeProbe,editable:true});
  scope.session.controlling=false;
  scope.acceptIMEProbe(scope.session,{seq:buttons()[5].imeProbe,editable:true});
});

test('a keyboard resize preserves the zoomed desktop and touch mapping', () => {
  const scope={window:{innerWidth:1280,innerHeight:479},innerWidth:1280,innerHeight:479,
    document:{getElementById:()=>null},session:{quality:{Width:1280,Height:905}}};
  runInNewContext(extract('let imeLayout = null;', 'const posture = {') + extract('const vp = {','function updateCursorDOM()')+
    'imeLayout={width:1280,height:905,lift:0,v:.8}; layoutIME();',scope);
  assert.equal(scope.getBaseVideoRect().h,905);
  assert.ok(scope.imeLift()>0);
  for(const scale of [1,2,4]){
    runInNewContext('vp.scale='+scale+';vp.panY=-300*(vp.scale-1);clampViewport()',scope);
    const p=scope.remoteUVToScreen(.4,.8);
    const q=scope.screenToRemoteUV(p.x,p.y);
    assert.ok(Math.abs(q.u-.4)<1e-6 && Math.abs(q.v-.8)<1e-6);
  }
});
