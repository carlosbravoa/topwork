#!/bin/sh
# Spike: prepares an Ubuntu guest for `Topwork --apps`. Run inside the guest, from the
# folder that holds wdrun.py and wdcomp-gpu.patch. Safe to run again: it rebuilds only
# when the patch changed and restarts the runner.
#
# It builds Finestra's headless compositor (wdcomp) with this spike's patch, lets the user
# draw on the GPU without a desktop session, and starts wdrun.py for the current boot.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
home="$HOME/.local/share/topwork-apps"
commit=0cf030450b0cd122f1793c8cb51da674d9467d35

if ! command -v wayland-scanner >/dev/null || ! [ -e /usr/include/xkbcommon/xkbcommon.h ] \
    || ! [ -e /usr/include/xcb/xcb.h ] || ! [ -d /usr/share/wayland-protocols ] \
    || ! [ -e /usr/include/zlib.h ] || ! command -v git >/dev/null || ! command -v make >/dev/null; then
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -q git make gcc pkg-config \
        libwayland-dev libxkbcommon-dev libxcb1-dev zlib1g-dev wayland-protocols
fi

mkdir -p "$home"
if ! [ -d "$home/finestra/.git" ]; then
    git clone -q https://github.com/carlosbravoa/finestra "$home/finestra"
fi
stamp="$home/built-from"
want="$commit $(sha256sum "$here/wdcomp-gpu.patch" | cut -d' ' -f1)"
if [ "$(cat "$stamp" 2>/dev/null)" != "$want" ] || ! [ -x "$home/finestra/compositor/build/wdcomp" ]; then
    cd "$home/finestra"
    git fetch -q origin
    git checkout -q -f "$commit"
    git clean -q -fd compositor
    git apply "$here/wdcomp-gpu.patch"
    make -s -C compositor
    echo "$want" > "$stamp"
fi

# Programs started over the virtual socket have no seat, so the GPU's device node is
# only open to them through the render group.
if ! id -nG | tr ' ' '\n' | grep -qx render; then
    sudo usermod -aG render "$USER"
fi

cp "$here/wdrun.py" "$home/wdrun.py"
for pid in $(pgrep -u "$USER" -f 'wdrun[.]py' || true); do kill "$pid" 2>/dev/null || true; done
pkill -u "$USER" -x wdcomp 2>/dev/null || true
sleep 0.5
# `sg render` gives the runner the new group without a new login.
WDCOMP="$home/finestra/compositor/build/wdcomp" setsid nohup sg render -c "python3 '$home/wdrun.py'" \
    > "$home/wdrun.log" 2>&1 < /dev/null &
sleep 1
cat "$home/wdrun.log"
