#!/usr/bin/env bash
# Build the Linux archive and, where dpkg-deb exists, a .deb.
# Output: desktop/dist/linux/{Windwake-linux-x86_64.tar.gz,windwake_<version>_amd64.deb,SHA256SUMS.txt}
set -euo pipefail
desktop="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
python="${PYTHON:-python3}"
version="${VERSION:-$(sed -n 's/^__version__ = "\(.*\)"$/\1/p' "$desktop/windwake_desktop/__init__.py")}"
[ -n "$version" ] || { echo "error: no version in windwake_desktop/__init__.py" >&2; exit 1; }
[ "$(uname -m)" = x86_64 ] || { echo "error: only x86_64 is packaged (this is $(uname -m))" >&2; exit 1; }

name=Windwake-linux-x86_64
build="$desktop/build/linux"
dist="$desktop/dist/linux"
stage="$build/$name"
rm -rf "$build" "$dist"
mkdir -p "$stage/app" "$stage/icons" "$dist"

echo "Packaging Windwake $version"
cp -a "$desktop/windwake_desktop" "$stage/app/"
cp "$desktop/README.md" "$desktop/../LICENSE" "$stage/"
cp "$desktop/scripts/windwake.desktop" "$stage/"
"$python" -m pip install --disable-pip-version-check -q --no-compile --target "$stage/vendor" -r "$desktop/requirements.txt"

# The app needs Qt Core, Gui and Widgets and the X11/Wayland plugins. Keep those and
# the libraries they link to; the rest (Qt Quick, the Qt tools, translations) never loads.
qt="$stage/vendor/PySide6"
find "$qt" -maxdepth 1 ! -type d ! -name '*.py' ! -name 'libpyside6.abi3.*' \
  ! -name QtCore.abi3.so ! -name QtGui.abi3.so ! -name QtWidgets.abi3.so -delete
find "$qt" "$qt/Qt" -mindepth 1 -maxdepth 1 -type d ! -name Qt ! -name support ! -name lib ! -name plugins -exec rm -rf {} +
find "$qt/Qt/plugins" -mindepth 1 -maxdepth 1 ! -name 'platform*' ! -name 'wayland-*-client' ! -name 'wayland-shell*' ! -name 'xcb*' -exec rm -rf {} +
find "$qt/Qt/plugins/platforms" -type f ! -name libqxcb.so ! -name libqwayland.so ! -name libqoffscreen.so -delete
rm -f "$qt"/Qt/plugins/platforminputcontexts/*virtualkeyboard*
needed=" $(ldd "$qt"/Qt*.abi3.so $(find "$qt/Qt/plugins" -name '*.so') | awk '$3 ~ /PySide6/ { n = split($3, part, "/"); print part[n] }' | sort -u | tr '\n' ' ')"
for file in "$qt"/Qt/lib/*; do
  case "$needed" in *" ${file##*/} "*) ;; *) rm -rf "$file" ;; esac
done
rm -rf "$stage/vendor/bin"
find "$stage" -name __pycache__ -type d -prune -exec rm -rf {} +

QT_QPA_PLATFORM=offscreen PYTHONPATH="$stage/vendor:$stage/app" "$python" "$desktop/scripts/generate_icons.py" "$stage/icons" >/dev/null

cat > "$stage/windwake" <<'LAUNCHER'
#!/bin/sh
# Works from the extracted folder and through a symbolic link.
here="$(dirname -- "$(readlink -f -- "$0")")"
# The system's python3 brings its own PyGObject (accessibility, keyring); Qt is ours.
export PYTHONPATH="$here/vendor:$here/app"
exec "${WINDWAKE_PYTHON:-/usr/bin/python3}" -m windwake_desktop "$@"
LAUNCHER
chmod +x "$stage/windwake"

tar -C "$build" -czf "$dist/$name.tar.gz" "$name"

if command -v dpkg-deb >/dev/null; then
  deb="$build/deb"
  mkdir -p "$deb/DEBIAN" "$deb/opt" "$deb/usr/bin" "$deb/usr/share/applications"
  cp -a "$stage" "$deb/opt/windwake"
  ln -s /opt/windwake/windwake "$deb/usr/bin/windwake"
  cp "$desktop/scripts/windwake.desktop" "$deb/usr/share/applications/"
  for size in 48 128 256; do
    icons="$deb/usr/share/icons/hicolor/${size}x${size}/apps"
    mkdir -p "$icons"
    cp "$stage/icons/windwake-$size.png" "$icons/windwake.png"
  done
  cat > "$deb/DEBIAN/control" <<CONTROL
Package: windwake
Version: $version
Section: utils
Priority: optional
Architecture: amd64
Installed-Size: $(du -sk "$deb/opt" | cut -f1)
Maintainer: NullKindLabs <noreply@nullkindlabs.dev>
Depends: python3 (>= 3.11), python3-gi, gir1.2-atspi-2.0, gir1.2-secret-1, libegl1, libgl1, libfontconfig1, libxcb-cursor0
Recommends: xdg-desktop-portal, pipewire-bin | alsa-utils, libxtst6
Description: Say it, and your computer does it
 Windwake opens apps and sites and works the window in front through the
 accessibility tree. It asks before anything serious.
CONTROL
  dpkg-deb --build --root-owner-group -Zgzip "$deb" "$dist/windwake_${version}_amd64.deb" >/dev/null
fi

(cd "$dist" && sha256sum -- * > "$build/sums" && mv "$build/sums" SHA256SUMS.txt)
ls -lh "$dist"
