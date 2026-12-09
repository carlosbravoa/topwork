#!/bin/sh
# Installs what the authentication agent of program support (programs-auth.py) needs from
# the system. Run as root: by install-base.sh, and by install.sh through sudo.
#
# polkit sends the authorisation requests of processes outside a login session to the
# agent of the user's display session. This unit holds a session open that is the display
# session while the user has no desktop login, and programs-auth.py registers for it.
# Its type is `tty`: logind prefers a graphical session as the display session, so a
# desktop login takes that place. (As a graphical session it kept the place, and GNOME
# Shell, which asks logind for the display session to find its seat, ran without a screen.)
set -eu
cat > /etc/pam.d/topwork-apps <<'PAM'
# Topwork: a session of logind for the authorisation prompts of programs in Mac windows.
account  required  pam_permit.so
session  required  pam_systemd.so class=user type=tty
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
# A session of the earlier, graphical type is ended; the agent starts the unit again.
for unit in $(systemctl list-units --plain --no-legend 'topwork-apps-session@*' | awk '{print $1}'); do
    session=$(loginctl list-sessions --no-legend | awk '{print $1}' | while read -r id; do
        [ "$(loginctl show-session "$id" -p Service --value 2>/dev/null)" = topwork-apps ] &&
            [ "$(loginctl show-session "$id" -p Type --value 2>/dev/null)" != tty ] && echo "$id"
        # The status of the loop is the status of this assignment, and the script ends on
        # an error: without `true`, a session of the current type ended the installation.
        true
    done)
    if [ -n "$session" ]; then systemctl restart "$unit"; fi
done
# The rule that answered yes without a prompt while the desktop was hidden: replaced by
# the agent.
rm -f /etc/polkit-1/rules.d/49-topwork-programs.rules
