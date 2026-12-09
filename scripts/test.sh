#!/bin/sh
# Regression test of what runs without a person at the screen. Creates a virtual machine
# with the built app, checks it, shuts it down and moves it to the Trash.
#
# Usage: scripts/test.sh [release]   (resolute = Ubuntu 26.04, noble = Ubuntu 24.04)
#
# Covered: create, boot, agent ping, program list, program launch, keyring of programs,
# shared folder, port forward, shutdown. The first run for a release builds the desktop base image and takes
# 8 to 15 minutes more. Requirements: `make build` done, an SSH key in ~/.ssh, and a
# login session on the Mac (windows are opened).
set -u
release="${1:-resolute}"
root=$(cd "$(dirname "$0")/.." && pwd)
topwork="$root/build/Topwork.app/Contents/MacOS/Topwork"
name="test-$release-$$"
directory="$HOME/Library/Application Support/Topwork/$name"
log="$directory/vm.log"
share=$(mktemp -d)
failed=0
port=$((20000 + $$ % 10000))

pass() { echo "ok    $1"; }
fail() { echo "FAIL  $1"; failed=$((failed + 1)); }
# wait_for <seconds> <command…>: true as soon as the command succeeds.
wait_for() {
    limit=$1; shift
    waited=0
    until "$@" >/dev/null 2>&1; do
        [ "$waited" -ge "$limit" ] && return 1
        sleep 2; waited=$((waited + 2))
    done
}
guest() { INSTANCE="$name" "$root/scripts/guest-ssh.sh" "$@" 2>/dev/null; }
logged() { grep -q "$1" "$log"; }

[ -x "$topwork" ] || { echo "No build at $topwork. Run make build."; exit 2; }
echo "Topwork regression test: Ubuntu $release, virtual machine $name"

# 1. Create
echo marker-$$ > "$share/from-mac.txt"
if "$topwork" --create "$name" "--release=$release" "$share" >/dev/null 2>&1; then pass "create"; else
    fail "create"; exit 1
fi

# 2. Boot and agent. The base image may have to be built first.
if wait_for 1500 logged "VM started"; then pass "boot"; else fail "boot (no start within 25 min)"; fi
if wait_for 300 logged "received pong"; then pass "agent ping"; else fail "agent ping"; fi

# 3. Program list, without any setup
programs() { [ "$("$topwork" --apps "$name" list 2>/dev/null | wc -l)" -gt 5 ]; }
if wait_for 300 programs; then pass "program list"; else fail "program list"; fi

# A new virtual machine restarts once at the end of its first boot. The rest waits for it.
wait_for 240 guest test -e /var/lib/cloud/instance/boot-finished
sleep 20
wait_for 240 guest true
wait_for 120 programs

# 4. Program launch
"$topwork" --apps "$name" start Calculator >/dev/null 2>&1
if wait_for 60 logged "Apps: window [0-9]* “Calculator”"; then pass "program launch"; else fail "program launch"; fi

# 4b. Keyring of programs: answered through the stand-in on a program's bus, unlocked
"$topwork" --apps "$name" open "sh -c 'gdbus call --session --dest org.freedesktop.secrets --object-path /org/freedesktop/secrets --method org.freedesktop.DBus.Properties.Get org.freedesktop.Secret.Service Collections > /tmp/keyring.txt 2>&1'" >/dev/null 2>&1
keyring() { guest cat /tmp/keyring.txt | grep -q "collection/login"; }
if wait_for 40 keyring; then pass "keyring of programs"; else fail "keyring of programs"; fi

# 5. Shared folder, both directions
if [ "$(guest 'cat ~/Host/*/from-mac.txt ~/Host/from-mac.txt 2>/dev/null | head -1')" = "marker-$$" ]; then
    pass "shared folder: Mac to Ubuntu"
else fail "shared folder: Mac to Ubuntu"; fi
guest 'for d in ~/Host/* ~/Host; do [ -e "$d/from-mac.txt" ] && echo from-ubuntu > "$d/from-ubuntu.txt"; done'
if [ "$(cat "$share/from-ubuntu.txt" 2>/dev/null)" = from-ubuntu ]; then
    pass "shared folder: Ubuntu to Mac"
else fail "shared folder: Ubuntu to Mac"; fi

# 6. Port forward to a server that listens on localhost in Ubuntu
guest 'mkdir -p /tmp/www && echo forwarded > /tmp/www/index.html && cd /tmp/www && (setsid python3 -m http.server --bind 127.0.0.1 8765 >/dev/null 2>&1 &)'
"$topwork" --forward "$name" 8765 "$port" >/dev/null 2>&1
answer() { [ "$(curl -s -m 3 "http://127.0.0.1:$port/index.html")" = forwarded ]; }
if wait_for 30 answer; then pass "port forward"; else fail "port forward"; fi

# 7. Shutdown
pid=$(cat "$directory/vm.pid" 2>/dev/null)
started=$(date +%s)
[ -n "$pid" ] && kill -TERM "$pid"
stopped() { ! [ -e "$directory/vm.pid" ]; }
if wait_for 120 stopped; then
    seconds=$(($(date +%s) - started))
    if logged "stopping by force"; then fail "shutdown (forced after $seconds s)"; else pass "shutdown ($seconds s)"; fi
else fail "shutdown (still running after 120 s)"; fi

# The virtual machine of a passed test goes to the Trash; a failed one is kept to look at.
rm -rf "$share"
if [ "$failed" -eq 0 ]; then
    mv "$directory" "$HOME/.Trash/$name-$(date +%s)"
    echo "Passed."
else
    echo "$failed failed. The virtual machine is kept: $directory"
fi
exit "$failed"
