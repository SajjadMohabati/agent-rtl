#!/usr/bin/env bash
# Builds dist/AgentRTL-<version>-x86_64.AppImage.
# Uses system appimagetool if installed, or downloads appimagetool-x86_64.AppImage into build/tools/.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

VERSION="$(python3 -c "import sys; sys.path.insert(0, '$SCRIPT_DIR'); import agent_rtl; print(agent_rtl.__version__)")"
ARCH="${ARCH:-x86_64}"
APPDIR="$REPO_ROOT/build/appimage/AgentRTL.AppDir"
DIST_APPIMAGE="$REPO_ROOT/dist/AgentRTL-${VERSION}-${ARCH}.AppImage"
TOOLS_DIR="$REPO_ROOT/build/tools"

rm -rf "$APPDIR"
mkdir -p \
  "$APPDIR/usr/bin" \
  "$APPDIR/usr/share/agent-rtl/resources/fonts" \
  "$APPDIR/usr/share/applications" \
  "$APPDIR/usr/share/icons/hicolor/512x512/apps" \
  "$REPO_ROOT/dist"

cp -R "$SCRIPT_DIR/agent_rtl" "$APPDIR/usr/share/agent-rtl/agent_rtl"
find "$APPDIR/usr/share/agent-rtl/agent_rtl" -name "__pycache__" -exec rm -rf {} +
cp "$REPO_ROOT/Resources/fonts/"*.woff2 "$APPDIR/usr/share/agent-rtl/resources/fonts/"
cp "$REPO_ROOT/Resources/fonts/OFL.txt" "$APPDIR/usr/share/agent-rtl/resources/fonts/"
cp "$REPO_ROOT/Resources/AppIcon.png" "$APPDIR/usr/share/agent-rtl/resources/AppIcon.png"
cp "$REPO_ROOT/Resources/AppIcon.png" "$APPDIR/usr/share/icons/hicolor/512x512/apps/agent-rtl.png"
cp "$REPO_ROOT/Resources/AppIcon.png" "$APPDIR/agent-rtl.png"

cat > "$APPDIR/usr/bin/agent-rtl" <<'EOF'
#!/usr/bin/env bash
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
export AGENT_RTL_RESOURCES="$HERE/usr/share/agent-rtl/resources"
export PYTHONPATH="$HERE/usr/share/agent-rtl${PYTHONPATH:+:$PYTHONPATH}"
exec python3 -m agent_rtl "$@"
EOF
chmod 0755 "$APPDIR/usr/bin/agent-rtl"

cat > "$APPDIR/AppRun" <<'EOF'
#!/usr/bin/env bash
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec "$HERE/usr/bin/agent-rtl" "$@"
EOF
chmod 0755 "$APPDIR/AppRun"

cat > "$APPDIR/agent-rtl.desktop" <<'EOF'
[Desktop Entry]
Version=1.0
Type=Application
Name=Agent RTL
Comment=Smart RTL & Persian font support for Antigravity and Claude Desktop
Exec=agent-rtl
Icon=agent-rtl
Terminal=false
Categories=Utility;Development;
StartupNotify=false
EOF
cp "$APPDIR/agent-rtl.desktop" "$APPDIR/usr/share/applications/agent-rtl.desktop"

APPIMAGETOOL="$(command -v appimagetool || true)"
if [ -z "$APPIMAGETOOL" ]; then
  mkdir -p "$TOOLS_DIR"
  APPIMAGETOOL="$TOOLS_DIR/appimagetool-${ARCH}.AppImage"
  if [ ! -x "$APPIMAGETOOL" ]; then
    URL="https://github.com/AppImage/appimagetool/releases/download/continuous/appimagetool-${ARCH}.AppImage"
    curl -fsSL "$URL" -o "$APPIMAGETOOL"
    chmod +x "$APPIMAGETOOL"
  fi
fi

# Extract appimagetool if FUSE is unavailable (e.g. Docker / GitHub Actions containers)
if ! "$APPIMAGETOOL" --version >/dev/null 2>&1; then
  export APPIMAGE_EXTRACT_AND_RUN=1
fi

ARCH="$ARCH" "$APPIMAGETOOL" --no-appstream "$APPDIR" "$DIST_APPIMAGE" >/dev/null
chmod +x "$DIST_APPIMAGE"
echo "appimage: $DIST_APPIMAGE"
