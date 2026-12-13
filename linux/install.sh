#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

PREFIX="${XDG_DATA_HOME:-$HOME/.local/share}/agent-rtl"
BIN_DIR="$HOME/.local/bin"
APP_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/applications"
ICON_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/icons/hicolor/512x512/apps"
AUTOSTART_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/autostart"

ENABLE_AUTOSTART=1
for arg in "$@"; do
  case "$arg" in
    --no-autostart) ENABLE_AUTOSTART=0 ;;
  esac
done

if ! command -v python3 >/dev/null 2>&1; then
  echo "Error: python3 is required." >&2
  exit 1
fi

if ! python3 -c "import PyQt6" >/dev/null 2>&1; then
  echo "PyQt6 is missing. Install it on Ubuntu/Debian with:" >&2
  echo "  sudo apt update && sudo apt install -y python3-pyqt6" >&2
  exit 1
fi

rm -rf "$PREFIX"
mkdir -p "$PREFIX/resources/fonts" "$BIN_DIR" "$APP_DIR" "$ICON_DIR"

cp -R "$SCRIPT_DIR/agent_rtl" "$PREFIX/agent_rtl"
cp "$REPO_ROOT/Resources/fonts/"*.woff2 "$PREFIX/resources/fonts/"
cp "$REPO_ROOT/Resources/fonts/OFL.txt" "$PREFIX/resources/fonts/"
cp "$REPO_ROOT/Resources/AppIcon.png" "$PREFIX/resources/AppIcon.png"
cp "$REPO_ROOT/Resources/AppIcon.png" "$ICON_DIR/agent-rtl.png"

cat > "$BIN_DIR/agent-rtl" <<EOF
#!/usr/bin/env bash
export AGENT_RTL_RESOURCES="$PREFIX/resources"
export PYTHONPATH="$PREFIX\${PYTHONPATH:+:\$PYTHONPATH}"
exec python3 -m agent_rtl "\$@"
EOF
chmod +x "$BIN_DIR/agent-rtl"

cat > "$APP_DIR/agent-rtl.desktop" <<EOF
[Desktop Entry]
Version=1.0
Type=Application
Name=Agent RTL
Comment=Smart RTL & Persian font support for Antigravity and Claude Desktop
Exec=$BIN_DIR/agent-rtl
Icon=agent-rtl
Terminal=false
Categories=Utility;Development;
StartupNotify=false
EOF

if [ "$ENABLE_AUTOSTART" -eq 1 ]; then
  mkdir -p "$AUTOSTART_DIR"
  cat > "$AUTOSTART_DIR/agent-rtl.desktop" <<EOF
[Desktop Entry]
Version=1.0
Type=Application
Name=Agent RTL
Comment=Smart RTL & Persian font support for Antigravity and Claude Desktop
Exec=$BIN_DIR/agent-rtl --tray
Icon=agent-rtl
Terminal=false
X-GNOME-Autostart-enabled=true
EOF
fi

if command -v update-desktop-database >/dev/null 2>&1; then
  update-desktop-database "$APP_DIR" >/dev/null 2>&1 || true
fi
if command -v gtk-update-icon-cache >/dev/null 2>&1; then
  gtk-update-icon-cache -f -t "${XDG_DATA_HOME:-$HOME/.local/share}/icons/hicolor" >/dev/null 2>&1 || true
fi

echo "Installed Agent RTL:"
echo "  binary:    $BIN_DIR/agent-rtl"
echo "  app files: $PREFIX"
echo "  desktop:   $APP_DIR/agent-rtl.desktop"
if [ "$ENABLE_AUTOSTART" -eq 1 ]; then
  echo "  autostart: $AUTOSTART_DIR/agent-rtl.desktop"
fi
