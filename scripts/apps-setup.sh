#!/bin/sh
# Spike: prepares a running virtual machine for `Topwork --apps <name> …` (Linux programs
# in Mac windows) and starts the guest side. Usage: scripts/apps-setup.sh <vm name>
set -eu
name="${1:?usage: apps-setup.sh <vm name>}"
root=$(cd "$(dirname "$0")/.." && pwd)
tar -C "$root/spike/apps" --no-xattrs -cf - install.sh wdrun.py wdnotify.py wdcomp-gpu.patch |
    INSTANCE="$name" "$root/scripts/guest-ssh.sh" \
        'rm -rf /tmp/topwork-apps && mkdir /tmp/topwork-apps && tar -C /tmp/topwork-apps -xf - && sh /tmp/topwork-apps/install.sh'
