# Notes and findings

## Milestone 1: boot to desktop

Tested on 2026-12-05: Apple M5 (10 cores, 16 GB), macOS 27.0 (26A428), Swift 6.4.2 from the
Command Line Tools (SDK 27.2), qemu-img 11.1.4. Guest: Ubuntu 24.04 arm64 cloud image, 4 vCPUs,
8 GB, 40 GB disk.

**Works**

- `make run` downloads and verifies the image, converts it, builds the seed ISO and starts the VM.
  Image preparation took 71 s, of which 69 s was the download.
- The window shows the guest display. The first boot installs the desktop and reboots by itself
  into the graphical login screen (seen by Carlos).
- Login as `ubuntu` at the graphical login screen works with keyboard and mouse (checked by
  Carlos).
- The desktop install grew the disk to 7.6 GB on the host (the 40 GB file is sparse).

- Guest side, checked over SSH once macOS allowed the agent onto the VM subnet (Local Network
  privacy control): `virtio_gpu`, `virtio_snd`, `virtiofs` and `vmw_vsock_virtio_transport` are
  loaded, `hostshare` is mounted at `/mnt/host`, `spice-vdagentd` is active, kernel
  6.8.0-155-generic.

**Measurements**

| Measure | Value | How |
| --- | --- | --- |
| First boot to graphical login | about 9 min | VM start 10:50:28Z; EFI variable store last written at the reboot, 10:59Z. Includes the `ubuntu-desktop-minimal` install |
| Later boots to login | 2 min 3 s before the fix in milestone 2, 3.1 s after | `systemd-analyze` in the guest; the login screen is drawn a few seconds later |
| Idle host CPU at the login screen | 0.1% (VM XPC service), 0.0% (app) | `ps`, one sample |
| Host memory at the login screen | 2.3 GB resident (VM XPC service), 30 MB (app) | `ps` |

## Milestone 2: display and input quality

Same host. Built-in display: 2560x1664 panel in a scaled mode that looks like 1470x956, so the
backing scale is 2 and a full-screen window is 2936x1846 pixels, more than the panel has.

**Works**

- Resize. The guest mode follows the window: 2560x1600 for the initial 1280x800 window,
  2000x1248 after shrinking to 1002x652, and so on. GNOME re-lays itself out, no black bars.
- Full screen. The guest switched to 2936x1846 and back to the window size on exit.
- Retina. With the scale helper (below) GNOME runs at 200% on a pixel-exact display, in the
  session and on the login screen, and keeps it across resizes.
- Non-Retina mode (`"retina": false`): the guest gets the size in points (1280x800, then
  1096x694 after a resize) and the view stretches it.
- Mouse clicks land where expected at every size tried.
- Shut Down Guest with a user logged in: the guest powered off in 4 s, without a GNOME
  confirmation dialog.

- System keys reach the guest. Carlos pressed them on the real keyboard while a script read the
  guest's keyboard device (`/dev/input/by-id/*event-kbd`). Cmd alone, Cmd+Tab, Cmd+Space, Cmd+Q
  and Cmd+H arrived as `LEFTMETA` alone or with the second key, and Ctrl+Shift+Up arrived
  complete. The app kept running after Cmd+Q. Cmd is the Super key in the guest, so copy and
  paste there are Ctrl+C and Ctrl+V, not Cmd+C and Cmd+V.
- The agent's own synthetic keystrokes do not work in the VM view: every key arrives as "A"
  (key code 0). Keyboard tests need a person.

  Nothing happened on the macOS side (no app switcher, Spotlight or Mission Control).

**Not verified yet**

- Moving the window between a Retina and a non-Retina display.
- Subjective smoothness (window dragging, video) without GPU acceleration.

**Measurements**

| Measure | Value |
| --- | --- |
| Boot to `graphical.target` | 3.0 to 3.1 s (three boots) |
| Idle host CPU, desktop session open, 1720x1088 at 200% | 0.2 to 0.7% (VM XPC service, three samples) |

**Fixed**

- Every boot after the desktop install took two minutes. The desktop moves the network to
  NetworkManager, systemd-networkd then manages no link, and
  `systemd-networkd-wait-online.service` waits for its 120 s timeout. `user-data` now disables
  that unit. This also explains the two DHCP leases: networkd before, NetworkManager after.
