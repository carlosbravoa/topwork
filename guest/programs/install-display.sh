#!/bin/sh
# Marks the GPU device of Topwork as the boot display of the virtual machine.
# Run as root: by install-base.sh, and by install.sh through sudo.
#
# GDM of Ubuntu 26.04 waits 10 seconds for a display device with the mark `boot_vga`
# before it starts the login screen, and GNOME Shell prefers a device with that mark.
# Linux gives the mark to a VGA device whose memory access the firmware has enabled; the
# firmware of the Virtualization framework leaves the device disabled, so no device has
# it. The unit below places a file with the value 1 over the attribute of the device.
# It applies when the device is VGA compatible (Topwork 1.0) and no device has the mark.
set -eu
mkdir -p /usr/local/lib/topwork-apps
cat > /usr/local/lib/topwork-apps/boot-display <<'SCRIPT'
#!/bin/sh
for device in /sys/bus/pci/devices/*; do
    [ -e "$device/boot_vga" ] || continue
    [ "$(cat "$device/vendor")" = 0x1af4 ] && [ "$(cat "$device/device")" = 0x1050 ] || continue
    if cat /sys/bus/pci/devices/*/boot_vga 2>/dev/null | grep -qx 1; then exit 0; fi
    echo 1 > /run/topwork-boot-vga
    mount --bind /run/topwork-boot-vga "$device/boot_vga"
    exit 0
done
SCRIPT
chmod 755 /usr/local/lib/topwork-apps/boot-display
cat > /etc/systemd/system/topwork-boot-display.service <<'UNIT'
[Unit]
Description=Topwork: mark of the boot display for the login screen
Before=display-manager.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/lib/topwork-apps/boot-display

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable --quiet topwork-boot-display.service
systemctl restart topwork-boot-display.service || true
