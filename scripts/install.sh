#!/bin/bash
# Local install: package Agyx.app, install it to /Applications, link the CLI into
# ~/.local/bin and the agy skill (from this checkout) into ~/.gemini/config/skills.
set -euo pipefail
cd "$(dirname "$0")/.."

IDENTITY="${IDENTITY:-Developer ID Application: MOE AI LLC (NCFNX3LJ83)}"
DEST="${DEST:-/Applications}"

scripts/package.sh --identity "$IDENTITY" --output build

pkill -x AgyxApp 2>/dev/null || true
for _ in 1 2 3 4 5 6 7 8 9 10; do pgrep -x AgyxApp >/dev/null || break; sleep 0.3; done
rm -rf "$DEST/Agyx.app"
cp -R build/Agyx.app "$DEST/Agyx.app"

mkdir -p "$HOME/.local/bin"
ln -sfn "$DEST/Agyx.app/Contents/MacOS/agyx" "$HOME/.local/bin/agyx"
mkdir -p "$HOME/.gemini/config/skills"
ln -sfn "$PWD/skills/agyx" "$HOME/.gemini/config/skills/agyx"

open "$DEST/Agyx.app"
echo "installed $DEST/Agyx.app; CLI at ~/.local/bin/agyx"
