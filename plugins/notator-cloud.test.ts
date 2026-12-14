import { expect, test } from "bun:test";
import { gateway } from "./notator-cloud/gateway";

test("only fresh signed calls reach the private pairing service", async () => {
  const pair = (await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, [
    "sign",
    "verify",
  ])) as CryptoKeyPair;
  const pub = await crypto.subtle.exportKey("spki", pair.publicKey);
  let open = false;
  const host = gateway(Buffer.from(pub).toString("base64"), 0, {
    async open() {
      open = true;
      return "https://test.ts.net";
    },
    close() {
      open = false;
    },
  });
  const url = "http://127.0.0.1:" + host.port + "/notator";
  async function signed(action: string, args = {}, time = Date.now()) {
    const body = JSON.stringify({ action, args, time, nonce: crypto.randomUUID() });
    const sig = await crypto.subtle.sign(
      { name: "ECDSA", hash: "SHA-256" },
      pair.privateKey,
      new TextEncoder().encode(body),
    );
    return {
      method: "POST",
      headers: { "X-Notator-Signature": Buffer.from(sig).toString("base64") },
      body,
    };
  }
  try {
    const req = await signed("connect");
    expect((await fetch(url, { method: "POST", body: req.body })).status).toBe(401);
    expect((await fetch(url, { ...req, body: req.body + " " })).status).toBe(401);
    expect((await fetch(url, await signed("connect", {}, Date.now() - 90000))).status).toBe(401);
    expect(
      (await fetch(url, { ...req, headers: { ...req.headers, origin: "https://example.com" } })).status,
    ).toBe(401);
    expect(open).toBe(false);
    const response = await fetch(url, req);
    expect(response.headers.get("cache-control")).toBe("no-store");
    const { result } = (await response.json()) as { result: { content: { text: string }[] } };
    const { session, pairing } = JSON.parse(result.content[0].text);
    expect(pairing).toStartWith("https://test.ts.net#");
    expect(open).toBe(true);
    expect((await fetch(url, req)).status).toBe(401);
    expect((await fetch(url, await signed("disconnect", { session }))).ok).toBe(true);
    expect(open).toBe(false);
  } finally {
    host.stop();
  }
});

test("the local tab gets only its next check and unlinks on disconnect", async () => {
  const { createHash } = await import("node:crypto");
  const { once } = await import("node:events");
  const { serve } = await import("./notator/server");
  const { browserNotifications } = await import("./notator-cloud/gateway");
  const bridge = serve(undefined, 0);
  const browser = browserNotifications(bridge, 0);
  const origin = "chrome-extension://ncijidfijcpjnhbmhmgpnanjbfhnmkhj";
  const endpoint = "ws://127.0.0.1:" + browser.port + "/checks";
  const rpc = async (name: string, args = {}) => {
    const response = await bridge.rpc({
      jsonrpc: "2.0",
      id: 1,
      method: "tools/call",
      params: { name: "notator_" + name, arguments: args },
    });
    const body = (await response.json()) as { result: { content: { text: string }[] } };
    return JSON.parse(body.result.content[0].text);
  };
  try {
    await once(new WebSocket(endpoint, { headers: { Origin: "https://chatgpt.com" } }), "error");
    const { session, pairing } = await rpc("connect");
    const pin = pairing.split("#")[1];
    const tab = new WebSocket(endpoint, { headers: { Origin: origin } });
    await once(tab, "open");
    const nonce = "b".repeat(32);
    const proof = (who: string) =>
      createHash("sha256")
        .update(who + ":" + nonce + ":" + pin)
        .digest("hex");
    tab.send(nonce + ":" + proof("tab"));
    expect((await once(tab, "message"))[0].data).toBe(proof("bridge"));
    const other = new WebSocket(endpoint, { headers: { Origin: origin } });
    await once(other, "open");
    other.send(nonce + ":" + proof("tab"));
    expect((await once(other, "close"))[0].code).toBe(1008);
    const ipad = new WebSocket("ws://127.0.0.1:" + bridge.port + "/share", {
      headers: { Authorization: "Bearer " + pin },
    });
    await once(ipad, "message");
    const png = Buffer.from("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAw0AAAADUlEQVQ", "base64");
    const event = once(tab, "message");
    ipad.send(Buffer.concat([Buffer.from([1]), Buffer.from(crypto.randomUUID()), png]));
    expect((await event)[0].data).toBe("1");
    const closed = once(tab, "close");
    await rpc("disconnect", { session });
    expect((await closed)[0].code).toBe(1000);
  } finally {
    browser.stop(true);
    bridge.stop();
  }
});
