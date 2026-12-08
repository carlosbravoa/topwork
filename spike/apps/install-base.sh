#!/bin/sh
# Installs program support (Linux programs in Mac windows) for every user of the machine.
# Run as root while the desktop base image is built, from the folder that holds wdrun.py,
# wdnotify.py and wdcomp-gpu.patch. install.sh is the same for one user of a running
# virtual machine; a unit it installs in the user's home takes precedence over this one.
#
# A user receives the service when the account is in the `render` group and has lingering
# enabled. guest/user-data.yaml does both for the `ubuntu` user.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
commit=0cf030450b0cd122f1793c8cb51da674d9467d35
source=$(mktemp -d)
trap 'rm -rf "$source"' EXIT

DEBIAN_FRONTEND=noninteractive apt-get install -y -q git make gcc pkg-config \
    libwayland-dev libxkbcommon-dev libxcb1-dev zlib1g-dev wayland-protocols

git clone -q https://github.com/carlosbravoa/finestra "$source/finestra"
cd "$source/finestra"
git checkout -q -f "$commit"
git apply "$here/wdcomp-gpu.patch"
make -s -C compositor
install -m 755 compositor/build/wdcomp "$here/wdcomp"
chmod 644 "$here/wdrun.py" "$here/wdnotify.py"

cat > /etc/systemd/user/topwork-apps.service <<UNIT
[Unit]
Description=Topwork: starts Linux programs for the Mac
# Only for accounts that can open the GPU's device node without a seat.
ConditionGroup=render

[Service]
Environment=WDCOMP=$here/wdcomp
ExecStart=/usr/bin/python3 $here/wdrun.py
Restart=on-failure

[Install]
WantedBy=default.target
UNIT
systemctl --global enable topwork-apps.service
