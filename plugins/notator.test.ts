import { afterAll, expect, test } from "bun:test";
import { serve } from "./notator/server";
import { once } from "node:events";
import { createInterface } from "node:readline";
import { spawn } from "node:child_process";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const bridge = serve(undefined, 0);
const url = "http://127.0.0.1:" + bridge.port;
afterAll(() => bridge.stop());
const rpc = (name: string, args: Record<string, unknown>) => ({
  jsonrpc: "2.0" as const,
  id: 1,
  method: "tools/call",
  params: { name: "notator_" + name, arguments: args },
});
async function call(name: string, args: Record<string, unknown>) {
  const res = await fetch(url + "/mcp", { method: "POST", body: JSON.stringify(rpc(name, args)) });
  const reply = (await res.json()) as {
    result: { isError?: boolean; content: { text: string; data?: string }[] };
  };
  return reply.result;
}
function info(reply: { content: { text: string }[] }) {
  return JSON.parse(reply.content[0].text);
}

function connect(pairing: string, draw: boolean) {
  const ws = new WebSocket(url.replace("http", "ws") + "/share?draw=" + Number(draw), {
    headers: { Authorization: "Bearer " + pairing.split("#")[1] },
  });
  return ws;
}
const png = Buffer.from(
  "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=",
  "base64",
);
function frame(id: string) {
  return Buffer.concat([Buffer.from([1]), Buffer.from(id), png]);
}
const paths = [
  [
    [0, 0],
    [1, 1],
  ],
];

test("private session, single-use pairing, checked image, read-only and revocation", async () => {
  const { session, pairing } = info(await call("connect", {}));
  const socket = connect(pairing, false);
  await once(socket, "message");
  const replay = connect(pairing, true);
  await once(replay, "error");
  const wait = call("wait", { session, after: 0 });
  const revision = crypto.randomUUID();
  socket.send(frame(revision));
  expect(info(await wait).checked).toBe(true);
  const read = await call("read", { session });
  expect(info(read).revision).toBe(revision);
  expect(read.content[1].data).toBe(png.toString("base64"));
  expect((await call("read", { session: pairing.split("#")[1] })).isError).toBe(true);
  expect((await call("draw", { session, revision, paths })).isError).toBe(true);
  await call("disconnect", { session });
  expect((await call("read", { session })).isError).toBe(true);
});

test("a drawing requires matching revision, bounded paths and iPad acknowledgement", async () => {
  const { session, pairing } = info(await call("connect", {}));
  const socket = connect(pairing, true);
  await once(socket, "message");
  const revision = crypto.randomUUID();
  socket.send(frame(revision));
  await once(socket, "message");
  for (const invalid of [
    [],
    [
      [
        [0, 0],
        [1, 2],
      ],
    ],
    [Array(513).fill([1, 0])],
  ]) {
    expect((await call("draw", { session, revision, paths: invalid })).isError).toBe(true);
  }
  expect((await call("draw", { session, revision: "old", paths })).isError).toBe(true);
  const draw = call("draw", { session, revision, paths });
  const [msg] = await once(socket, "message");
  expect(JSON.parse(msg.data)).toEqual({ revision, paths });
  socket.send("added");
  expect((await draw).isError).toBeUndefined();
  expect((await call("draw", { session, revision, paths })).isError).toBe(true);
  socket.close();
});

test("stdio client negotiates tools and receives a Claude channel event without a model", async () => {
  const child = spawn(process.execPath, [import.meta.dir + "/notator/server.ts"], {
    env: { ...process.env, NOTATOR_ORIGIN: url, NOTATOR_CHANNEL: "claude", T3CODE_THREAD_ID: "" },
  });
  const lines = createInterface({ input: child.stdout })[Symbol.asyncIterator]();
  const read = async () => {
    const line = await lines.next();
    if (line.done) throw Error("MCP exited early");
    return JSON.parse(line.value);
  };
  const send = (msg: object) => child.stdin.write(JSON.stringify(msg) + "\n");
  try {
    send({ jsonrpc: "2.0", id: 0, method: "initialize", params: { protocolVersion: "2025-06-18" } });
    expect((await read()).result.capabilities.experimental["claude/channel"]).toBeDefined();
    send({ jsonrpc: "2.0", id: 2, method: "tools/list" });
    expect((await read()).result.tools.length).toBe(5);
    send(rpc("connect", {}));
    const { pairing, session } = info((await read()).result);
    const socket = connect(pairing, false);
    await once(socket, "message");
    socket.send(frame(crypto.randomUUID()));
    expect((await read()).method).toBe("notifications/claude/channel");
    await call("disconnect", { session });
  } finally {
    child.stdin.end();
    child.kill();
  }
});

