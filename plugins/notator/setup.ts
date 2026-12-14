import {
  copyFileSync,
  existsSync,
  lstatSync,
  mkdirSync,
  readFileSync,
  readlinkSync,
  renameSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { homedir } from "node:os";
import { dirname, join } from "node:path";
import { tailscale } from "./tailnet";

const home = homedir();
const root = join(home, ".local/share/notator");
const server = join(root, "server.ts");
const config = { command: Bun.which("bun") || process.execPath, args: [server, "--auto"] };
const desktop = join(home, "Library/Application Support/Claude/claude_desktop_config.json");
const claude = Bun.which("claude");
const codex = Bun.which("codex");
const hasDesktop = existsSync(desktop) || existsSync("/Applications/Claude.app");
const requested = new Set(Bun.argv.slice(2));
const selected = (name: string, available: boolean) => (requested.size ? requested.has(name) : available);
const clients = {
  claude: selected("claude", !!claude),
  codex: selected("codex", !!codex),
  desktop: selected("desktop", hasDesktop),
};
if ([...requested].some((k) => !Object.hasOwn(clients, k)) || !Object.values(clients).some(Boolean))
  throw Error(
    "Install Claude Code, Claude Desktop or Codex. Usage: bun setup.ts [claude] [codex] [desktop]",
  );
if ((clients.claude && !claude) || (clients.codex && !codex) || (clients.desktop && !hasDesktop))
  throw Error("A requested client is missing. Install it and try again.");
tailscale();

function run(command: string, args: string[]) {
  const result = Bun.spawnSync([command, ...args], { cwd: home });
  if (result.exitCode !== 0) throw Error(`Could not configure ${command}. Check its MCP settings.`);
}
function managed(entry: { command?: string; args?: string[] } | undefined, name: string) {
  if (!entry) return false;
  if (entry.command !== config.command || JSON.stringify(entry.args) !== JSON.stringify(config.args))
    throw Error(`An existing ${name} server named notator uses a different command. Keeping it unchanged.`);
  return true;
}
function read(path: string) {
  return existsSync(path) ? readFileSync(path, "utf8") : "{}";
}

const skill = join(root, "skills/notator");
const links = [];
if (clients.codex) links.push(join(home, ".agents/skills/notator"));
if (clients.claude) links.push(join(home, ".claude/skills/notator"));
for (const link of links) {
  const stat = lstatSync(link, { throwIfNoEntry: false });
  if (stat && (!stat.isSymbolicLink() || readlinkSync(link) !== skill))
    throw Error(`Keeping existing skill at ${link}. Rename it before installing.`);
}
const desktopRaw = clients.desktop ? read(desktop) : "{}";
const settings = JSON.parse(desktopRaw);
const addDesktop = clients.desktop && !managed(settings.mcpServers?.notator, "Claude Desktop");
const addClaude =
  clients.claude &&
  !managed(
    JSON.parse(read(join(process.env.CLAUDE_CONFIG_DIR || home, ".claude.json"))).mcpServers?.notator,
    "Claude Code",
  );
let addCodex = false;
if (clients.codex && codex) {
  const result = Bun.spawnSync([codex, "mcp", "get", "notator", "--json"], { cwd: home });
  if (result.exitCode === 0) managed(JSON.parse(result.stdout.toString()).transport, "Codex");
  else if (result.stderr.toString().includes("No MCP server named")) addCodex = true;
  else throw Error("Could not inspect Codex MCP settings. No changes made.");
}

mkdirSync(skill, { recursive: true, mode: 0o700 });
for (const file of ["tailnet.ts", "server.ts", "skills/notator/SKILL.md"]) {
  const target = join(root, file);
  const tmp = target + "." + process.pid;
  copyFileSync(join(import.meta.dir, file), tmp);
  renameSync(tmp, target);
}
for (const link of links) {
  mkdirSync(dirname(link), { recursive: true });
  if (!existsSync(link)) symlinkSync(skill, link);
}
if (addClaude && claude)
  run(claude, ["mcp", "add", "--scope", "user", "notator", "--", config.command, ...config.args]);
if (addCodex && codex) run(codex, ["mcp", "add", "notator", "--", config.command, ...config.args]);
if (addDesktop) {
  mkdirSync(dirname(desktop), { recursive: true });
  if (read(desktop) !== desktopRaw) throw Error("Claude Desktop changed its settings. Run setup again.");
  if (existsSync(desktop)) {
    if (lstatSync(desktop).isSymbolicLink())
      throw Error("Claude Desktop uses a settings symlink. Add Notator manually.");
    copyFileSync(desktop, join(root, "desktop-before-" + Date.now() + ".json"));
  }
  settings.mcpServers ??= {};
  settings.mcpServers.notator = config;
  const tmp = desktop + ".notator-" + process.pid;
  writeFileSync(tmp, JSON.stringify(settings, null, 2) + "\n", { flag: "wx", mode: 0o600 });
  renameSync(tmp, desktop);
}
console.log(
  "Notator installed for",
  Object.keys(clients)
    .filter((k) => clients[k as keyof typeof clients])
    .join(", "),
);
console.log("Start a fresh session. Quit and reopen Claude Desktop if using it.");
console.log("Try “Use Socratic Tutor for combinatorics. I’ll answer in Notator.”");
