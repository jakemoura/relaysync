#!/usr/bin/env bash
set -euo pipefail

# Refresh the checked-in signed resource only when the Shortcut template changes.

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

if ! command -v shortcuts >/dev/null 2>&1; then
  echo "Error: signing requires the macOS 'shortcuts' CLI." >&2
  exit 1
fi

python3 scripts/generate-shortcut.py
UNSIGNED="Shortcuts/RelaySyncImport.unsigned.shortcut"
SIGN_DIR="$(mktemp -d)"
SIGNED="$SIGN_DIR/RelaySyncImport.shortcut"
trap 'rm -f "$SIGNED"; rmdir "$SIGN_DIR"' EXIT

echo "==> Signing RelaySyncImport.shortcut with Apple (mode: anyone)..."
shortcuts sign --mode anyone --input "$UNSIGNED" --output "$SIGNED"

if [[ "$(head -c 4 "$SIGNED")" != "AEA1" ]]; then
  echo "Error: signed Shortcut lacks the Apple archive header." >&2
  exit 1
fi

cp "$SIGNED" WhoopBevelSync/Resources/RelaySyncImport.shortcut
echo "==> Updated the Shortcut template and signed app resource."
