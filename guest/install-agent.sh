#!/bin/sh
# Installs or updates the Topwork guest agent from the directory this script is in.
# For virtual machines created by an older version of the app: copy the app's `guest`
# folder into the shared folder and run `sudo sh ~/Host/guest/install-agent.sh` in Ubuntu.
set -e
cd "$(dirname "$0")"
install -m 755 topwork-agent.py /usr/local/bin/topwork-agent
install -m 755 topwork-session-agent.py /usr/local/bin/topwork-session-agent
install -m 644 topwork-session-agent.service /etc/systemd/user/
install -m 644 topwork-agent.service topwork-poweroff.path \
    topwork-poweroff.service topwork-desktop.path topwork-desktop.service /etc/systemd/system/
install -m 755 topwork-halting.py /usr/lib/systemd/system-shutdown/topwork-halting
systemctl daemon-reload
systemctl enable --now topwork-poweroff.path
systemctl enable --now topwork-desktop.path
systemctl enable topwork-agent.service
systemctl restart topwork-agent.service
systemctl --global enable topwork-session-agent.service
# The session part starts at the next login. For users logged in now, start it at once.
for user in $(loginctl list-users --no-legend | awk '$1 >= 1000 {print $2}'); do
    systemctl --user -M "$user@" daemon-reload || true
    systemctl --user -M "$user@" restart topwork-session-agent.service || true
done
echo "Topwork guest agent installed."
