# Spec: Multipass desktop window on macOS (PoC)

Dec 5, 2026 · @Carlos

## Goal

Build a native macOS app that boots an Ubuntu desktop VM with Apple's Virtualization framework and shows it in a real window (`VZVirtualMachineView`), with no RDP, VNC or X11 forwarding.

The PoC proves the display path and the host integration features. It runs standalone, next to Multipass, without changing `multipassd`.

**Non-goals**

- Changes to the Multipass daemon, CLI or Flutter GUI
- Per-application seamless windows
- GPU acceleration in the guest
- Intel Macs, QEMU driver
- App Store distribution, notarization

## Context

Multipass ([canonical/multipass](https://github.com/canonical/multipass)) has an `applevz` driver since 1.17. QEMU on macOS is deprecated.

- Backend code: `src/platform/backends/applevz/` (`applevz_bridge.mm` builds the `VZVirtualMachineConfiguration`).
- It configures disk, cloud-init ISO, EFI boot, entropy, network (vmnet, bridged) and memory balloon. It has no graphics, keyboard, pointer, audio, console or file-sharing device.
- The VM is created inside `multipassd`, a root LaunchDaemon (`packaging/macos/com.canonical.multipassd.plist.in`).

**Constraint that drives the design:** `VZVirtualMachineView` must live in the same process as the `VZVirtualMachine`. A root daemon has no window session, and the framework has no public API to export the framebuffer. So the VM must be owned by a process in the user's GUI session.

Read the backend code before starting, to reuse its disk, EFI and cloud-init conventions.

## Architecture

One Swift app, one VM per window. The app process owns the `VZVirtualMachine` and its view.

| Component | Responsibility |
| --- | --- |
| `VMConfig` | Builds `VZVirtualMachineConfiguration` from a small JSON file (CPUs, memory, disk path, shared folders) |
| `ImagePreparer` | Downloads the Ubuntu arm64 cloud image, converts it to raw, resizes it, builds the cloud-init seed ISO |
| `VMWindow` | AppKit window hosting `VZVirtualMachineView`; start, stop, pause; full screen |
| `GuestChannel` | vsock listener on the host for a future guest agent |
| `guest/` | cloud-init `user-data` plus a small guest agent stub (systemd unit, Python) |

State lives in `~/Library/Application Support/MultipassDesktopPoC/<instance>/` (disk, EFI variable store, seed ISO, config).

Use Swift 5.9+, AppKit (SwiftUI wrapper is fine), no third-party dependencies. Target macOS 14+, Apple Silicon.

## Requirements

**VM configuration**

| Function | Framework class |
| --- | --- |
| Platform, boot | `VZGenericPlatformConfiguration`, `VZEFIBootLoader` + `VZEFIVariableStore` |
| Disk, seed ISO | `VZVirtioBlockDeviceConfiguration` (raw image; ISO read-only) |
| Display | `VZVirtioGraphicsDeviceConfiguration`, one scanout, 1920x1200 initial |
| Input | `VZUSBKeyboardConfiguration`, `VZUSBScreenCoordinatePointingDeviceConfiguration` |
| Audio | `VZVirtioSoundDeviceConfiguration` with output and input streams |
| Clipboard | `VZVirtioConsoleDeviceConfiguration` port with `VZSpiceAgentPortAttachment` |
| Network | `VZNATNetworkDeviceAttachment` (no root needed) |
| Shared folders | `VZVirtioFileSystemDeviceConfiguration`, tag `hostshare` |
| Guest channel | `VZVirtioSocketDeviceConfiguration` |
| Misc | Entropy, memory balloon |

**View**

- `capturesSystemKeys = true`
- `automaticallyReconfiguresDisplay = true`, so the guest resolution follows the window size
- Closing the window asks the guest to shut down (`requestStop`), with a forced stop after a timeout

**Guest (cloud-init)**

- Ubuntu 24.04 LTS arm64 cloud image
- Packages: `ubuntu-desktop-minimal`, `spice-vdagent`
- User `ubuntu` with a password set for GDM login, plus the host user's SSH key
- Mount `hostshare` with virtiofs at `/mnt/host` via fstab
- Reboot into the graphical target when the install finishes

**Defaults:** 4 vCPUs, 8 GB RAM, 40 GB disk, all overridable in the config file.

## Milestones

Do them in order. Stop and report after each one.

1. **Boot to desktop.** `make run` prepares the image and opens a window that reaches the GDM login. Login works with keyboard and mouse.
2. **Display and input quality.** Window resize changes the guest resolution. Full screen and Retina scaling work. Cmd and other system keys reach the guest.
3. **Host integration.** Copy and paste of text works both ways. Audio plays on the host. A host folder is readable and writable at `/mnt/host`.
4. **Guest channel.** A guest agent stub connects over vsock; the host sends `ping` and logs `pong`.
5. **Multipass instance.** Boot a copy of a stopped `applevz` Multipass instance disk in the app. Document where Multipass stores it, its format, and what had to change.
6. **Integration note (no code).** One page on how this becomes a per-instance helper launched for `multipassd`: lifecycle, how the daemon passes a vmnet file handle (`VZFileHandleNetworkDeviceAttachment`), signing and entitlements.

**Report with each milestone:** what works, what does not, boot time to login, idle host CPU, and the macOS and hardware versions tested.

## Build and rules

- Buildable from the terminal: Swift Package or Xcode project driven by a `Makefile` (`make build`, `make run`, `make clean`).
- Sign ad hoc with the `com.apple.security.virtualization` entitlement. The app will not start a VM without it.
- Image conversion may use `qemu-img` from Homebrew; ISO creation uses `hdiutil makehybrid`. Check for both and fail with a clear message.
- Never touch live Multipass instance files. Milestone 5 works on a copy, with the instance stopped.
- No private Apple APIs.
- Keep a `README.md` with setup steps and a `NOTES.md` with findings.

## Open questions to answer

- Does clipboard sharing work in the default GNOME Wayland session, or only under Xorg?
- Is the desktop usable without GPU acceleration at Retina resolutions? Note any API on the installed macOS that adds acceleration for Linux guests.
- Does `VZVirtualMachineView` require the VM on the main queue? The Multipass backend uses a private dispatch queue per VM.
- What disk format and location does the `applevz` driver use, and are they readable without root?
- Does Ubuntu 26.04 behave the same as 24.04?
