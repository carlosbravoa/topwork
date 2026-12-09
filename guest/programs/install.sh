#!/bin/sh
# Installs program support (Linux programs in Mac windows) for one user of a running
# virtual machine that has none from its base image. Run inside the guest, from the
# folder that holds programs-runner.py and wdcomp-gpu.patch. Safe to run again: it rebuilds only
# when the patch changed and restarts the runner.
#
# It builds Finestra's headless compositor (wdcomp) with the patch, lets the user
# draw on the GPU without a desktop session, and installs programs-runner.py as a service of the
# user that starts at boot. Its output is in `journalctl --user -u topwork-apps`.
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

for file in install-base.sh install.sh install-audio.sh install-auth.sh install-display.sh install-host.sh programs-runner.py programs-notify.py programs-keyring.py programs-auth.py wdcomp-gpu.patch; do
    if [ "$here" != "$home" ] && [ -e "$here/$file" ]; then cp "$here/$file" "$home/$file"; fi
done
# Sound: rules for the virtual sound card, for the whole machine.
sudo -n sh "$here/install-audio.sh" || true
# Authorisation prompts: the session for the authentication agent.
sudo -n sh "$here/install-auth.sh" || true
for script in install-host.sh install-display.sh; do
    if [ -f "$here/$script" ]; then sudo -n sh "$here/$script" || true; fi
done
rm -f "$home/wdrun.py" "$home/wdnotify.py"
for pid in $(pgrep -u "$USER" -f 'programs-runner[.]py|wdrun[.]py' || true); do kill "$pid" 2>/dev/null || true; done
pkill -u "$USER" -x wdcomp 2>/dev/null || true

# The runner as a service of the user, started at boot whether or not anybody logs in
# (lingering). `sg render` gives it the group even before the next login knows of it.
mkdir -p "$HOME/.config/systemd/user"
cat > "$HOME/.config/systemd/user/topwork-apps.service" <<UNIT
[Unit]
Description=Topwork: starts Linux programs for the Mac

[Service]
Environment=WDCOMP=$home/finestra/compositor/build/wdcomp
ExecStart=/usr/bin/sg render -c "/usr/bin/python3 $home/programs-runner.py"
Restart=on-failure

[Install]
WantedBy=default.target
UNIT
sudo loginctl enable-linger "$USER"
systemctl --user daemon-reload
systemctl --user enable -q topwork-apps.service
systemctl --user restart topwork-apps.service
sleep 1
systemctl --user is-active topwork-apps.service
