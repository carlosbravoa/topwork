#!/bin/sh
# Builds virglrenderer for the app's GPU device, as a static library in vendor/virglrenderer,
# with OpenGL (virgl) and Vulkan (Venus) for the guest.
# The Homebrew build cannot be used as it is: it needs the patches in patches/ to work on
# Apple's OpenGL. The last release, 1.3.0, cannot run Venus on macOS; the main branch can:
# its render server runs as a thread of the app (-Drender-server-mode=thread) and shares
# memory by pointer instead of by Linux file descriptors.
#
# Needs: brew install libepoxy meson ninja pkgconf vulkan-headers vulkan-loader molten-vk
set -eu
commit=7b0f9d6   # main, 1 December 2026
root=$(cd "$(dirname "$0")/.." && pwd)
work="$root/vendor/build"
prefix="$root/vendor/virglrenderer"
needs="brew install libepoxy meson ninja pkgconf vulkan-headers vulkan-loader molten-vk"

for tool in meson ninja pkg-config git python3; do
    command -v "$tool" >/dev/null || { echo "Missing $tool. Run: $needs" >&2; exit 1; }
done
for library in epoxy vulkan; do
    pkg-config --exists "$library" || { echo "Missing $library. Run: $needs" >&2; exit 1; }
done

mkdir -p "$work"
# The build generates code with Python scripts that need PyYAML and Mako.
[ -x "$work/venv/bin/python3" ] || python3 -m venv "$work/venv"
"$work/venv/bin/python3" -c 'import yaml, mako' 2>/dev/null \
    || "$work/venv/bin/pip" -q install pyyaml mako
PATH="$work/venv/bin:$PATH"
export PATH

src="$work/virglrenderer-$commit"
if [ ! -d "$src" ]; then
    git clone -q https://gitlab.freedesktop.org/virgl/virglrenderer.git "$src"
    git -C "$src" checkout -q "$commit"
    for patch in "$root"/patches/virglrenderer-*.patch; do
        echo "Applying $(basename "$patch")"
        git -C "$src" apply "$patch"
    done
fi

rm -rf "$src/build" "$prefix"
# The app runs on macOS 14 and later. The error on functions newer than the target makes the
# configure checks leave them out (pipe2, added in macOS 27) and stops the build on any other.
MACOSX_DEPLOYMENT_TARGET=14.0
export MACOSX_DEPLOYMENT_TARGET
meson setup "$src/build" "$src" --buildtype=release -Ddefault_library=static -Dtests=false \
    -Dc_args=-Werror=unguarded-availability-new -Dcpp_args=-Werror=unguarded-availability-new \
    -Dvenus=true -Drender-server-mode=thread -Drender-server-worker=thread \
    --prefix="$prefix" >/dev/null
meson compile -C "$src/build" >/dev/null
meson install -C "$src/build" >/dev/null
echo "virglrenderer ($commit, with Venus) installed in $prefix"
