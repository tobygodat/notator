# Share a Notator page with an agent

Ask in the conversation where you're studying.

> Connect to Notator. Ask me one counting question at a time. I'll write in Notator and tap Check Answer. Give me a hint if I get stuck. You may draw a small diagram in empty space.

1. Copy the pairing link the agent gives you. In the notebook, open **More Options → Share with Agent**. Paste the link and check the host.
2. Turn on **Allow saved drawings** only if you want the agent to add ink. Tap **Start Sharing**. The agent can now read a picture of each page you visit in this notebook, including the entire PDF page and right margin. Scratch Paper is separate.
3. Ask about the page in chat whenever you like. **Check Answer** requests feedback without typing. Wait for the tutor before changing the page. If you keep writing, the tutor may need a new check.
4. Each successful drawing adds terracotta strokes. Undo removes that drawing as one edit. You can erase it, lasso it, or keep it in the notebook and PDF export.
5. Choose **More Options → Stop Sharing**. Switching notebooks or backgrounding Notator also stops sharing. Saved ink stays. To change write permission, reconnect with a new link.

## Run the bridge

The bridge requires Bun and runs on the computer hosting the MCP server. It binds to 127.0.0.1 on port 49326. For a simulator on that computer, run from this repository.

```sh
bun plugins/notator/server.ts serve
```

For a physical iPad, provide a private HTTPS origin that forwards WebSockets to this port. For example, with Tailscale on both devices, check `tailscale serve status` and choose an unused HTTPS port. After approving the private route, run these in separate terminals, substituting the actual origin printed by Serve without its trailing slash.

```sh
tailscale serve --https=9444 http://127.0.0.1:49326
bun plugins/notator/server.ts serve https://YOUR-MAC.YOUR-TAILNET.ts.net:9444
```

Keep both processes running while studying. Stop each foreground command with Control-C. Limit the route to trusted devices. The bridge has no account login. Anyone with network access can create an empty session. Anyone with a conversation's session key can access its shared page and permitted tools. Never use a public Funnel or an unauthenticated internet tunnel.

## Connect the conversation

The portable plugin lives in [plugins/notator](../plugins/notator). It includes [the skill](../plugins/notator/skills/notator/SKILL.md) and [the stdio declaration](../plugins/notator/mcp.json). Hosts with their own MCP settings can run `bun /absolute/path/to/plugins/notator/server.ts` over stdio, with no `serve` argument. The working directory does not matter. The stdio process uses the local bridge by default. Set `NOTATOR_ORIGIN` only for a trusted remote bridge. A client with Streamable HTTP can use the bridge's `/mcp` endpoint directly.

- **T3 Code** can start or queue a turn when the stdio process has the current conversation's `T3CODE_THREAD_ID` and the local `t3` CLI. Keep that process alive. Do not hardcode a thread ID into shared settings.
- **Claude Code** can receive channel notifications when the stdio process has `NOTATOR_CHANNEL=claude` and the host has enabled the custom channel. Follow the [Claude Code channel requirements](https://code.claude.com/docs/en/channels-reference). A channel notification alone does not prove delivery.
- **Codex, Claude and other MCP clients** can call the tools directly. Without a push adapter, the agent must be waiting in `notator_wait` or resume from a chat message. A wait lasts at most 25 seconds. Repeated waits use host turn time and may consume model usage.
- **ChatGPT and other hosted clients** need a connector with a route to the bridge. A local plugin alone cannot provide that route. For ChatGPT, see the [private MCP tunnel and connection guide](https://developers.openai.com/apps-sdk/deploy/connect-chatgpt/). Use a private route or an authenticated gateway. This repository does not deploy one.

If the host only loads MCP tools, give it the skill instructions in the conversation. For a basic smoke test, ask it to call `notator_connect`, pair, and ask what is on the page. The tool response includes a private session key for subsequent calls and a separate one-use link for the iPad. Never paste the session key into the iPad field.

## Limits and failure behavior

- A pairing link expires in five minutes. A connected session ends after one hour. The bridge holds up to eight sessions and the latest image per session in memory. Disconnect releases the image. Already delivered content can remain in the chat or provider history.
- The iPad sends settled edits, typically after the 150 ms autosave debounce and 650 ms sharing delay. It sends the page immediately on a check when idle. No model call is made by the iPad. A host adapter can start a billed turn. “Check requested” confirms bridge receipt only.
- The longest edge is 1600 pixels. The PNG limit is 6 MiB. Images use simplified constant-width paths. Fine pencil texture, pressure and very small writing on oversized pages may differ from the canvas.
- `notator_draw` requires the latest revision from `notator_read`. Use top-left pixel coordinates. Limits are 32 paths, 2–512 points per path, 1024 points total and 4096 page points of total length. The app rejects stale revisions, invalid coordinates, active edits and selected lasso content. Success means the iPad applied the edit and requested normal autosave. A timeout is ambiguous. Read the page before retrying.
- The bridge has no library listing, notebook navigation, delete, replace or remote undo tools. After a disconnect, pair again.

Run protocol tests with `bun test plugins/notator.test.ts`. Swift simulator tests are in [AgentSharingTests.swift](../ios/Tests/NotatorAppTests/AgentSharingTests.swift).
