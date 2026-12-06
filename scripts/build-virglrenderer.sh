#!/bin/sh
# Builds virglrenderer for the prototype GPU device, as a static library in vendor/virglrenderer.
# The Homebrew build cannot be used as it is: it needs the patches in patches/ to work on
# Apple's OpenGL.
#
# Needs: brew install libepoxy meson ninja pkgconf
set -eu
version=1.3.0
root=$(cd "$(dirname "$0")/.." && pwd)
work="$root/vendor/build"
prefix="$root/vendor/virglrenderer"

for tool in meson ninja pkg-config git python3; do
    command -v "$tool" >/dev/null || { echo "Missing $tool. Run: brew install libepoxy meson ninja pkgconf" >&2; exit 1; }
done
pkg-config --exists epoxy || { echo "Missing libepoxy. Run: brew install libepoxy" >&2; exit 1; }

mkdir -p "$work"
# The build generates code with a Python script that needs PyYAML.
[ -x "$work/venv/bin/python3" ] || python3 -m venv "$work/venv"
"$work/venv/bin/python3" -c 'import yaml' 2>/dev/null || "$work/venv/bin/pip" -q install pyyaml
PATH="$work/venv/bin:$PATH"
export PATH

src="$work/virglrenderer-$version"
if [ ! -d "$src" ]; then
    git clone -q --depth 1 --branch "$version" \
        https://gitlab.freedesktop.org/virgl/virglrenderer.git "$src"
    for patch in "$root"/patches/virglrenderer-*.patch; do
        echo "Applying $(basename "$patch")"
        git -C "$src" apply "$patch"
    done
fi

rm -rf "$src/build" "$prefix"
meson setup "$src/build" "$src" --buildtype=release -Ddefault_library=static \
    -Dtests=false --prefix="$prefix" >/dev/null
meson compile -C "$src/build" >/dev/null
meson install -C "$src/build" >/dev/null
echo "virglrenderer $version installed in $prefix"
