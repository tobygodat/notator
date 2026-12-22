# Share a Notator page with an agent

## Install on a Mac

1. Install [Bun](https://bun.com) and connect the Mac and iPad to the same [Tailscale network](https://tailscale.com/download). An administrator may need to [enable Serve](https://tailscale.com/kb/1312/serve).
2. Open **Install Notator.command** in the unpacked plugin folder, or run `bun plugins/notator/setup.ts` from a checkout. Setup detects Claude Code, Codex CLI and Claude Desktop. Append client names to limit it, such as `bun plugins/notator/setup.ts claude codex`.
3. Start a new Claude Code or Codex session, or quit and reopen Claude Desktop.

Setup installs the bridge in `~/.local/share/notator` and links the Notator skill into Claude Code and Codex. Rerun it to update. An existing, unrelated Notator entry is left alone.

Ask the agent to connect to Notator, then paste its link in **More Options → Share with Agent** on the iPad. Treat the link as a credential. Copy all of it, including the part after `#`, and don't open it as a web page. Keep the Mac awake and the conversation open.

## Cloud chats with Executor

A hosted chat needs access to the private Notator app through Executor. `tools.notator.status({})` checks connectivity without opening a session. Sessions created by local MCP and by Executor are separate, so keep a conversation on one bridge.

### Link an Aside tab on the Mac

Load [Notator Tutor](../plugins/notator-browser) through **Extensions → Developer mode → Load unpacked** on the Mac that runs the cloud bridge. Pair through Executor, then click **Notator Tutor → Link to Notator** while the latest pairing link is visible in that chat.

Each Check Answer sends a short message to that chat and uses a normal chat turn. Navigating or reloading the tab requires linking again. The extension skips a check if the message box has a draft or attachment, or a response is running. ChatGPT or Claude website updates can break sending. If that happens, type "check Notator".

### Receiving checks while idle

Connecting Executor alone cannot wake a ChatGPT or Claude conversation. If the tutor has finished its turn, send "check Notator". For automatic wake in T3 Code, use the **local** MCP server and confirm that pairing reports `wake=t3`.

Hosts that implement [MCP event subscriptions](https://executor.sh/docs/mcp/events), can start a turn from the webhook and keep access to the paired session can instead:

1. Call `tools.notator.connect({})` and keep `session` private to the conversation.
2. Subscribe to `executor.app_event` filtered by `app=notator`, `event=answer.checked` and the exact `channel`. Never put the session key in a trigger.
3. Call `tools.notator.watch({session, after: 0})` once, using the last handled number if already tutoring. A running workflow confirms the listener, not chat delivery.
4. On each event, ignore other channels and older numbers. Call `tools.notator.read({session})` and check that `checked` is true and `event` matches.

### One-time cloud setup for a Mac that already runs Funnel

1. Check `tailscale serve status --json`. The installer expects an existing public HTTPS Funnel on port 443, an unused `/notator` path and an unused loopback port 8788.
2. Deploy [the Executor app](../plugins/notator-cloud/executor) as a **private** app named Notator. In the deployment copy only, replace `YOUR-MAC.YOUR-TAILNET.ts.net` with the Funnel hostname. Include both SQL migrations and the package manifest. Anyone given use of this app could call the Mac through it.
3. Call `tools.notator.provision({})` once. Run `plugins/notator-cloud/install-mac.sh 'PUBLIC_KEY'` with the returned key. This installs `~/.local/share/notator-cloud` and a login service named `com.notator.cloud`. Never point Funnel at the manual MCP server or the iPad WebSocket.
4. Confirm that `tools.notator.status({})` succeeds and an unsigned request to the public path returns HTTP 401.

To disable cloud access, check that the path still points to Notator, then run:

```sh
tailscale funnel --https=443 --set-path=/notator off
launchctl disable "gui/$(id -u)/com.notator.cloud"
launchctl bootout "gui/$(id -u)/com.notator.cloud"
```

Check that the other handlers remain in place.

## Manual bridge for development and HTTP clients

The bridge binds to 127.0.0.1 on port 49326. For a simulator on the same computer:

```sh
bun plugins/notator/server.ts serve
```

For a physical iPad, choose an unused HTTPS port and run these in separate terminals, using the origin Serve prints without its trailing slash:

```sh
tailscale serve --https=9444 http://127.0.0.1:49326
bun plugins/notator/server.ts serve https://YOUR-MAC.YOUR-TAILNET.ts.net:9444
```

The bridge has no account login. Anyone with network access can create an empty session, and anyone with a session key can use its shared page and permitted tools. Limit the route to trusted devices. Never use a public Funnel or an unauthenticated tunnel.

## Connect other clients

Use `bun /absolute/path/to/plugins/notator/server.ts --auto` for the temporary private route. Omit `--auto` to use the manual bridge over stdio, or connect to its `/mcp` endpoint with Streamable HTTP. Set `NOTATOR_ORIGIN` only for a trusted remote bridge.

- **T3 Code** can start or queue a turn with `--auto --t3` when the process has the conversation's `T3CODE_THREAD_ID` and the local `t3` CLI. Don't hardcode a thread ID in shared settings.
- **Claude Code** can receive experimental channel notifications. Run `NOTATOR_CHANNEL=claude claude --dangerously-load-development-channels server:notator`. See the [channel requirements](https://code.claude.com/docs/en/channels-reference).
- **Other MCP clients** must be waiting in `notator_wait` or resume from a chat message. Repeated waits use host turn time and may consume model usage.
- **ChatGPT without Executor**: see the [private MCP connection guide](https://developers.openai.com/apps-sdk/deploy/connect-chatgpt/).

## Limits

- A pairing link expires in five minutes. A session ends after one hour, including paused time. The bridge holds up to eight sessions and only the latest image of each, in memory. Images already delivered can remain in chat or provider history.
- Shared images use simplified constant-width strokes. Pencil texture, pressure and very small writing may differ from the canvas.
- A `notator_draw` timeout is ambiguous. Read the page before retrying.

Run protocol tests with `bun test plugins/notator.test.ts plugins/notator-cloud.test.ts`.
