# Share a Notator page with an agent

## Install on a Mac

1. Install [Bun](https://bun.com) on the Mac and connect the Mac and iPad to the same [Tailscale network](https://tailscale.com/download). Use a network where you can enable Tailscale Serve.
2. Open **Install Notator.command** in the unpacked plugin folder. From a checkout, run `bun plugins/notator/setup.ts`. Setup detects Claude Code, Codex CLI and Claude Desktop. To limit setup, append the client names you want, such as `bun plugins/notator/setup.ts claude codex`.
3. Start a new Claude Code or Codex session. For Claude Desktop, quit and reopen the app. If your client asks to use Notator tools, review the prompt. No separate API key is required by Notator.

Setup installs the bridge in `~/.local/share/notator`. It links the Notator skill into the Claude Code and Codex skill directories. Claude Desktop receives instructions through MCP. Rerun setup to update. An existing, unrelated Notator entry is left alone. Socratic Tutor is a separate skill. You can also ask any connected agent to tutor you one question at a time.

## Study with Notator

In the conversation where you're studying, try “Use Socratic Tutor for combinatorics. I’ll answer in Notator.” Or give the tutor more detail.

> Connect to Notator. Ask me one counting question at a time. I'll write in Notator and tap Check Answer. Give me a hint if I get stuck. You may draw a small diagram in empty space.

1. Copy the pairing link the agent gives you. In the notebook, open **More Options → Share with Agent**. Paste the link and check the host.
2. Turn on **Allow saved drawings** only if you want the agent to add ink. Tap **Start Sharing**. The agent can now read a picture of each page you visit in this notebook, including the entire PDF page and right margin. Scratch Paper is separate.
3. Tap **Check Answer**, then drag a box around your answer with Pencil or a finger. Lift to submit. Choose **Whole Page** to send everything, or **×** to cancel. The box leaves no ink. Wait for feedback before editing again. This crops the submitted image only. Live sharing of the open page continues after your next edit.
4. Each successful drawing adds terracotta strokes. Undo removes that drawing as one edit. You can erase it, lasso it, or keep it in the notebook and PDF export.
5. Choose **More Options → Stop Sharing** to disconnect. Switching notebooks also stops sharing. Backgrounding Notator pauses the connection. Return within five minutes to resume sharing the same notebook. The Mac clears the image when it sees the disconnect. Saved ink stays. To change write permission, reconnect with a new link.

## How the automatic connection works

The client starts Notator on demand. Pairing creates a temporary private HTTPS address using Tailscale Serve. Only the iPad WebSocket is available there. MCP runs inside the client’s local process. The route closes after the last session disconnects or expires, or when the client closes the server. Keep the Mac awake and the conversation open. The pairing link is a credential. Copy the entire link, including the part after `#`. Do not open it as a web page.

If pairing fails, check Tailscale on both devices. On a new network, an administrator may need to [enable Serve](https://tailscale.com/kb/1312/serve). Request another link if the previous one expired. If your tutor has finished its turn and isn't listening, send “check Notator” in the same conversation.

## Cloud chats with Executor

In a chat with Executor enabled, try this prompt.

> Use Socratic Tutor with Executor’s Notator app. Reuse my pairing if active. Ask one combinatorics question at a time, show the question, then use Notator’s wait tool for Check Answer. Read my checked answer before giving a hint. Skip event setup.

Use the same iPad steps above. Keep the Mac awake and signed in. Both devices need Tailscale. The chat only needs access to the private Notator app through Executor. If the chat can't find it, check that its Executor connection includes Notator. Use `tools.notator.status({})` to check connectivity without opening a session. Keep the conversation on the same bridge. Sessions created by local MCP and Executor are separate.

### Link an Aside tab on the Mac

Load [Notator Tutor](../plugins/notator-browser) through **Extensions → Developer mode → Load unpacked** on the same Mac as the updated cloud bridge. Keep the folder in place and Developer mode enabled while using it. Use this prompt in a ChatGPT or Claude web conversation with Executor available.

> Connect to Notator through Executor and show me the full pairing link as plain text. I’m using the Notator Tutor browser extension. Ask one question at a time and end your turn after each question. Skip wait and watch. When I send a check, read the matching checked image before responding.

Pair the iPad as above. With the latest pairing link visible in that conversation, click **Notator Tutor → Link to Notator**. The **ON** badge means this specific tab is linked. Each Check Answer sends a short request with a check number to that chat. This uses a normal chat turn. Keep the Mac awake and the conversation open. Switching to a different tab is fine. Navigation or reloading the linked tab requires linking again.

Leave the message box empty. The extension skips a check if it detects a draft, an attachment or a running response. If you see **!**, open the extension for details, then retry. The composer can change when ChatGPT or Claude updates its website. If sending fails, type “check Notator” in the same chat. **Unlink conversation** stops browser messages. To revoke page access, use **Stop Sharing** on the iPad.

### Receiving checks while idle without an extension

For ChatGPT, use the prompt above. [ChatGPT Work’s documented triggers](https://help.openai.com/en/articles/10291617-scheduled-tasks-in-chatgpt) cover Gmail, Slack and GitHub. Connecting Executor alone cannot wake the conversation. If the tutor has finished its turn, send “check Notator” in that conversation. While the session is active, a completed check stays available until an edit or another submission replaces it.

For automatic wake in T3 Code, ask the tutor to use the **local** Notator MCP server. Confirm that pairing reports `wake=t3`. This path uses the current thread and skips Executor.

Only use the following steps on hosts that implement [MCP event subscriptions and webhook delivery](https://executor.sh/docs/mcp/events), can start a turn from the webhook and retain access to the paired session.

1. Call `tools.notator.connect({})`. Give the student only the pairing link. The returned `channel` identifies this pairing for notifications. Keep `session` private to this conversation.
2. Subscribe to [Executor events](https://executor.sh/docs/reference/skills/app-authoring/background-work-2) using `executor.app_event` filtered by `app=notator`, `event=answer.checked` and the exact `channel`. Clients supporting named events can select `notator.answer.checked` with that channel. Never put the session key in a trigger.
3. After the host confirms the subscription, call `tools.notator.watch({session, after: 0})` once. Use the last handled number instead of zero if already tutoring. A running workflow confirms the listener, not chat delivery.
4. When notified, ignore mismatched channels and duplicate or older numbers. Call `tools.notator.read({session})` and check that `checked` is true and `event` matches before assessing. Draw only when invited, relative to the returned image. Unsubscribe and disconnect at the end. Pairing again creates a new channel.

If the host cannot subscribe or resume with your session, use `wait` for up to 25 seconds per call while the turn is active. Once the turn ends, send “check Notator” in the paired chat. An event-triggered turn may use the host's model quota.

### One-time cloud setup for a Mac that already runs Funnel

1. Check `tailscale serve status --json`. This installer expects an existing public HTTPS Funnel on port 443, an unused `/notator` path and an unused loopback port 8788. The local installer above does not enable public access.
2. Deploy [the Executor app](../plugins/notator-cloud/executor) as a **private** app named Notator. In the deployment copy only, replace `YOUR-MAC.YOUR-TAILNET.ts.net` with the Funnel hostname. Include both SQL migrations and the package manifest. Keep the signing and encryption keys inside Executor. Anyone given use of this app could call the Mac through it.
3. Call `tools.notator.provision({})` once through Executor. Run `plugins/notator-cloud/install-mac.sh 'PUBLIC_KEY'` from the checkout, substituting the returned public verification key. This installs the bridge under `~/.local/share/notator-cloud` and a login service named `com.notator.cloud`. The installer adds just the signed gateway to the existing Funnel. Never point Funnel at the manual MCP server or the iPad WebSocket.
4. Confirm `tools.notator.status({})` succeeds and an unsigned request to the public path returns HTTP 401. Pair and read a test page. Stop Sharing to revoke access.

To disable cloud access, first verify the path still points to the Notator service. Remove just its handler with `tailscale funnel --https=443 --set-path=/notator off`. Disable the login service with `launchctl disable "gui/$(id -u)/com.notator.cloud"` and unload it with `launchctl bootout "gui/$(id -u)/com.notator.cloud"`. Check the other handlers remain in place.

## Manual bridge for development and HTTP clients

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

The [plugin](../plugins/notator) includes [the skill](../plugins/notator/skills/notator/SKILL.md) and [an automatic stdio declaration](../plugins/notator/mcp.json). Use `bun /absolute/path/to/plugins/notator/server.ts --auto` for the temporary private route. To use the separate manual bridge instead, run `bun /absolute/path/to/plugins/notator/server.ts` over stdio, with no `serve` argument. The working directory does not matter. The stdio process uses the local bridge by default. Set `NOTATOR_ORIGIN` only for a trusted remote bridge. A client with Streamable HTTP can use the bridge's `/mcp` endpoint directly.

- **T3 Code** can start or queue a turn when using `--auto --t3` and the stdio process has the current conversation's `T3CODE_THREAD_ID` and the local `t3` CLI. Keep that process alive. Do not hardcode a thread ID into shared settings.
- **Claude Code** can receive channel notifications when the stdio process has `NOTATOR_CHANNEL=claude` and the host has enabled the custom channel. For an interactive session, run `NOTATOR_CHANNEL=claude claude --dangerously-load-development-channels server:notator` and review the custom-channel prompt. This flag opts this server into experimental push delivery for that session. Follow the [Claude Code channel requirements](https://code.claude.com/docs/en/channels-reference). A channel notification alone does not prove delivery.
- **Codex, Claude and other MCP clients** can call the tools directly. Without a push adapter, the agent must be waiting in `notator_wait` or resume from a chat message. A wait lasts at most 25 seconds. Repeated waits use host turn time and may consume model usage.
- **ChatGPT and other hosted clients** can use [Executor](#cloud-chats-with-executor) where available. For a separate ChatGPT connection, see the [private MCP tunnel and connection guide](https://developers.openai.com/apps-sdk/deploy/connect-chatgpt/).

If the host only loads MCP tools, give it the skill instructions in the conversation. For a basic smoke test, ask it to call `notator_connect`, pair, and ask what is on the page. The tool response includes a private session key for subsequent calls and a separate one-use link for the iPad. Never paste the session key into the iPad field.

## Limits and failure behavior

- A pairing link expires in five minutes. A connected session ends after one hour, including time spent paused. The bridge holds up to eight sessions and the latest image per session in memory. Disconnect releases the image. Already delivered content can remain in the chat or provider history. After a network interruption the iPad retries automatically. If a check was interrupted, check it again once sharing resumes. A Mac restart, an expired session or an older bridge can require a fresh link.
- The iPad sends settled edits, typically after the 150 ms autosave debounce and 650 ms sharing delay. It sends the page immediately on a check when idle. No model call is made by the iPad. A host adapter can start a billed turn. “Check requested” confirms bridge receipt only.
- The longest edge is 1600 pixels. The PNG limit is 6 MiB. Images use simplified constant-width paths. Fine pencil texture, pressure and very small writing on oversized pages may differ from the canvas.
- `notator_draw` requires the latest revision from `notator_read`. Use top-left pixel coordinates. Limits are 32 paths, 2–512 points per path, 1024 points total and 4096 page points of total length. The app rejects stale revisions, invalid coordinates, active edits and selected lasso content. Success means the iPad applied the edit and requested normal autosave. A timeout is ambiguous. Read the page before retrying.
- The bridge has no library listing, notebook navigation, delete, replace or remote undo tools. After a disconnect, pair again.

Run protocol tests with `bun test plugins/notator.test.ts plugins/notator-cloud.test.ts`. Swift simulator tests are in [AgentSharingTests.swift](../ios/Tests/NotatorAppTests/AgentSharingTests.swift).
