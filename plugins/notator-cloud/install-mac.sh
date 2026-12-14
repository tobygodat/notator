#!/bin/bash
# Install the signed gateway on a Mac that already has an HTTPS Funnel.
set -euo pipefail
cd "$(dirname "$0")"
label=com.notator.cloud
dest="$HOME/.local/share/notator-cloud"
plist="$HOME/Library/LaunchAgents/$label.plist"
bun="$(command -v bun)"
ts="$(command -v tailscale)"
if [[ -e "$plist" || -e "$dest" ]]; then
  echo "Keeping existing Notator cloud installation." >&2
  exit 1
fi
if lsof -n -iTCP:8788 -sTCP:LISTEN >/dev/null; then
  echo "Loopback port 8788 is occupied." >&2
  exit 1
fi
"$bun" -e '
  const {createPublicKey}=require("node:crypto");
  const key=createPublicKey({key:Buffer.from(process.argv.at(-1),"base64"),format:"der",type:"spki"});
  if(key.asymmetricKeyDetails?.namedCurve!=="prime256v1")throw Error("Expected P-256 public key");
  const config=JSON.parse(await Bun.stdin.text());
  const host=Object.keys(config.AllowFunnel??{}).find(h=>h.endsWith(":443")&&config.AllowFunnel[h]);
  if(!host||Object.keys(config.Web[host].Handlers).some(path=>path.startsWith("/notator")))throw Error("Requires an existing Funnel on 443 with an unused /notator path.");
' "$1" < <("$ts" serve status --json)
umask 077
mkdir -p "$dest/notator-cloud" "$dest/notator" "$HOME/Library/LaunchAgents"
cp gateway.ts "$dest/notator-cloud/"
cp ../notator/{server,tailnet}.ts "$dest/notator/"
plutil -create xml1 "$plist"
plutil -insert Label -string "$label" "$plist"
plutil -insert ProgramArguments -array "$plist"
plutil -insert ProgramArguments.0 -string "$bun" "$plist"
plutil -insert ProgramArguments.1 -string "$dest/notator-cloud/gateway.ts" "$plist"
plutil -insert ProgramArguments.2 -string "$1" "$plist"
plutil -insert EnvironmentVariables -dictionary "$plist"
plutil -insert EnvironmentVariables.NOTATOR_TAILSCALE -string "$ts" "$plist"
plutil -insert KeepAlive -bool true "$plist"
launchctl bootstrap "gui/$(id -u)" "$plist"
for attempt in {1..30}; do
  if [[ "$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8788/)" == 401 ]]; then
    "$ts" funnel --bg --https=443 --set-path=/notator http://127.0.0.1:8788
    exit 0
  fi
  sleep 0.2
done
echo "Gateway startup failed. Check launchctl print gui/$(id -u)/$label before enabling Funnel." >&2
exit 1
