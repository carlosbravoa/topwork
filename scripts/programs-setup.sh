#!/bin/sh
# Prepares a running virtual machine for `Topwork --apps <name> …` (Linux programs
# in Mac windows) and starts the guest side. Usage: scripts/programs-setup.sh <vm name>
set -eu
name="${1:?usage: programs-setup.sh <vm name>}"
root=$(cd "$(dirname "$0")/.." && pwd)
tar -C "$root/guest/programs" --no-xattrs -cf - install.sh install-base.sh install-audio.sh install-auth.sh install-display.sh install-host.sh programs-runner.py programs-notify.py programs-keyring.py programs-auth.py wdcomp-gpu.patch |
    INSTANCE="$name" "$root/scripts/guest-ssh.sh" \
        'rm -rf /tmp/topwork-apps && mkdir /tmp/topwork-apps && tar -C /tmp/topwork-apps -xf - && sh /tmp/topwork-apps/install.sh'
