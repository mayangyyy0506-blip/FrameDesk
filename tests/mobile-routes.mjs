import { readFileSync } from "node:fs";
import { runInNewContext } from "node:vm";
import { test } from "node:test";
import assert from "node:assert/strict";

const html = readFileSync(new URL("../apps/mobile-web/index.html", import.meta.url), "utf8");
const { discoveryServers, retryRelayServers, mediaPath } = runInNewContext(
  html.slice(html.indexOf("const DEFAULT_WAN_STUN"), html.indexOf("async function buildPeerOffer")) +
  "\n({discoveryServers, retryRelayServers, mediaPath})"
);

test("alternate STUN port is limited to WAN recovery and never mutates normal routes", () => {
  const normal = discoveryServers(false);
  assert.equal(normal.length, 1);
  assert.equal(normal[0].urls.length, 5);
  const retry = discoveryServers(true);
  assert.match(retry[0].urls[0], /:19302$/);
  assert.equal(retry[1], normal[0]);
  assert.equal(discoveryServers(false).length, 1);
});

test("recovery uses only supplied TURN endpoints and keeps credentials paired", () => {
  const routes = retryRelayServers([
    { urls: ["stun:a", "turn:a", "turn:a?transport=tcp"], username: "a", credential: "test-a" },
    { urls: "turns:b:443?transport=tcp", username: "b", credential: "test-b" },
    { urls: "turns:missing:443" }
  ]);
  assert.deepEqual(Array.from(routes, r => [r.urls[0], r.credential]), [
    ["turns:b:443?transport=tcp", "test-b"], ["turn:a?transport=tcp", "test-a"], ["turn:a", "test-a"]
  ]);
  assert.equal(retryRelayServers(discoveryServers(true)).length, 0);
});

test("show the selected ICE path even when a second pair was nominated", () => {
  const stats = new Map([
    ["transport", {type:"transport", selectedCandidatePairId:"actual"}],
    ["actual", {type:"candidate-pair",localCandidateId:"a",remoteCandidateId:"b"}],
    ["other", {type:"candidate-pair",state:"succeeded",nominated:true}],
    ["a", {candidateType:"relay",relayProtocol:"tcp"}], ["b", {candidateType:"host"}]
  ]);
  assert.equal(mediaPath(stats), "中继 TCP");
  stats.set("a", {candidateType:"srflx"});
  assert.equal(mediaPath(stats), "直连");
  stats.set("a", {candidateType:"host", protocol:"tcp"});
  stats.set("b", {candidateType:"host", protocol:"tcp"});
  assert.equal(mediaPath(stats), "直连 TCP");
  stats.set("b", {candidateType:"relay"});
  assert.equal(mediaPath(stats), "中继");
  assert.equal(mediaPath(new Map()), "");
});

test("a late address can pass an outstanding poll and stale replies are deduplicated", async () => {
  const calls = [], received = [];
  const s = {sessionId:"current", attempt:1, pendingLocalCands:[], trickleHostSince:0};
  const flush = runInNewContext(html.slice(html.indexOf("  let polling = false, uploading"), html.indexOf("  peerState.onLateCand =")) + "\nflushTrickleICE", {
    s, session:s, signal:{aborted:false}, store:{pubHex:"test"},
    pc:{addIceCandidate: async c => received.push(c.candidate)},
    transportPost: (_, path, body) => new Promise(resolve => calls.push({body,resolve}))
  });
  const poll = flush();
  s.pendingLocalCands.push({candidate:"new"});
  const upload = flush();
  await flush();
  assert.equal(calls.length, 2);
  assert.equal(calls[1].body.Candidates[0].candidate, "new");
  const reply = (...list) => ({status:200, data:{Total:list.length, Candidates:list.map(candidate => ({candidate}))}});
  calls[1].resolve(reply("first", "second"));
  await upload;
  calls[0].resolve(reply("first"));
  await poll;
  assert.equal(s.trickleHostSince, 2);
  assert.deepEqual(received, ["first", "second"]);
});

test("phone relay profile is optional, credentials remain scoped to the supplied TURN endpoint", () => {
  const parse = runInNewContext(html.slice(html.indexOf("function privateRelay("), html.indexOf("function mediaFailure("))+"\nprivateRelay");
  assert.equal(parse(), null);
  assert.equal(parse("%zz"), null);
  const encode = r => encodeURIComponent(JSON.stringify(r));
  const profile = {urls:"turns:relay.example.org:443?transport=tcp", username:"test", credential:"sample"};
  assert.equal(parse(encode(profile)).urls, profile.urls);
  for (const urls of ["https://relay.example.org", "stun:a:443", "turn:a:443,turn:b:3478", "turn:a:443?transport=tcp#other"]) {
    assert.equal(parse(encode({...profile, urls})), null);
  }
  assert.equal(parse(encode({...profile, credential:""})), null);
});

test("WAN recovery includes both alternate ports and no relay allocation", () => {
  const urls = discoveryServers(true).flatMap(x => x.urls);
  assert.ok(urls.some(x => x.endsWith(":443")));
  assert.ok(urls.some(x => x.endsWith(":80")));
  assert.ok(urls.every(x => x.startsWith("stun:")));
  assert.ok(discoveryServers(false).flatMap(x => x.urls).every(x => x.endsWith(":3478")));
});