test("T3 adapter routes to the host thread and never puts session credentials in the command", async () => {
  const dir = mkdtempSync(join(tmpdir(), "notator-adapter-"));
  // The child has only this test executable on PATH.
  writeFileSync(join(dir, "t3"), '#!/bin/sh\nprintf "%s\\n" "$@" >&2\n', { mode: 0o700 });
  const child = spawn(process.execPath, [import.meta.dir + "/notator/server.ts"], {
    env: { PATH: dir, NOTATOR_ORIGIN: url, T3CODE_THREAD_ID: "test-thread" },
  });
  const replies = createInterface({ input: child.stdout })[Symbol.asyncIterator]();
  const args = createInterface({ input: child.stderr })[Symbol.asyncIterator]();
  try {
    child.stdin.write(JSON.stringify(rpc("connect", {})) + "\n");
    const reply = await replies.next();
    if (reply.done) throw Error("MCP exited early");
    const { session, pairing, wake } = info(JSON.parse(reply.value).result);
    expect(wake).toBe("t3");
    const socket = connect(pairing, false);
    await once(socket, "message");
    socket.send(frame(crypto.randomUUID()));
    for (const arg of ["thread", "send", "test-thread"]) expect((await args.next()).value).toBe(arg);
    const message = (await args.next()).value;
    expect(message).toContain("event 1");
    expect(message).not.toContain(session);
    expect(message).not.toContain(pairing);
    await call("disconnect", { session });
  } finally {
    child.stdin.end();
    child.kill();
    rmSync(dir, { recursive: true, force: true });
  }
});

test("automatic sharing keeps MCP local and closes the route with the last session", async () => {
  let closes = 0;
  const privateBridge = serve(undefined, 0, 3600000, {
    async open(port) {
      return "https://test.invalid:" + port;
    },
    close() {
      closes++;
    },
  });
  try {
    const pair = async () =>
      info(
        (
          (await (await privateBridge.rpc(rpc("connect", {}))).json()) as {
            result: { content: { text: string }[] };
          }
        ).result,
      );
    const a = await pair();
    const b = await pair();
    expect(a.pairing).toStartWith("https://test.invalid:" + privateBridge.port + "#");
    expect(a.session).not.toBe(b.session);
    const remote = await fetch("http://127.0.0.1:" + privateBridge.port + "/mcp", {
      method: "POST",
      body: JSON.stringify(rpc("connect", {})),
    });
    expect(remote.status).toBe(403);
    await privateBridge.rpc(rpc("disconnect", { session: a.session }));
    expect(closes).toBe(0);
    await privateBridge.rpc(rpc("disconnect", { session: b.session }));
    expect(closes).toBe(1);
  } finally {
    privateBridge.stop();
  }
});

test("failed private setup frees each slot so the student can reconnect", async () => {
  let attempts = 0;
  const privateBridge = serve(undefined, 0, 3600000, {
    async open() {
      if (++attempts <= 8) throw Error("Tailscale is offline");
      return "https://test.invalid";
    },
    close() {},
  });
  try {
    for (let i = 0; i < 9; i++) {
      const response = await privateBridge.rpc(rpc("connect", {}));
      const { result } = (await response.json()) as { result: { isError?: boolean } };
      expect(!!result.isError).toBe(i < 8);
    }
  } finally {
    privateBridge.stop();
  }
});

test("a brief pause clears ink, preserves the event counter and cannot upgrade drawing permission", async () => {
  const { session, pairing } = info(await call("connect", {}));
  const token = "b".repeat(64);
  function joinSession(auth: string, draw: number) {
    return new WebSocket(url.replace("http", "ws") + "/share?draw=" + draw, {
      headers: { Authorization: auth, "X-Notator-Resume": token },
    });
  }
  const first = joinSession("Bearer " + pairing.split("#")[1], 0);
  await once(first, "message");
  first.send(frame(crypto.randomUUID()));
  await once(first, "message");
  first.close(1001);
  await once(first, "close");
  expect((await call("read", { session })).isError).toBe(true);
  await once(joinSession("Resume " + "c".repeat(64), 1), "error");
  const next = joinSession("Resume " + token, 1);
  await once(next, "message");
  expect((await call("read", { session })).isError).toBe(true);
  next.send(frame(crypto.randomUUID()));
  await once(next, "message");
  const read = info(await call("read", { session }));
  expect(read.event).toBe(2);
  expect(read.drawing).toBe(false);
  next.close(1000);
  await once(next, "close");
  await once(joinSession("Resume " + token, 1), "error");
});

test("a disconnected iPad loses its resume grant when the grace period expires", async () => {
  const host = serve(undefined, 0, 60000, undefined, 50);
  const token = "a".repeat(64);
  const open = (auth: string) =>
    new WebSocket("ws://127.0.0.1:" + host.port + "/share", {
      headers: { Authorization: auth, "X-Notator-Resume": token },
    });
  try {
    const reply = (await (await host.rpc(rpc("connect", {}))).json()) as {
      result: { content: { text: string }[] };
    };
    const { session, pairing } = info(reply.result);
    const first = open("Bearer " + pairing.split("#")[1]);
    await once(first, "message");
    const wait = host.rpc(rpc("wait", { session, after: 0 }));
    first.close(1001);
    await once(first, "close");
    const ended = (await (await wait).json()) as typeof reply;
    expect(info(ended.result).ended).toBe(true);
    await once(open("Resume " + token), "error");
  } finally {
    host.stop();
  }
});
