import { createHash, createPublicKey, verify } from "node:crypto";
import { serve } from "../notator/server";
import { Tailnet } from "../notator/tailnet";

const browserOrigin = "chrome-extension://ncijidfijcpjnhbmhmgpnanjbfhnmkhj";
type Listener = { unsubscribe?: () => void };

// Keep browser notifications off the Funnel. Neither side sends the pairing credential.
export function browserNotifications(bridge: ReturnType<typeof serve>, port = 8789) {
  return Bun.serve<Listener>({
    hostname: "127.0.0.1",
    port,
    fetch(req, server) {
      if (
        req.headers.get("origin") === browserOrigin &&
        new URL(req.url).pathname === "/checks" &&
        server.upgrade(req, { data: {} })
      )
        return;
      return new Response(null, { status: 403 });
    },
    websocket: {
      idleTimeout: 55,
      sendPings: false,
      maxPayloadLength: 180,
      message(ws, message) {
        if (ws.data.unsubscribe && message === "ping") return void ws.send("pong");
        if (
          ws.data.unsubscribe ||
          typeof message !== "string" ||
          !/^[a-f0-9]{32}:[a-f0-9]{64}$/.test(message)
        ) {
          return ws.close(1008);
        }
        const [nonce, proof] = message.split(":");
        const hash = (side: string, pin: string) =>
          createHash("sha256")
            .update(side + ":" + nonce + ":" + pin)
            .digest("hex");
        let receipt = "";
        ws.data.unsubscribe = bridge.observe(
          (pin) => {
            if (hash("tab", pin) !== proof) return false;
            receipt = hash("bridge", pin);
            return true;
          },
          (event) => {
            if (event === null) ws.close(1000);
            else ws.send(String(event));
          },
        );
        if (!ws.data.unsubscribe) return ws.close(1008);
        ws.send(receipt);
      },
      close(ws) {
        ws.data.unsubscribe?.();
      },
    },
  });
}

export function gateway(
  publicKey: string,
  port = 8788,
  route: Pick<Tailnet, "open" | "close"> = new Tailnet(),
  browserPort = 0,
) {
  const key = createPublicKey({ key: Buffer.from(publicKey, "base64"), format: "der", type: "spki" });
  if (key.asymmetricKeyDetails?.namedCurve !== "prime256v1") throw Error("Expected a P-256 public key");
  const used = new Map<string, number>();
  const bridge = serve(undefined, 0, 3600_000, route);
  const browser = browserNotifications(bridge, browserPort);
  const http = Bun.serve({
    hostname: "127.0.0.1",
    port,
    idleTimeout: 35,
    maxRequestBodySize: 128 * 1024,
    async fetch(req) {
      const deny = () => new Response(null, { status: 401 });
      if (req.method !== "POST" || req.headers.has("origin")) return deny();
      const signature = req.headers.get("x-notator-signature");
      if (!signature || !/^[A-Za-z0-9+/]{86}==$/.test(signature)) return deny();
      const raw = await req.text();
      if (
        !verify(
          "sha256",
          Buffer.from(raw),
          { key, dsaEncoding: "ieee-p1363" },
          Buffer.from(signature, "base64"),
        )
      )
        return deny();
      const { time, nonce, action, args } = JSON.parse(raw);
      const now = Date.now();
      if (
        !Number.isSafeInteger(time) ||
        Math.abs(time - now) > 60_000 ||
        typeof nonce !== "string" ||
        used.has(nonce)
      )
        return deny();
      for (const [token, expires] of used) if (expires < now) used.delete(token);
      used.set(nonce, time + 60_000);
      if (action === "status") return Response.json({ ok: true });
      const reply = await bridge.rpc({
        jsonrpc: "2.0",
        id: 1,
        method: "tools/call",
        params: { name: "notator_" + action, arguments: args },
      });
      reply.headers.set("cache-control", "no-store");
      return reply;
    },
  });
  return {
    port: http.port,
    browserPort: browser.port,
    stop() {
      browser.stop(true);
      http.stop(true);
      bridge.stop();
    },
  };
}

if (import.meta.main) {
  const host = gateway(Bun.argv[2], 8788, new Tailnet(), 8789);
  for (const signal of ["SIGTERM", "SIGINT"] as const) process.once(signal, () => host.stop());
}
