#!/usr/bin/env bash
set -euo pipefail

SOURCE="${BASH_SOURCE[0]}"
# Resolve symlinks without GNU-only readlink -f so the wrapper works on both macOS and Linux.
while [[ -L "$SOURCE" ]]; do
  DIR="$(cd -P "$(dirname "$SOURCE")" >/dev/null 2>&1 && pwd)"
  TARGET="$(readlink "$SOURCE")"
  if [[ "$TARGET" != /* ]]; then
    SOURCE="$DIR/$TARGET"
  else
    SOURCE="$TARGET"
  fi
done
SCRIPT_DIR="$(cd -P "$(dirname "$SOURCE")" >/dev/null 2>&1 && pwd)"

if ! command -v node >/dev/null 2>&1; then
  echo "FAST GATE FAIL (env, 0.0s)" >&2
  echo "node is required on PATH to run scripts/fast-gate/cli.mjs" >&2
  exit 1
fi

exec node "$SCRIPT_DIR/fast-gate/cli.mjs" "$@"
