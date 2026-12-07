#!/bin/sh
# Installs or updates the Topwork guest agent from the directory this script is in.
# For virtual machines created by an older version of the app: copy the app's `guest`
# folder into the shared folder and run `sudo sh ~/Host/guest/install-agent.sh` in Ubuntu.
set -e
cd "$(dirname "$0")"
install -m 755 multipass-desktop-agent.py /usr/local/bin/multipass-desktop-agent
install -m 755 multipass-desktop-session-agent.py /usr/local/bin/multipass-desktop-session-agent
install -m 644 multipass-desktop-session-agent.service /etc/systemd/user/
install -m 644 multipass-desktop-agent.service multipass-desktop-poweroff.path \
    multipass-desktop-poweroff.service /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now multipass-desktop-poweroff.path
systemctl enable multipass-desktop-agent.service
systemctl restart multipass-desktop-agent.service
systemctl --global enable multipass-desktop-session-agent.service
# The session part starts at the next login. For users logged in now, start it at once.
for user in $(loginctl list-users --no-legend | awk '$1 >= 1000 {print $2}'); do
    systemctl --user -M "$user@" daemon-reload || true
    systemctl --user -M "$user@" restart multipass-desktop-session-agent.service || true
done
echo "Topwork guest agent installed."
