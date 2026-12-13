#!/usr/bin/env bash
# Builds dist/agent-rtl_<version>_all.deb for Debian/Ubuntu.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

VERSION="$(python3 -c "import sys; sys.path.insert(0, '$SCRIPT_DIR'); import agent_rtl; print(agent_rtl.__version__)")"
PKG_ROOT="$REPO_ROOT/build/deb/agent-rtl_${VERSION}_all"
DIST_DEB="$REPO_ROOT/dist/agent-rtl_${VERSION}_all.deb"

rm -rf "$REPO_ROOT/build/deb"
mkdir -p \
  "$PKG_ROOT/DEBIAN" \
  "$PKG_ROOT/usr/bin" \
  "$PKG_ROOT/usr/share/agent-rtl/resources/fonts" \
  "$PKG_ROOT/usr/share/applications" \
  "$PKG_ROOT/usr/share/icons/hicolor/512x512/apps" \
  "$REPO_ROOT/dist"

cp -R "$SCRIPT_DIR/agent_rtl" "$PKG_ROOT/usr/share/agent-rtl/agent_rtl"
find "$PKG_ROOT/usr/share/agent-rtl/agent_rtl" -name "__pycache__" -exec rm -rf {} +
cp "$REPO_ROOT/Resources/fonts/"*.woff2 "$PKG_ROOT/usr/share/agent-rtl/resources/fonts/"
cp "$REPO_ROOT/Resources/fonts/OFL.txt" "$PKG_ROOT/usr/share/agent-rtl/resources/fonts/"
cp "$REPO_ROOT/Resources/AppIcon.png" "$PKG_ROOT/usr/share/agent-rtl/resources/AppIcon.png"
cp "$REPO_ROOT/Resources/AppIcon.png" "$PKG_ROOT/usr/share/icons/hicolor/512x512/apps/agent-rtl.png"

cat > "$PKG_ROOT/usr/bin/agent-rtl" <<'EOF'
#!/usr/bin/env bash
export AGENT_RTL_RESOURCES="/usr/share/agent-rtl/resources"
export PYTHONPATH="/usr/share/agent-rtl${PYTHONPATH:+:$PYTHONPATH}"
exec python3 -m agent_rtl "$@"
EOF
chmod 0755 "$PKG_ROOT/usr/bin/agent-rtl"

cat > "$PKG_ROOT/usr/share/applications/agent-rtl.desktop" <<'EOF'
[Desktop Entry]
Version=1.0
Type=Application
Name=Agent RTL
Comment=Smart RTL & Persian font support for Antigravity and Claude Desktop
Exec=/usr/bin/agent-rtl
Icon=agent-rtl
Terminal=false
Categories=Utility;Development;
StartupNotify=false
EOF

cat > "$PKG_ROOT/DEBIAN/control" <<EOF
Package: agent-rtl
Version: $VERSION
Section: utils
Priority: optional
Architecture: all
Depends: python3 (>= 3.10), python3-pyqt6
Maintainer: SajjadMohabati <https://github.com/SajjadMohabati>
Description: Smart RTL and Persian font injector for Antigravity and Claude Desktop
 Lightweight system tray app that enables intelligent right-to-left (RTL)
 layout and Persian fonts in Antigravity and Claude Desktop via Chrome DevTools.
EOF

chmod 0755 "$PKG_ROOT/DEBIAN"
dpkg-deb --build --root-owner-group "$PKG_ROOT" "$DIST_DEB" >/dev/null
echo "deb: $DIST_DEB"