- The window offered tab-bar menu items. Tabbing is now disallowed.

### Retina scaling needs help from the guest

`automaticallyReconfiguresDisplay` gives the guest the window's size in backing pixels. The
virtio-gpu device has no EDID (`features: -virgl -edid` in the kernel log, empty `edid` file),
so the guest sees no physical size and Mutter picks 100%. Everything is drawn half-size.

Setting 200% by hand does not last: Mutter went back to 100% at the next resize, because each
resize is a hotplug with a new preferred mode.

What the PoC does:

- `guest/multipass-desktop-scale.py` listens for Mutter's `MonitorsChanged` signal and
  re-applies the scale from `/etc/multipass-desktop/scale` through
  `org.gnome.Mutter.DisplayConfig.ApplyMonitorsConfig`. It is autostarted in user sessions
  (`/etc/xdg/autostart`) and in the GDM greeter (`/usr/share/gdm/greeter/autostart`).
- The scale file is written by cloud-init from the `retina` setting, so it is fixed when the
  instance is created. The guest channel of milestone 4 is the place to send it live.
- `"retina": false` turns the automatic reconfiguration off and calls
  `VZGraphicsDisplay.reconfigure(sizeInPixels:)` with the view size in points. This works with
  any guest, renders a quarter of the pixels, and looks softer. It is the right mode for a
  guest without the helper, such as a stock Multipass instance (milestone 5).

The framework has no way to give a virtio display a pixel density. `pixelsPerInch` exists only
on `VZMacGraphicsDisplayConfiguration`, for macOS guests.

The cloud-init delivery of the helper (`write_files` in `user-data`) has not run yet: the
test instance got the helper by hand. A fresh instance is needed to check it.

## Findings

**Multipass uses ASIF, not raw, on macOS 26 and later.** `applevz_utils.mm` converts images to
raw only on older systems. On macOS 26+ it converts qcow2 to raw with `qemu-img`, then to ASIF
with `diskutil image create from … -f asif`, and resizes with `diskutil image resize`. The PoC
uses raw, as the spec says. Milestone 5 has to handle an ASIF disk on this machine.

**Multipass recreates the EFI variable store on every start**
(`VZEFIVariableStoreInitializationOptionAllowOverwrite` in `applevz_bridge.mm`). The PoC creates
it once and reuses it, so boot entries persist.

**The VM process is not the app.** The guest runs in the system XPC service
`com.apple.Virtualization.VirtualMachine`. CPU and memory have to be measured there.

**The guest gets two DHCP leases.** On first boot systemd-networkd identifies itself with a
DUID, and after the desktop install a second lease appears keyed by the MAC address, with a
different IP. `scripts/guest-ip.sh` matches by MAC or by host name and takes the newest lease.
Which client asks for the second lease is not confirmed (NetworkManager is the likely one).

**The cloud image ships the `virtual` kernel flavour.** `user-data` installs
`linux-image-generic` so that `linux-modules-extra` (sound and other drivers) is present after
the reboot. Whether the display would work without it was not tested.

**cloud-init's `mounts` module cannot be used for virtiofs.** It expects a block device name and
drops other entries, so the `hostshare` line is appended to `/etc/fstab` from `runcmd`.

**The guest password is stored in clear text** in `guest-password` and inside `seed.iso` (both
mode 0600). Acceptable for a PoC only.

## Open questions

| Question | Status |
| --- | --- |
| Clipboard under GNOME Wayland or only Xorg? | Milestone 3 |
| Usable without GPU acceleration at Retina resolutions? | Partly answered. There is no acceleration: the device reports `-virgl`. Idle cost is under 1% host CPU. Smoothness under load is not judged yet. No search was made yet for an API on macOS 27 that adds acceleration for Linux guests |
| Wayland or Xorg by default? | Wayland (`loginctl`), with Xwayland running |
| Does `VZVirtualMachineView` need the VM on the main queue? | The PoC uses the main queue. A private queue is not tested yet |
| Disk format and location of the `applevz` driver | Format: ASIF on macOS 26+, raw before (from the source). Location and permissions: milestone 5 |
| Does Ubuntu 26.04 behave the same? | Not tested. Set `"release"` in `config.json` to try |
