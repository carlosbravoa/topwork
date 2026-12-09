#!/bin/sh
# Installs the view of the shared folders that `Host` in a home folder points to.
# Run as root: by install-base.sh, and by install.sh through sudo.
#
# With several shared folders, /mnt/host is a folder made up by the Virtualization
# framework. Its answer to statx(2) lacks owner, size and times, and GLib reports
# "Numerical result out of range": Files shows a link to it as broken. The view is a
# folder in /run with one link per shared folder. With one shared folder, /mnt/host is
# that folder and the view is a link to it.
set -eu
mkdir -p /usr/local/lib/topwork-apps
cat > /usr/local/lib/topwork-apps/host-view <<'SCRIPT'
#!/bin/sh
view=/run/topwork-host
rm -rf "$view"
if mountpoint -q /mnt/host && [ "$(stat -c %Y /mnt/host)" = 0 ]; then
    mkdir -m 755 "$view"
    for folder in /mnt/host/*; do
        [ -e "$folder" ] && ln -s "$folder" "$view/"
    done
else
    ln -s /mnt/host "$view"
fi
for link in /home/*/Host; do
    [ -L "$link" ] || continue
    case "$(readlink "$link")" in
    /mnt/host | "$view")
        ln -sfn "$view" "$link"
        chown -h --reference="$(dirname "$link")" "$link"
        ;;
    esac
done
SCRIPT
chmod 755 /usr/local/lib/topwork-apps/host-view
cat > /etc/systemd/system/topwork-host.service <<'UNIT'
[Unit]
Description=Topwork: view of the shared folders for Host in the home folder
After=mnt-host.mount local-fs.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/lib/topwork-apps/host-view

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable --quiet topwork-host.service
systemctl restart topwork-host.service || true
