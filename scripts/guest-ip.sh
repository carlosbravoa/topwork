#!/bin/sh
# Prints the guest's IP address, looked up by MAC in the macOS NAT DHCP lease file.
set -eu
instance="${1:-default}"
config="$HOME/Library/Application Support/MultipassDesktopPoC/$instance/config.json"
[ -f "$config" ] || { echo "No config for instance '$instance' at $config" >&2; exit 1; }

mac=$(sed -n 's/.*"macAddress"[^"]*"\([^"]*\)".*/\1/p' "$config" | tr 'A-F' 'a-f')
[ -n "$mac" ] || { echo "No macAddress in $config" >&2; exit 1; }

# dhcpd_leases drops leading zeros in each octet (52:54:00:0a -> 52:54:0:a).
short=$(echo "$mac" | awk -F: '{ for (i = 1; i <= NF; i++) { sub(/^0/, "", $i); printf "%s%s", $i, (i < NF ? ":" : "") } }')

# The guest can hold two leases: systemd-networkd identifies itself with a DUID, not the MAC,
# so that lease only matches by host name. The file lists the newest lease first.
name="desktop-$(echo "$instance" | tr 'A-Z' 'a-z' | sed 's/[^a-z0-9-]/-/g')"
ip=$(awk -v mac="$short" -v name="$name" '
    /name=/       { sub(/.*name=/, ""); match_name = ($0 == name) }
    /ip_address=/ { sub(/.*ip_address=/, ""); ip = $0 }
    /hw_address=/ { sub(/.*hw_address=/, ""); if (found == "" && ($0 == "1," mac || match_name)) found = ip }
    END { print found }' /var/db/dhcpd_leases 2>/dev/null)

[ -n "$ip" ] || { echo "No DHCP lease yet for $mac" >&2; exit 1; }
echo "$ip"
