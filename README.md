# Multipass Desktop PoC

A native macOS app that boots an Ubuntu desktop VM with Apple's Virtualization framework and
shows it in a window (`VZVirtualMachineView`). No RDP, VNC or X11 forwarding.

It runs standalone, next to Multipass, and does not touch `multipassd`. The spec is in
[Docs](Docs/Spec%20Multipass%20desktop%20window%20on%20macOS%20(PoC).md); findings are in
[NOTES.md](NOTES.md), and the path to a `multipassd` integration is in the
[integration note](Docs/Integration%20note.md).

## Requirements

- Apple Silicon Mac, macOS 14 or later
- Swift 5.9+ (Xcode or the Command Line Tools: `xcode-select --install`)
- `qemu-img`, to convert the Ubuntu cloud image: `brew install qemu`
- Build tools and libepoxy for virglrenderer, which backs the prototype GPU device:
  `brew install libepoxy meson ninja pkgconf`. The first `make build` downloads
  virglrenderer 1.3.0, applies the patches in `patches/` and builds it into `vendor/`
- An SSH public key in `~/.ssh` (optional, for `make ssh`): `ssh-keygen -t ed25519`

## Usage

```sh
make build   # swift build, assemble build/MultipassDesktopPoC.app, sign ad hoc
make run     # build, then run the default instance with logs in the terminal
make ssh     # open a shell in the running guest
make ip      # print the guest's IP address
make clean
```

Use `INSTANCE=name` with `run`, `ssh` and `ip` to work with another instance.

The first `make run` downloads the Ubuntu 24.04 arm64 cloud image (about 600 MB, checksum
verified, cached in `~/Library/Caches/MultipassDesktopPoC`), converts it to a raw disk and
builds the cloud-init seed ISO. The first boot then installs `ubuntu-desktop-minimal` and
reboots into the GDM login screen. That takes several minutes; the window shows the text
console meanwhile.

Log in as `ubuntu`. The password is generated on first run and stored in the instance
directory, in the file `guest-password`.

Closing the window, quitting the app or pressing Ctrl-C in the terminal asks the guest to shut
down, and stops it by force after 30 seconds.

A guest agent connects to the app over vsock as soon as the guest boots. The app pings it on
each connection and logs `Guest channel: received pong`. "Virtual Machine > Ping Guest Agent"
sends another ping.

## Booting a copy of a Multipass instance

Multipass keeps its instances under `/var/root`, so the copy needs `sudo`. The instance must be
stopped; the original files are only read.

```sh
multipass stop my-instance
sudo scripts/copy-multipass-instance.sh my-instance      # creates the PoC instance mp-my-instance
```

Then write `~/Library/Application Support/MultipassDesktopPoC/mp-my-instance/config.json`.
Take the sizes and `mac_addr` from `multipass/multipassd-vm-instances.json` in that directory:

```json
{
  "cpus": 2,
  "memoryMiB": 2048,
  "diskPath": "multipass/ubuntu-24.04-server-cloudimg-arm64.asif",
  "seedPath": "multipass/cloud-init-config.iso",
  "macAddress": "52:54:00:xx:xx:xx",
  "retina": false
}
```

and run `make run INSTANCE=mp-my-instance`. Do not run the copy and the original at once.

## Instance state

Each instance lives in `~/Library/Application Support/MultipassDesktopPoC/<instance>/`:

| File | Content |
| --- | --- |
| `config.json` | Instance settings (below) |
| `disk.raw` | Raw disk image, sparse |
| `efivars` | EFI variable store |
| `seed.iso` | cloud-init NoCloud seed (`user-data`, `meta-data`) |
| `machine-id` | `VZGenericMachineIdentifier` |
| `guest-password` | Password of the `ubuntu` user |
| `share/` | Default shared folder, mounted at `/mnt/host` in the guest |

`config.json` is created on first run. All keys are optional:

```json
{
  "cpus": 4,
  "memoryMiB": 8192,
  "diskGiB": 40,
  "release": "noble",
  "diskPath": "/path/to/disk.raw",
  "seedPath": "/path/to/cloud-init.iso",
  "sharedFolders": ["~/Projects"],
  "retina": true,
  "customGPU": false,
  "customGPUOnly": false,
  "customGPU3D": false,
  "macAddress": "generated on first run"
}
```

`customGPU: true` (macOS 27) adds a prototype virtio-gpu device implemented by the app and
shows it in a second window. With `customGPUOnly: true` as well, it is shown in the
main window instead, fixed at 1920x1200; the guest then needs the kernel parameter
`video=Virtual-1:d` so it ignores the framework's display, which stays attached for input. `customGPU3D: true` adds OpenGL acceleration for the
guest through virglrenderer. See [NOTES.md](NOTES.md).

`retina: true` gives the guest one pixel per screen pixel and scales GNOME to 200%. `false`
gives it one pixel per point and stretches the picture: softer, but lighter to render. The
guest side of this setting is fixed when the instance is created; to change it later, also
write `1` or `2` to `/etc/multipass-desktop/scale` in the guest.

`diskGiB` and `release` only apply when the disk is created. To start over, delete the
instance directory.

## Layout

| Path | Purpose |
| --- | --- |
| `Sources/MultipassDesktopPoC/Instance.swift` | Instance directory and `config.json` |
| `Sources/MultipassDesktopPoC/VMConfig.swift` | Builds the `VZVirtualMachineConfiguration` |
| `Sources/MultipassDesktopPoC/ImagePreparer.swift` | Image download, raw conversion, seed ISO |
| `Sources/MultipassDesktopPoC/VMWindow.swift` | Window, `VZVirtualMachineView`, VM lifecycle |
| `Sources/MultipassDesktopPoC/CustomGPU.swift` | Prototype virtio-gpu device (2D and virgl) on the macOS 27 custom Virtio device API |
| `Sources/CVirgl/` | C layer around virglrenderer and Apple's OpenGL, used by the prototype device |
| `Sources/MultipassDesktopPoC/GuestChannel.swift` | vsock listener for the guest agent (`ping` and `pong`) |
| `Sources/MultipassDesktopPoC/main.swift` | App delegate and menu |
| `guest/user-data.yaml` | cloud-init template |
| `guest/multipass-desktop-scale.py` | Guest helper that keeps the GNOME scale across resizes |
| `guest/multipass-desktop-agent.py` | Guest agent stub and its systemd unit; connects to the host over vsock |
| `guest/51-multipass-desktop-audio.lua` | WirePlumber rule that exposes the microphone |
| `scripts/` | `guest-ip.sh` and `guest-ssh.sh`, used by `make ip` and `make ssh`; `build-virglrenderer.sh` |
| `patches/` | Changes to virglrenderer needed on Apple's OpenGL |
| `Resources/` | `Info.plist` and the `com.apple.security.virtualization` entitlement |
