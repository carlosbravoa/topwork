#!/bin/sh
# Runs a command in the guest (or opens a shell) over SSH.
set -eu
instance="${INSTANCE:-default}"
ip=$("$(dirname "$0")/guest-ip.sh" "$instance")
exec ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
    -o ConnectTimeout=5 "ubuntu@$ip" "$@"
