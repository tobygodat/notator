import { existsSync } from "node:fs";

const mac = "/Applications/Tailscale.app/Contents/MacOS/Tailscale";

export function tailscale() {
  const path = process.env.NOTATOR_TAILSCALE || Bun.which("tailscale") || (existsSync(mac) && mac);
  if (!path) throw Error("Install Tailscale on the Mac and iPad, then sign in on both.");
  return path;
}

type Routes = {
  TCP?: Record<string, { HTTPS?: boolean }>;
  Web?: Record<string, { Handlers: Record<string, { Proxy?: string }> }>;
  AllowFunnel?: Record<string, boolean>;
  Foreground?: Record<string, Routes>;
};

async function status() {
  const result = await Bun.$`${tailscale()} serve status --json`.quiet().nothrow();
  if (result.exitCode !== 0) throw Error("Connect Tailscale on the Mac, then try again.");
  return result.json() as Routes;
}

// A foreground Serve route belongs to this MCP process. Never replace a user's
// persistent handler or share the agent's MCP endpoint over the network.
export class Tailnet {
  private child?: Bun.Subprocess;
  private opening?: Promise<string>;

  open(port: number) {
    return (this.opening ??= this.start(port).catch((error) => {
      this.close();
      throw error;
    }));
  }

  close() {
    this.opening = undefined;
    this.child?.kill("SIGINT");
    this.child = undefined;
  }

  private async start(port: number) {
    const current = await status();
    if ([current, ...Object.values(current.Foreground ?? {})].some((route) => route.TCP?.[port]))
      throw Error("Tailscale port already in use. Restart the Notator MCP client.");
    const target = "http://127.0.0.1:" + port;
    const child = Bun.spawn([tailscale(), "serve", "--https=" + port, target], {
      stdin: "ignore",
      stdout: "ignore",
      stderr: "ignore",
    });
    this.child = child;
    void child.exited.then(() => {
      if (this.child === child) {
        this.child = undefined;
        this.opening = undefined;
      }
    });
    for (let i = 0; i < 30 && child.exitCode === null; i++) {
      await Bun.sleep(150);
      const config = await status();
      for (const route of Object.values(config.Foreground ?? {})) {
        if (!route.TCP?.[port]?.HTTPS) continue;
        for (const [host, entry] of Object.entries(route.Web ?? {})) {
          if (
            host.endsWith(":" + port) &&
            entry.Handlers["/"]?.Proxy === target &&
            !route.AllowFunnel?.[host] &&
            !config.AllowFunnel?.[host]
          )
            return "https://" + host;
        }
      }
    }
    throw Error("Could not start private sharing. Check Tailscale Serve is enabled on your Mac.");
  }
}
