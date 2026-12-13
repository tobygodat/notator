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
const rpc = (name: string, args: object) => ({
  jsonrpc: "2.0",
  id: 1,
  method: "tools/call",
  params: { name: "notator_" + name, arguments: args },
});
async function call(name: string, args: object) {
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
