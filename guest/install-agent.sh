#!/bin/sh
# Installs or updates the Topwork guest agent from the directory this script is in.
# For virtual machines created by an older version of the app: copy the app's `guest`
# folder into the shared folder and run `sudo sh ~/Host/guest/install-agent.sh` in Ubuntu.
set -e
cd "$(dirname "$0")"
install -m 755 multipass-desktop-agent.py /usr/local/bin/multipass-desktop-agent
install -m 644 multipass-desktop-agent.service multipass-desktop-poweroff.path \
    multipass-desktop-poweroff.service /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now multipass-desktop-poweroff.path
systemctl enable multipass-desktop-agent.service
systemctl restart multipass-desktop-agent.service
echo "Topwork guest agent installed."
