#!/usr/bin/env bash
# Baut das Dashboard und legt dist.tar.gz für den Einzeiler-Pfad daneben.
# Der Container hat kein Node – dist/ und dist.tar.gz sind committed.
set -euo pipefail
cd "$(dirname "$0")"
command -v npm >/dev/null || { echo "npm fehlt (z. B. export PATH=\''$HOME/.local/node/bin:'\''$PATH)"; exit 1; }
[[ -d node_modules ]] || npm ci --no-audit --no-fund
npm run build
tar -C dist -czf dist.tar.gz .
echo "dist/ und dist.tar.gz sind aktuell ($(du -sh dist | cut -f1), $(ls -lh dist.tar.gz | awk '{print $5}'))"
