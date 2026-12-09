#!/bin/sh
# Installs what the authentication agent of program support (programs-auth.py) needs from
# the system. Run as root: by install-base.sh, and by install.sh through sudo.
#
# polkit sends the authorisation requests of processes outside a login session to the
# agent of the user's display session. This unit holds such a session open for a user who
# has no desktop login, and programs-auth.py registers for it.
set -eu
cat > /etc/pam.d/topwork-apps <<'PAM'
# Topwork: a session of logind for the authorisation prompts of programs in Mac windows.
account  required  pam_permit.so
session  required  pam_systemd.so class=user type=wayland
PAM
cat > /etc/systemd/system/topwork-apps-session@.service <<'UNIT'
[Unit]
Description=Topwork: session of %i for authorisation prompts of programs

[Service]
User=%i
PAMName=topwork-apps
ExecStart=/usr/bin/sleep infinity
UNIT
systemctl daemon-reload
# The rule that answered yes without a prompt while the desktop was hidden: replaced by
# the agent.
rm -f /etc/polkit-1/rules.d/49-topwork-programs.rules
