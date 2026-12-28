// LuXian Stateless WAN Signaling Relay (Cloudflare Worker + Durable Object)
// Zero user accounts, zero database, zero media traffic (video/audio stay P2P WebRTC).
// Free tier handles 100,000 requests/day. All payloads remain Ed25519 end-to-end signed.

export class RelayRoom {
  constructor(state) {
    this.state = state;
    this.hostWaiter = null;       // { resolve, timer }
    this.pendingQueue = [];       // [{ id, path, body, resolve, timer }]
    this.inFlight = new Map();    // id -> { resolve, timer }
    this.mobileAsset = null;      // Cached mobile HTML uploaded by Host on register
  }

  async fetch(request) {
    const url = new URL(request.url);
    const role = url.searchParams.get("role") || "";

    if (request.method === "OPTIONS") {
      return new Response(null, { status: 204, headers: corsHeaders() });
    }

    // Host uploads its embedded mobile UI HTML once so 5G clients get the exact latest UI over trusted HTTPS
    if (role === "upload-mobile" && request.method === "POST") {
      const html = await request.text();
      if (html.length > 0 && html.length <= 250000) {
        this.mobileAsset = html;
      }
      return jsonResp(200, { ok: true });
    }

    // Phone loads /mobile over Cloudflare's trusted HTTPS when away on 5G
    if (role === "mobile" && request.method === "GET") {
      if (!this.mobileAsset) {
        return new Response(
          "<!doctype html><meta charset=utf-8><meta name=viewport content='width=device-width,initial-scale=1'>" +
          "<body style='background:#090f1c;color:#f8fafc;font-family:sans-serif;padding:28px;line-height:1.7'>" +
          "<h2>电脑端尚未上线外网中继</h2><p>请确认家里电脑已打开璐线并开启「外网穿透」，几秒后刷新重试。</p></body>",
          { status: 503, headers: { "Content-Type": "text/html; charset=utf-8", "Cache-Control": "no-store" } }
        );
      }
      return new Response(this.mobileAsset, {
        status: 200,
        headers: { "Content-Type": "text/html; charset=utf-8", "Cache-Control": "no-store" }
      });
    }

    // Host long-polls for incoming client requests (/challenge, /pair, /bye)
    if (role === "host-poll" && request.method === "POST") {
      if (this.pendingQueue.length > 0) {
        const job = this.pendingQueue.shift();
        this.inFlight.set(job.id, { resolve: job.resolve, timer: job.timer });
        return jsonResp(200, { id: job.id, path: job.path, body: job.body });
      }
      if (this.hostWaiter) {
        clearTimeout(this.hostWaiter.timer);
        this.hostWaiter.resolve(jsonResp(204, {}));
        this.hostWaiter = null;
      }
      return new Promise((resolve) => {
        const timer = setTimeout(() => {
          if (this.hostWaiter && this.hostWaiter.resolve === resolve) this.hostWaiter = null;
          resolve(new Response(null, { status: 204 }));
        }, 25000);
        this.hostWaiter = { resolve, timer };
      });
    }

    // Host posts back the HTTP status + JSON body for a polled request
    if (role === "host-reply" && request.method === "POST") {
      let msg;
      try { msg = await request.json(); } catch { return jsonResp(400, { error: "bad_json" }); }
      const entry = this.inFlight.get(msg.id);
      if (entry) {
        clearTimeout(entry.timer);
        this.inFlight.delete(msg.id);
        entry.resolve(new Response(msg.body || "{}", {
          status: msg.status || 200,
          headers: { "Content-Type": "application/json", "Cache-Control": "no-store", ...corsHeaders() }
        }));
      }
      return jsonResp(200, { ok: true });
    }

    // Client (Phone / Remote PC) sends /challenge, /pair, or /bye
    if (role === "client" && request.method === "POST") {
      const path = url.searchParams.get("path") || "/challenge";
      const body = await request.text();
      if (body.length > 131072) return jsonResp(413, { error: "too_large" });
      const id = crypto.randomUUID();
      const timeoutMs = path === "/pair" ? 55000 : 12000;

      return new Promise((resolve) => {
        const timer = setTimeout(() => {
          this.pendingQueue = this.pendingQueue.filter((j) => j.id !== id);
          this.inFlight.delete(id);
          resolve(jsonResp(504, { error: "host_offline", detail: "家里电脑未在线或未开启外网穿透" }));
        }, timeoutMs);

        if (this.hostWaiter) {
          const w = this.hostWaiter;
          this.hostWaiter = null;
          clearTimeout(w.timer);
          this.inFlight.set(id, { resolve, timer });
          w.resolve(jsonResp(200, { id, path, body }));
        } else {
          this.pendingQueue.push({ id, path, body, resolve, timer });
        }
      });
    }

    return jsonResp(404, { error: "not_found" });
  }
}

function corsHeaders() {
  return {
    "Access-Control-Allow-Origin": "*",
    "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
    "Access-Control-Allow-Headers": "Content-Type"
  };
}

function jsonResp(status, obj) {
  return new Response(JSON.stringify(obj), {
    status,
    headers: { "Content-Type": "application/json", "Cache-Control": "no-store", ...corsHeaders() }
  });
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (request.method === "OPTIONS") {
      return new Response(null, { status: 204, headers: corsHeaders() });
    }
    if (url.pathname === "/health" || url.pathname === "/") {
      return jsonResp(200, { ok: true, service: "luxian-wan-relay" });
    }
    // Routes: /r/<deviceID>/(poll|reply|upload-mobile|mobile|challenge|pair|bye)
    const m = url.pathname.match(/^\/r\/([A-Za-z0-9_-]{8,64})\/(poll|reply|upload-mobile|mobile|challenge|pair|bye)$/);
    if (!m) return jsonResp(404, { error: "not_found" });
    const [, roomKey, action] = m;
    const id = env.RELAY_ROOM.idFromName(roomKey.toLowerCase());
    const stub = env.RELAY_ROOM.get(id);

    const forwardUrl = new URL("https://relay.internal/");
    if (action === "poll") forwardUrl.searchParams.set("role", "host-poll");
    else if (action === "reply") forwardUrl.searchParams.set("role", "host-reply");
    else if (action === "upload-mobile") forwardUrl.searchParams.set("role", "upload-mobile");
    else if (action === "mobile") forwardUrl.searchParams.set("role", "mobile");
    else {
      forwardUrl.searchParams.set("role", "client");
      forwardUrl.searchParams.set("path", "/" + action);
    }
    return stub.fetch(new Request(forwardUrl.toString(), {
      method: request.method,
      headers: request.headers,
      body: request.method === "GET" || request.method === "HEAD" ? undefined : request.body
    }));
  }
};
