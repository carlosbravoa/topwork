#!/bin/sh
# Installs or updates program support (Linux programs in Mac windows) for every user of
# the machine, in /usr/local/lib/topwork-apps. Run as root from the folder that holds the
# files of guest/programs: while the desktop base image is built, and by the runner when
# the app carries newer files (request `update`). The compositor is built again only when
# the pinned commit or the patch changed.
#
# install.sh is the same for one user of a virtual machine without program support in its
# base image; a unit it installs in the user's home takes precedence over this one.
#
# A user receives the service when the account is in the `render` group and has lingering
# enabled. guest/user-data.yaml does both for the `ubuntu` user.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
dest=/usr/local/lib/topwork-apps
commit=0cf030450b0cd122f1793c8cb51da674d9467d35

stamp="$dest/built-from"
want="$commit $(sha256sum "$here/wdcomp-gpu.patch" | cut -d' ' -f1)"
if [ "$(cat "$stamp" 2>/dev/null)" != "$want" ] || ! [ -x "$dest/wdcomp" ]; then
    source=$(mktemp -d)
    trap 'rm -rf "$source"' EXIT
    DEBIAN_FRONTEND=noninteractive apt-get install -y -q git make gcc pkg-config \
        libwayland-dev libxkbcommon-dev libxcb1-dev zlib1g-dev wayland-protocols
    git clone -q https://github.com/carlosbravoa/finestra "$source/finestra"
    git -C "$source/finestra" checkout -q -f "$commit"
    git -C "$source/finestra" apply "$here/wdcomp-gpu.patch"
    make -s -C "$source/finestra/compositor"
    mkdir -p "$dest"
    # Under a new name first: the running compositor's file cannot be written to.
    install -m 755 "$source/finestra/compositor/build/wdcomp" "$dest/wdcomp.new"
    mv "$dest/wdcomp.new" "$dest/wdcomp"
    echo "$want" > "$stamp"
fi

mkdir -p "$dest"
for file in install-base.sh install.sh install-audio.sh programs-runner.py programs-notify.py programs-keyring.py wdcomp-gpu.patch; do
    if [ "$here" != "$dest" ] && [ -e "$here/$file" ]; then
        install -m 644 "$here/$file" "$dest/$file"
    fi
done

sh "$here/install-audio.sh"

# Authorisation requests of programs (polkit), for example the installation of a snap from
# App Center. The prompt for them belongs to the desktop session; while the desktop is not
# shown there is no place for it, and the request was refused or waited on a hidden
# desktop. The account has sudo without a password, so the rule grants nothing new: it
# answers yes for members of the sudo group while the login screen is stopped or the guest
# agent marks the desktop as hidden. With the desktop shown, Ubuntu prompts as usual.
mkdir -p /etc/polkit-1/rules.d
cat > /etc/polkit-1/rules.d/49-topwork-programs.rules <<'RULES'
polkit.addRule(function(action, subject) {
    if (!subject.isInGroup("sudo")) return polkit.Result.NOT_HANDLED;
    try {
        polkit.spawn(["/usr/bin/test", "-e", "/run/topwork-agent/programs-only"]);
        return polkit.Result.YES;
    } catch (error) {}
    try {
        polkit.spawn(["/usr/bin/systemctl", "is-active", "--quiet", "display-manager.service"]);
    } catch (error) {
        return polkit.Result.YES;
    }
    return polkit.Result.NOT_HANDLED;
});
RULES

cat > /etc/systemd/user/topwork-apps.service <<UNIT
[Unit]
Description=Topwork: starts Linux programs for the Mac
# Only for accounts that can open the GPU's device node without a seat.
ConditionGroup=render

[Service]
Environment=WDCOMP=$dest/wdcomp
ExecStart=/usr/bin/python3 $dest/programs-runner.py
Restart=on-failure

[Install]
WantedBy=default.target
UNIT
systemctl --global enable topwork-apps.service

# For users whose runner is in use now (an update): the new files take effect at once.
for user in $(loginctl list-users --no-legend 2>/dev/null | awk '$1 >= 1000 {print $2}'); do
    systemctl --user -M "$user@" daemon-reload || true
    systemctl --user -M "$user@" try-restart topwork-apps.service || true
done
