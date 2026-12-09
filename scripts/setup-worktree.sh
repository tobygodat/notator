#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"

if [ -d "$HOME/.cargo/bin" ]; then
  export PATH="$HOME/.cargo/bin:$PATH"
fi

echo "==> Setting up Notator worktree in $repo_root"

if [ -f ".env.example" ] && [ ! -f ".env" ]; then
  cp .env.example .env
  echo "  copied .env.example -> .env"
fi

missing=0

if command -v rustc >/dev/null 2>&1 && command -v cargo >/dev/null 2>&1; then
  echo "  rust: $(rustc --version)"
else
  echo "  rust: MISSING (install rustup from https://rustup.rs)" >&2
  missing=1
fi

if command -v rustup >/dev/null 2>&1; then
  installed_targets="$(rustup target list --installed)"
  required_targets=(aarch64-apple-ios aarch64-apple-ios-sim)
  missing_targets=()
  for target in "${required_targets[@]}"; do
    if ! grep -qx "$target" <<<"$installed_targets"; then
      missing_targets+=("$target")
    fi
  done

  if [ "${#missing_targets[@]}" -eq 0 ]; then
    echo "  rust iOS targets: OK (aarch64-apple-ios, aarch64-apple-ios-sim)"
  else
    echo "  rust iOS targets: missing ${missing_targets[*]}"
    if [ -x "$HOME/.local/share/omarchy-apple-dev/rust/setup.sh" ]; then
      echo "  running ~/.local/share/omarchy-apple-dev/rust/setup.sh ..."
      "$HOME/.local/share/omarchy-apple-dev/rust/setup.sh"
    else
      echo "  installing via rustup target add ${missing_targets[*]} ..."
      rustup target add "${missing_targets[@]}"
    fi
  fi
fi

if command -v swift >/dev/null 2>&1; then
  echo "  swift: $(swift --version | head -n 1)"
  if swift sdk list 2>/dev/null | grep -qx "darwin"; then
    echo "  swift darwin SDK: OK"
  else
    echo "  swift darwin SDK: not detected (expected on Linux xtool setup; not required on macOS)"
  fi
else
  echo "  swift: MISSING" >&2
  missing=1
fi

if command -v xtool >/dev/null 2>&1; then
  echo "  xtool: $(xtool --version 2>/dev/null | head -n 1 || echo installed)"
elif [ "$(uname -s)" = "Darwin" ]; then
  echo "  xtool: not installed (optional on macOS; Xcode/SwiftPM available)"
else
  echo "  xtool: MISSING (required for Linux iOS builds)" >&2
  missing=1
fi

if [ "$missing" -ne 0 ]; then
  echo "==> Worktree setup incomplete: install missing prerequisites above." >&2
  exit 1
fi

echo "==> Notator worktree ready."
