// Hedy relay (protocol §6): forwards end-to-end encrypted control frames between a
// gateway and its apps, sends APNs pushes for the gateway, and hands out TURN
// credentials. It never sees plaintext.
import { DurableObject } from "cloudflare:workers";

export interface Env {
  HOUSEHOLD: DurableObjectNamespace<Household>;
  APNS_TOPICS: string;
  APNS_KEY?: string;
  APNS_KEY_ID?: string;
  APNS_TEAM_ID?: string;
  TURN_KEY_ID?: string;
  TURN_KEY_TOKEN?: string;
  /** Gateway ids allowed to use the relay and TURN (comma-separated). Unset: every
   * gateway. Push stays open to all gateways so self-hosted relays can use it. */
  RELAY_GATEWAYS?: string;
  /** Pushes one gateway may send per hour (default 300). */
  PUSH_PER_HOUR?: string;
}

const GW_RE = /^[A-Za-z0-9_-]{22}$/; // 16 bytes, base64url

export default {
  async fetch(req: Request, env: Env): Promise<Response> {
    const url = new URL(req.url);
    const m = url.pathname.match(/^\/v1\/(gateway|app|push|turn)\/([A-Za-z0-9_-]+)$/);
    if (!m || !GW_RE.test(m[2])) {
      return url.pathname === "/" ? new Response("hedy relay\n") : new Response("not found\n", { status: 404 });
    }
    if (m[1] !== "push" && env.RELAY_GATEWAYS) {
      const allowed = env.RELAY_GATEWAYS.split(",").map((s) => s.trim());
      if (!allowed.includes(m[2])) return new Response("this relay serves its own gateways; use push only\n", { status: 403 });
    }
    const stub = env.HOUSEHOLD.get(env.HOUSEHOLD.idFromName(m[2]));
    return stub.fetch(req);
  },
} satisfies ExportedHandler<Env>;

/** `at`: when the gateway connection was accepted (absent on ones accepted before it was recorded). */
type Attachment = { role: "gw"; at?: number } | { role: "app"; conn: number };

