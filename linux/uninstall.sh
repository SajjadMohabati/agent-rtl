#!/usr/bin/env bash
set -euo pipefail

PREFIX="${XDG_DATA_HOME:-$HOME/.local/share}/agent-rtl"
BIN_DIR="$HOME/.local/bin"
APP_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/applications"
ICON_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/icons/hicolor/512x512/apps"
AUTOSTART_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/autostart"

pkill -f "python3 -m agent_rtl" >/dev/null 2>&1 || true

rm -rf "$PREFIX"
rm -f "$BIN_DIR/agent-rtl"
rm -f "$APP_DIR/agent-rtl.desktop"
rm -f "$ICON_DIR/agent-rtl.png"
rm -f "$AUTOSTART_DIR/agent-rtl.desktop"

if command -v update-desktop-database >/dev/null 2>&1; then
  update-desktop-database "$APP_DIR" >/dev/null 2>&1 || true
fi

echo "Agent RTL removed."
