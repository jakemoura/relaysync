#!/usr/bin/env bash
set -euo pipefail

# Generates and Apple-signs `RelaySyncImport.shortcut` on macOS so iOS 15+ users
# can install it in 1 tap (no manual action building).
#
# Output:
#   WhoopBevelSync/Resources/RelaySyncImport.shortcut  (bundled inside both IPAs)
#   build/RelaySyncImport.shortcut                     (ready for GitHub Releases)

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

python3 scripts/generate-shortcut.py

UNSIGNED="Shortcuts/RelaySyncImport.unsigned.shortcut"
SIGNED="WhoopBevelSync/Resources/RelaySyncImport.shortcut"
mkdir -p build

if ! command -v shortcuts >/dev/null 2>&1; then
  echo "Warning: macOS 'shortcuts' CLI not found; skipping signing (unsigned file saved at $UNSIGNED)." >&2
  exit 0
fi

echo "==> Signing RelaySyncImport.shortcut with Apple (mode: anyone)..."
shortcuts sign --mode anyone --input "$UNSIGNED" --output "$SIGNED"

# Verify Apple Encrypted Archive (AEA1) magic header
MAGIC=$(head -c 4 "$SIGNED" | tr -cd '[:print:]')
if [[ "$MAGIC" != "AEA1" ]]; then
  echo "Warning: Signed shortcut header is '$MAGIC' (expected AEA1)." >&2
fi

cp "$SIGNED" build/RelaySyncImport.shortcut
echo "==> Signed & bundled: $SIGNED"
echo "==> Release asset:    $ROOT_DIR/build/RelaySyncImport.shortcut"
echo ""
echo "Optional 1-tap iCloud link:"
echo "  1. Double-click $SIGNED on your Mac to import into Shortcuts."
echo "  2. Share -> Copy iCloud Link, and paste into ShortcutHealthExporter.iCloudShortcutURLString."
