#!/usr/bin/env bash
# Builds dist/agent-rtl-<version>-1.noarch.rpm for Fedora / RHEL / openSUSE.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

if ! command -v rpmbuild >/dev/null 2>&1; then
  echo "Error: rpmbuild is required. Install 'rpm' (Debian/Ubuntu) or 'rpm-build' (Fedora/RHEL)." >&2
  exit 1
fi

VERSION="$(python3 -c "import sys; sys.path.insert(0, '$SCRIPT_DIR'); import agent_rtl; print(agent_rtl.__version__)")"
RPM_TOP="$REPO_ROOT/build/rpm"
SRC_STAGE="$RPM_TOP/SOURCES/agent-rtl-${VERSION}"
DIST_DIR="$REPO_ROOT/dist"

rm -rf "$RPM_TOP"
mkdir -p "$RPM_TOP"/{BUILD,RPMS,SOURCES,SPECS,SRPMS} "$SRC_STAGE" "$DIST_DIR"

cp -R "$SCRIPT_DIR/agent_rtl" "$SRC_STAGE/agent_rtl"
find "$SRC_STAGE/agent_rtl" -name "__pycache__" -exec rm -rf {} +
mkdir -p "$SRC_STAGE/resources/fonts"
cp "$REPO_ROOT/Resources/fonts/"*.woff2 "$SRC_STAGE/resources/fonts/"
cp "$REPO_ROOT/Resources/fonts/OFL.txt" "$SRC_STAGE/resources/fonts/"
cp "$REPO_ROOT/Resources/AppIcon.png" "$SRC_STAGE/resources/AppIcon.png"

cat > "$SRC_STAGE/agent-rtl" <<'EOF'
#!/usr/bin/env bash
export AGENT_RTL_RESOURCES="/usr/share/agent-rtl/resources"
export PYTHONPATH="/usr/share/agent-rtl${PYTHONPATH:+:$PYTHONPATH}"
exec python3 -m agent_rtl "$@"
EOF
chmod 0755 "$SRC_STAGE/agent-rtl"

cat > "$SRC_STAGE/agent-rtl.desktop" <<'EOF'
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

tar -C "$RPM_TOP/SOURCES" -czf "$RPM_TOP/SOURCES/agent-rtl-${VERSION}.tar.gz" "agent-rtl-${VERSION}"

cat > "$RPM_TOP/SPECS/agent-rtl.spec" <<EOF
Name:           agent-rtl
Version:        ${VERSION}
Release:        1
Summary:        Smart RTL and Persian font injector for Antigravity and Claude Desktop
License:        MIT
URL:            https://github.com/SajjadMohabati/agent-rtl
BuildArch:      noarch
Source0:        agent-rtl-%{version}.tar.gz
Requires:       python3 >= 3.10
Requires:       python3-pyqt6

%description
Lightweight system tray app that enables intelligent right-to-left (RTL)
layout and Persian fonts in Antigravity and Claude Desktop via Chrome DevTools.

%prep
%setup -q

%install
mkdir -p %{buildroot}/usr/bin
mkdir -p %{buildroot}/usr/share/agent-rtl/resources/fonts
mkdir -p %{buildroot}/usr/share/applications
mkdir -p %{buildroot}/usr/share/icons/hicolor/512x512/apps

install -m 0755 agent-rtl %{buildroot}/usr/bin/agent-rtl
cp -a agent_rtl %{buildroot}/usr/share/agent-rtl/agent_rtl
cp -a resources/* %{buildroot}/usr/share/agent-rtl/resources/
install -m 0644 resources/AppIcon.png %{buildroot}/usr/share/icons/hicolor/512x512/apps/agent-rtl.png
install -m 0644 agent-rtl.desktop %{buildroot}/usr/share/applications/agent-rtl.desktop

%files
/usr/bin/agent-rtl
/usr/share/agent-rtl
/usr/share/applications/agent-rtl.desktop
/usr/share/icons/hicolor/512x512/apps/agent-rtl.png
EOF

rpmbuild --define "_topdir $RPM_TOP" -bb "$RPM_TOP/SPECS/agent-rtl.spec" >/dev/null
RPM_BUILT="$(find "$RPM_TOP/RPMS" -name '*.rpm' | head -n 1)"
cp "$RPM_BUILT" "$DIST_DIR/$(basename "$RPM_BUILT")"
echo "rpm: $DIST_DIR/$(basename "$RPM_BUILT")"
