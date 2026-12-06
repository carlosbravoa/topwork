#!/bin/sh
# Prints the guest's IP address, looked up in the macOS NAT DHCP lease file.
set -eu
instance="${1:-default}"
config="$HOME/Library/Application Support/MultipassDesktopPoC/$instance/config.json"
[ -f "$config" ] || { echo "No config for instance '$instance' at $config" >&2; exit 1; }

mac=$(sed -n 's/.*"macAddress"[^"]*"\([^"]*\)".*/\1/p' "$config" | tr 'A-F' 'a-f')
[ -n "$mac" ] || { echo "No macAddress in $config" >&2; exit 1; }

# dhcpd_leases drops leading zeros in each octet (52:54:00:0a -> 52:54:0:a).
short=$(echo "$mac" | awk -F: '{ for (i = 1; i <= NF; i++) { sub(/^0/, "", $i); printf "%s%s", $i, (i < NF ? ":" : "") } }')

# The guest can hold several leases: systemd-networkd identifies itself with a DUID, not the
# MAC, so that lease only matches by host name, and old leases with the same host name stay in
# the file. So every match is a candidate, newest first, and the first one that answers wins.
name="desktop-$(echo "$instance" | tr 'A-Z' 'a-z' | sed 's/[^a-z0-9-]/-/g')"
candidates=$(awk -v mac="$short" -v name="$name" '
    /name=/       { sub(/.*name=/, ""); match_name = ($0 == name) }
    /ip_address=/ { sub(/.*ip_address=/, ""); ip = $0 }
    /hw_address=/ { sub(/.*hw_address=/, ""); if ($0 == "1," mac || match_name) print ip }
    /^}/          { match_name = 0 }' /var/db/dhcpd_leases 2>/dev/null)

[ -n "$candidates" ] || { echo "No DHCP lease yet for $mac" >&2; exit 1; }
for ip in $candidates; do
    if ping -c 1 -t 1 "$ip" >/dev/null 2>&1; then echo "$ip"; exit 0; fi
done
# Nothing answered (the guest may be down or still booting): fall back to the newest lease.
echo "$candidates" | head -1
