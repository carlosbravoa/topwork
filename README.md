# Multipass Desktop PoC

A native macOS app that boots an Ubuntu desktop VM with Apple's Virtualization framework and
shows it in a window (`VZVirtualMachineView`). No RDP, VNC or X11 forwarding.

It runs standalone, next to Multipass, and does not touch `multipassd`. The spec is in
[Docs](Docs/Spec%20Multipass%20desktop%20window%20on%20macOS%20(PoC).md); findings are in
[NOTES.md](NOTES.md).

## Requirements

- Apple Silicon Mac, macOS 14 or later
- Swift 5.9+ (Xcode or the Command Line Tools: `xcode-select --install`)
- `qemu-img`, to convert the Ubuntu cloud image: `brew install qemu`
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
  "sharedFolders": ["~/Projects"],
  "macAddress": "generated on first run"
}
```

`diskGiB` and `release` only apply when the disk is created. To start over, delete the
instance directory.

## Layout

| Path | Purpose |
| --- | --- |
| `Sources/MultipassDesktopPoC/Instance.swift` | Instance directory and `config.json` |
| `Sources/MultipassDesktopPoC/VMConfig.swift` | Builds the `VZVirtualMachineConfiguration` |
| `Sources/MultipassDesktopPoC/ImagePreparer.swift` | Image download, raw conversion, seed ISO |
| `Sources/MultipassDesktopPoC/VMWindow.swift` | Window, `VZVirtualMachineView`, VM lifecycle |
| `Sources/MultipassDesktopPoC/main.swift` | App delegate and menu |
| `guest/user-data.yaml` | cloud-init template |
| `Resources/` | `Info.plist` and the `com.apple.security.virtualization` entitlement |
