#!/bin/sh
# Vulkan spike: builds virglrenderer's main branch with its Vulkan backend (Venus) running
# in-process, into vendor/venus. Used when the app is built with UBUNTU_ON_MAC_VENUS=1.
# Needs: brew install libepoxy meson ninja pkgconf vulkan-headers vulkan-loader molten-vk
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
work="$root/vendor/build"
prefix="$root/vendor/venus"
mkdir -p "$work"
[ -x "$work/venv/bin/python3" ] || python3 -m venv "$work/venv"
"$work/venv/bin/pip" -q install pyyaml mako
PATH="$work/venv/bin:$PATH"
export PATH
src="$work/venus-main"
if [ ! -d "$src" ]; then
    # 1.3.0, the release the normal build uses, has no macOS support for Venus. The spike
    # was done with commit 7b0f9d6 (1 December 2026).
    git clone -q https://gitlab.freedesktop.org/virgl/virglrenderer.git "$src"
    git -C "$src" checkout -q 7b0f9d6
    for patch in "$root"/patches/virglrenderer-*.patch; do
        git -C "$src" apply "$patch"
    done
fi
rm -rf "$src/build" "$prefix"
meson setup "$src/build" "$src" --buildtype=release -Ddefault_library=static -Dtests=false \
    -Dvenus=true -Drender-server-mode=thread -Drender-server-worker=thread \
    --prefix="$prefix" >/dev/null
meson compile -C "$src/build" >/dev/null
meson install -C "$src/build" >/dev/null
echo "virglrenderer (main, with Venus) installed in $prefix"