async function sha256Hex(s: string): Promise<string> {
  const d = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(s));
  return [...new Uint8Array(d)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

function bearer(req: Request): string | null {
  const h = req.headers.get("Authorization") ?? "";
  return h.startsWith("Bearer ") && h.length > 30 ? h.slice(7) : null;
}

export class Household extends DurableObject<Env> {
  private jwt?: { token: string; at: number };

  /** The gateway token is trusted on first use and bound to this gateway id. */
  private async authorize(req: Request): Promise<boolean> {
    const token = bearer(req);
    if (!token) return false;
    const hash = await sha256Hex(token);
    const known = await this.ctx.storage.get<string>("token");
    if (!known) {
      await this.ctx.storage.put("token", hash);
      return true;
    }
    return known === hash;
  }

  async fetch(req: Request): Promise<Response> {
    const kind = new URL(req.url).pathname.split("/")[2];
    switch (kind) {
      case "gateway":
        return this.acceptGateway(req);
      case "app":
        return this.acceptApp(req);
      case "push":
        if (req.method !== "POST" || !(await this.authorize(req))) return new Response("forbidden\n", { status: 403 });
        if (!(await this.withinPushLimit())) return Response.json({ error: "push rate limit" }, { status: 429 });
        return this.push(req);
      case "turn":
        if (req.method !== "POST" || !(await this.authorize(req))) return new Response("forbidden\n", { status: 403 });
        return this.turn(req);
    }
    return new Response("not found\n", { status: 404 });
  }

  private upgrade(req: Request): [WebSocket, WebSocket] | null {
    if (req.headers.get("Upgrade")?.toLowerCase() !== "websocket") return null;
    const pair = new WebSocketPair();
    return [pair[0], pair[1]];
  }

  private async acceptGateway(req: Request): Promise<Response> {
    if (!(await this.authorize(req))) return new Response("forbidden\n", { status: 403 });
    const ws = this.upgrade(req);
    if (!ws) return new Response("websocket expected\n", { status: 426 });
    // One gateway connection at a time: the newest wins. A replaced connection
    // whose gateway is gone (rebooted, new cellular address) never completes the
    // close handshake and stays in getWebSockets("gw"); gateway() skips it.
    for (const old of this.ctx.getWebSockets("gw")) {
      try {
        old.close(4000, "replaced");
      } catch {}
    }
    this.ctx.acceptWebSocket(ws[1], ["gw"]);
    ws[1].serializeAttachment({ role: "gw", at: Date.now() } satisfies Attachment);
    return new Response(null, { status: 101, webSocket: ws[0] });
  }

  private async acceptApp(req: Request): Promise<Response> {
    const ws = this.upgrade(req);
    if (!ws) return new Response("websocket expected\n", { status: 426 });
    if (this.ctx.getWebSockets("app").filter(isOpen).length >= 16) return new Response("busy\n", { status: 429 });
    const next = ((await this.ctx.storage.get<number>("conn")) ?? 0) % 0xffffffff + 1;
    await this.ctx.storage.put("conn", next);
    this.ctx.acceptWebSocket(ws[1], ["app", `app:${next}`]);
    ws[1].serializeAttachment({ role: "app", conn: next } satisfies Attachment);
    return new Response(null, { status: 101, webSocket: ws[0] });
  }

  /** The newest open gateway connection. */
  private gateway(except?: WebSocket): WebSocket | undefined {
    let best: WebSocket | undefined, bestAt = -1;
    for (const ws of this.ctx.getWebSockets("gw")) {
      if (ws === except || !isOpen(ws)) continue;
      const at = (ws.deserializeAttachment() as { at?: number } | null)?.at ?? 0;
      if (at > bestAt) [best, bestAt] = [ws, at];
    }
    return best;
  }

  async webSocketMessage(ws: WebSocket, message: string | ArrayBuffer): Promise<void> {
    if (typeof message === "string") return; // protocol frames are binary
    const a = ws.deserializeAttachment() as Attachment;
    const data = new Uint8Array(message);
    if (a.role === "app") {
      const gw = this.gateway();
      if (!gw) {
        ws.close(4004, "gateway offline");
        return;
      }
      const out = new Uint8Array(4 + data.length);
      new DataView(out.buffer).setUint32(0, a.conn);
      out.set(data, 4);
      if (!trySend(gw, out)) ws.close(4004, "gateway offline");
      return;
    }
    if (data.length < 4) return;
    const conn = new DataView(data.buffer, data.byteOffset).getUint32(0);
    const target = this.ctx.getWebSockets(`app:${conn}`)[0];
    if (!target || !isOpen(target)) {
      if (data.length > 4) trySend(ws, new Uint8Array(data.subarray(0, 4))); // tell the gateway it is gone
      return;
    }
    if (data.length === 4) target.close(1000, "closed by gateway");
    else trySend(target, data.subarray(4));
  }

  async webSocketClose(ws: WebSocket, code: number): Promise<void> {
    const a = ws.deserializeAttachment() as Attachment | null;
    if (a?.role === "app") {
      const gw = this.gateway();
      if (gw) {
        const b = new Uint8Array(4);
        new DataView(b.buffer).setUint32(0, a.conn);
        trySend(gw, b);
      }
    } else if (a?.role === "gw" && code !== 4000 && !this.gateway(ws)) {
      // Only when no newer gateway connection took over.
      for (const app of this.ctx.getWebSockets("app")) {
        try {
          app.close(4004, "gateway offline");
        } catch {}
      }
    }
    try {
      ws.close(code === 1005 ? 1000 : code, "bye");
    } catch {}
  }

  async webSocketError(ws: WebSocket): Promise<void> {
    await this.webSocketClose(ws, 1011);
  }

  // ---- APNs ----

  /** A fixed one-hour window per gateway. */
  private async withinPushLimit(): Promise<boolean> {
    const limit = Number(this.env.PUSH_PER_HOUR ?? 300);
    const now = Date.now();
    const w = (await this.ctx.storage.get<{ start: number; n: number }>("pushWindow")) ?? { start: now, n: 0 };
    if (now - w.start >= 3600_000) {
      w.start = now;
      w.n = 0;
    }
    if (w.n >= limit) return false;
    w.n++;
    await this.ctx.storage.put("pushWindow", w);
    return true;
  }

  /**
   * The relay's one APNs provider token, kept by the Household named
   * APNS_TOKEN_OWNER (never a gateway id). APNs rejects a key whose token is
   * replaced more often than every 20 minutes, so every gateway's pushes share
   * it instead of each Household signing its own. `rejected`: APNs refused this
   * token as expired; sign a new one unless it is under a minute old.
   */
  async providerToken(rejected?: string): Promise<string> {
    const now = Math.floor(Date.now() / 1000);
    let t = this.jwt ?? (await this.ctx.storage.get<{ token: string; at: number }>("apnsToken"));
    const stale = !t || now - t.at >= 40 * 60 || (rejected === t.token && now - t.at >= 60);
    if (stale) {
      t = { token: await signProviderToken(this.env, now), at: now };
      await this.ctx.storage.put("apnsToken", t);
    }
    this.jwt = t;
    return t!.token;
  }

  private async push(req: Request): Promise<Response> {
    type Body = { token: string; topic: string; type: "voip" | "alert"; sandbox?: boolean; payload: unknown; collapse?: string };
    let b: Body;
    try {
      b = await req.json<Body>();
    } catch {
      return Response.json({ error: "bad json" }, { status: 400 });
    }
    if (!this.env.APNS_KEY || !this.env.APNS_KEY_ID || !this.env.APNS_TEAM_ID) {
      return Response.json({ error: "APNs is not configured on this relay; set push= on the gateway" }, { status: 501 });
    }
    const topics = this.env.APNS_TOPICS.split(",").map((s) => s.trim());
    const base = b.topic?.replace(/\.voip$/, "");
    if (!/^[0-9a-f]{64,200}$/i.test(b.token ?? "") || !topics.includes(base) || !["voip", "alert"].includes(b.type)) {
      return Response.json({ error: "bad request" }, { status: 400 });
    }
    const body = JSON.stringify(b.payload ?? {});
    if (body.length > (b.type === "voip" ? 5120 : 4096)) return Response.json({ error: "payload too large" }, { status: 413 });
    const host = b.sandbox ? "api.sandbox.push.apple.com" : "api.push.apple.com";
    const owner = this.env.HOUSEHOLD.get(this.env.HOUSEHOLD.idFromName(APNS_TOKEN_OWNER));
    const jwt = await owner.providerToken();
    const headers: Record<string, string> = {
      authorization: `bearer ${jwt}`,
      "apns-push-type": b.type,
      "apns-topic": b.type === "voip" ? `${base}.voip` : base,
      "apns-priority": "10",
      "apns-expiration": b.type === "voip" ? "0" : String(Math.floor(Date.now() / 1000) + 86400),
      "content-type": "application/json",
    };
    if (b.collapse) headers["apns-collapse-id"] = b.collapse.slice(0, 64);
    const r = await fetch(`https://${host}/3/device/${b.token}`, { method: "POST", headers, body });
    const text = await r.text();
    if (r.status === 403 && text.includes("ExpiredProviderToken")) await owner.providerToken(jwt);
    return Response.json({ status: r.status, apnsId: r.headers.get("apns-id"), reason: text ? safeReason(text) : undefined }, { status: r.ok ? 200 : 502 });
  }

  // ---- TURN ----

  private async turn(req: Request): Promise<Response> {
    const { TURN_KEY_ID, TURN_KEY_TOKEN } = this.env;
    if (!TURN_KEY_ID || !TURN_KEY_TOKEN) return Response.json({ error: "TURN is not configured" }, { status: 501 });
    const ttl = Math.min(Number(new URL(req.url).searchParams.get("ttl") ?? 3600), 86400);
    const r = await fetch(`https://rtc.live.cloudflare.com/v1/turn/keys/${TURN_KEY_ID}/credentials/generate-ice-servers`, {
      method: "POST",
      headers: { Authorization: `Bearer ${TURN_KEY_TOKEN}`, "Content-Type": "application/json" },
      body: JSON.stringify({ ttl }),
    });
    // Buffered so the gateway gets a Content-Length body (no chunked decoding).
    return new Response(await r.text(), { status: r.status, headers: { "content-type": "application/json", "cache-control": "no-store" } });
  }
}

function isOpen(ws: WebSocket): boolean {
  return ws.readyState === WebSocket.OPEN;
}

/** send() throws on a socket that is closing; the caller treats that as gone. */
function trySend(ws: WebSocket, data: ArrayBuffer | ArrayBufferView): boolean {
  try {
    ws.send(data);
    return true;
  } catch {
    return false;
  }
}

/** Not a gateway id (those are 22 characters), so no request can reach it. */
const APNS_TOKEN_OWNER = "apns";

async function signProviderToken(env: Env, now: number): Promise<string> {
  const { APNS_KEY, APNS_KEY_ID, APNS_TEAM_ID } = env;
  if (!APNS_KEY || !APNS_KEY_ID || !APNS_TEAM_ID) throw new Error("APNs is not configured");
  const der = Uint8Array.from(atob(APNS_KEY.replace(/-----[^-]+-----|\s/g, "")), (c) => c.charCodeAt(0));
  const key = await crypto.subtle.importKey("pkcs8", der, { name: "ECDSA", namedCurve: "P-256" }, false, ["sign"]);
  const b64u = (b: ArrayBuffer | Uint8Array) =>
    btoa(String.fromCharCode(...new Uint8Array(b))).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
  const enc = (o: object) => b64u(new TextEncoder().encode(JSON.stringify(o)));
  const input = `${enc({ alg: "ES256", kid: APNS_KEY_ID })}.${enc({ iss: APNS_TEAM_ID, iat: now })}`;
  const sig = await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, key, new TextEncoder().encode(input));
  return `${input}.${b64u(sig)}`;
}

function safeReason(text: string): string | undefined {
  try {
    return (JSON.parse(text) as { reason?: string }).reason;
  } catch {
    return undefined;
  }
}
