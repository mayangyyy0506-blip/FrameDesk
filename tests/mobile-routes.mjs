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