test("diagnostics distinguish an absent public route from a late route or a delayed control channel", () => {
  const { hasPublicCandidate, mediaFailure } = runInNewContext(
    html.slice(html.indexOf("function hasPublicCandidate"), html.indexOf("function mediaPath")) +
    "\n({hasPublicCandidate,mediaFailure})");
  const local = "a=candidate:1 1 udp 121 10.0.0.1 51023 typ host";
  assert.equal(hasPublicCandidate(local),false);
  assert.equal(hasPublicCandidate(local+"\r\na=candidate:2 1 udp 211 203.0.113.1 444 typ srflx"),true);
  assert.equal(hasPublicCandidate("candidate:3 1 udp 111 2001:db8::22 421 typ host"),true);
  assert.equal(hasPublicCandidate("candidate:4 1 udp 111 203.0.113.2 501 typ relay"),true);
  assert.equal(hasPublicCandidate("a=candidate:888 1 tcp 1518280447 192.168.1.9 47989 typ host tcptype passive"),false);
  assert.equal(hasPublicCandidate("a=candidate:888 1 tcp 1518280447 198.18.0.1 47989 typ host tcptype passive"),false);
  assert.equal(hasPublicCandidate("a=candidate:888 1 tcp 1518280447 203.0.113.9 8443 typ host tcptype passive"),true);
  const s = {target:{isWAN:true},peerState:{hasLocalSrflx:true,hasRemotePublic:false}};
  assert.match(mediaFailure(s),/电脑的公网/);
  s.pc = {iceConnectionState:"connected"};
  assert.match(mediaFailure(s),/控制通道/);
});

test("an ICE connection established on deadline gets one grace period, checking does not", async () => {
  for (const state of ["connected","completed","checking"]) {
    const timers = [];
    const s = {target:{isWAN:true}, attempt:1};
    const f = runInNewContext("(async()=>{" + html.slice(html.indexOf("  // Wait for the actual control channel"),html.indexOf("function firstFrameReady")) + ")", {
      s, session:s, pc:{iceConnectionState:state}, dc:{readyState:"connecting"},
      signal:new AbortController().signal, privateRelay:()=>null, ch:{}, peerState:{}, hasTurn:false,
      setTimeout:(cb,ms)=>timers.push({cb,ms}), clearTimeout:()=>{}, mediaFailure:()=>"timeout"
    });
    const result = f();
    timers.shift().cb();
    if (state==="checking") {
      await assert.rejects(result,/timeout/);
    } else {
      assert.equal(timers.shift().ms,2200);
      s.opened();
      await result;
    }
  }
});

test("host-provided relay is requested only on trusted WAN recovery and never persisted", async () => {
  const { webcrypto } = await import("node:crypto");
  const store = { seedHex:"19".repeat(32) };
  const requests = [];
  const { pairedRelay, LuXianCrypto } = runInNewContext(
    html.slice(html.indexOf("const LuXianCrypto ="), html.indexOf("const STORE_KEY")) +
    html.slice(html.indexOf("function privateRelay("),html.indexOf("function hasPublicCandidate")) +
    "\n({pairedRelay, LuXianCrypto})", {
      crypto:webcrypto, store, TextEncoder, TextDecoder,
      transportPost: async (_, path, body) => {
        requests.push({path,body});
        return { status:200, data:{Key:body.Key, Box:"11".repeat(64), Signature:"22".repeat(64)} };
      }
    });
  store.pubHex = LuXianCrypto.toHex(LuXianCrypto.publicKeyFromSeed(LuXianCrypto.fromHex(store.seedHex)));
  const ch = {DevicePub:store.pubHex,Nonce:"ab".repeat(32),PrivateRelay:true};
  const s = {ctrl:new AbortController(),target:{trusted:true,isWAN:true,pubKey:ch.DevicePub},
             retryWAN:true, failedSession:"cd".repeat(16)};
  for (const delta of [{retryWAN:false},{failedSession:""},{target:{...s.target,trusted:false}},
      {target:{...s.target,isWAN:false}},{target:{...s.target,pubKey:"00".repeat(32)}}]) {
    assert.equal(await pairedRelay({...s,...delta},ch),null);
  }
  assert.equal(await pairedRelay(s,{...ch,PrivateRelay:false}),null);
  assert.equal(requests.length,0);
  const before = JSON.stringify({s,store});
  assert.equal(await pairedRelay(s,ch),null);
  assert.equal(requests.length,1);
  assert.equal(requests[0].path,"/relay");
  assert.equal(requests[0].body.Key.length,130);
  assert.equal(requests[0].body.Signature.length,128);
  assert.ok(!JSON.stringify(requests).includes(store.seedHex));
  assert.equal(JSON.stringify({s,store}),before);
  s.ctrl.abort();
  assert.equal(await pairedRelay(s,ch),null);
  assert.equal(requests.length,1);
});
