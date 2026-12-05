#!/bin/sh
# Copies the files of a STOPPED Multipass instance into a new PoC instance directory.
#
#   sudo scripts/copy-multipass-instance.sh <multipass-instance> [poc-instance]
#
# Multipass keeps instances under /var/root, readable by root only, hence sudo. The original
# files are only read. The copy is an APFS clone, so it is instant and takes no extra space
# until either side changes.
set -eu

die() { echo "error: $*" >&2; exit 1; }

[ $# -ge 1 ] || die "usage: sudo $0 <multipass-instance> [poc-instance]"
src_name=$1
dest_name=${2:-mp-$src_name}

[ "$(id -u)" -eq 0 ] || die "run this with sudo"
user=${SUDO_USER:-}
[ -n "$user" ] && [ "$user" != root ] || die "run this with sudo from your own account"
home=$(dscl . -read "/Users/$user" NFSHomeDirectory | awk '{print $2}')

state=$(sudo -u "$user" multipass info "$src_name" --format csv 2>/dev/null | awk -F, 'NR == 2 {print $2}')
[ -n "$state" ] || die "Multipass has no instance named '$src_name'"
[ "$state" = Stopped ] || die "instance '$src_name' is $state. Stop it first: multipass stop $src_name"

root="/var/root/Library/Application Support/multipassd"
src=$(find "$root" -type d -path "*/vault/instances/$src_name" 2>/dev/null | head -1)
[ -n "$src" ] || die "no instance directory for '$src_name' under $root"

dest="$home/Library/Application Support/MultipassDesktopPoC/$dest_name"
[ ! -e "$dest" ] || die "$dest already exists"
mkdir -p "$dest"
cp -Rc "$src" "$dest/multipass"

# The daemon's instance database has the MAC address and the sizes.
db=$(find "$root" -name multipassd-vm-instances.json 2>/dev/null | head -1)
[ -z "$db" ] || cp "$db" "$dest/multipass/multipassd-vm-instances.json"

chown -R "$user" "$dest"

echo "Source:  $src"
echo "Copy:    $dest/multipass"
echo
echo "Source directory (owner, mode, size):"
ls -la "$src"
echo
echo "First bytes of each file:"
for f in "$dest/multipass"/*; do
    [ -f "$f" ] || continue
    printf '  %-40s %s\n' "$(basename "$f")" "$(head -c 4 "$f" | LC_ALL=C tr -c '[:print:]' '.')"
done
