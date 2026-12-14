#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
export PATH="$PATH:$HOME/.bun/bin:$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin"
if ! command -v bun >/dev/null; then
    echo "Install Bun from https://bun.com and reopen Install Notator."
    exit 1
fi
exec bun ./setup.ts "$@"
