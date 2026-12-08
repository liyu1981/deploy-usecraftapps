#!/usr/bin/env bash
# Local preview server for the deployed Craft apps suite.
# Usage: ./dev.sh [port]   (default: 8765)
set -Eeuo pipefail
ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PORT="${1:-8765}"
cd "$ROOT_DIR"

# public/ is generated from the pinned upstream releases; build it when missing.
if [[ ! -d "$ROOT_DIR/public" ]]; then
  echo "public/ is missing; building it from .craft-versions ..."
  bash "$ROOT_DIR/prepare-public.sh"
fi

echo "Serving $ROOT_DIR/public on http://0.0.0.0:$PORT/"
exec python3 -m http.server "$PORT" --directory public --bind 0.0.0.0
