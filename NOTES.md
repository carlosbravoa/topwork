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

**Not verified yet**

- Guest-side checks over SSH (kernel modules, `/mnt/host` mount, cloud-init status). macOS
  blocked the agent's shell from the VM subnet: `ping` and `ssh` to 192.168.64.x fail at once
  with "No route to host" while the host side of the bridge answers. That is the signature of
  the Local Network privacy control, not of a guest problem.

**Measurements**

| Measure | Value | How |
| --- | --- | --- |
| First boot to graphical login | about 9 min | VM start 10:50:28Z; EFI variable store last written at the reboot, 10:59Z. Includes the `ubuntu-desktop-minimal` install |
| Later boots to login | not measured | |
| Idle host CPU at the login screen | 0.1% (VM XPC service), 0.0% (app) | `ps`, one sample |
| Host memory at the login screen | 2.3 GB resident (VM XPC service), 30 MB (app) | `ps` |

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
| Usable without GPU acceleration at Retina resolutions? | Milestone 2 |
| Does `VZVirtualMachineView` need the VM on the main queue? | The PoC uses the main queue. A private queue is not tested yet |
| Disk format and location of the `applevz` driver | Format: ASIF on macOS 26+, raw before (from the source). Location and permissions: milestone 5 |
| Does Ubuntu 26.04 behave the same? | Not tested. Set `"release"` in `config.json` to try |
