#!/usr/bin/env bash
#
# Build ./public from the upstream releases pinned in .craft-versions.
#
# Nothing binary is stored in this repository: the pinned tag + SHA-256 for each
# app is tracked, and this script downloads, verifies and extracts those exact
# release archives into ./public.
#
# Usage:
#   ./prepare-public.sh
#
# Environment:
#   CRAFT_CACHE_DIR   download cache location (default: ./.craft-cache)
#
set -Eeuo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT_DIR"

die() { printf 'error: %s\n' "$*" >&2; exit 1; }

if [[ ! -f "$ROOT_DIR/.craft-versions" ]]; then
  die "./.craft-versions is missing; run ./update-crafts.sh --update once to record the pins."
fi
if [[ ! -x "$ROOT_DIR/update-crafts.sh" && ! -f "$ROOT_DIR/update-crafts.sh" ]]; then
  die "./update-crafts.sh is missing."
fi

echo "Building ./public from the pinned upstream releases ..."
bash "$ROOT_DIR/update-crafts.sh" --build

if [[ ! -d "$ROOT_DIR/public" ]]; then
  die "./public was not produced."
fi

echo "Ready. Serve the ./public directory with any static HTTP server."
echo "Example (Apache/Nginx document root): point the vhost at $ROOT_DIR/public"
echo "Example (local): python3 -m http.server 8765 --directory public"
