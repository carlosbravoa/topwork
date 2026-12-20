# Topwork technical notes

This file is the technical reference for developers of Topwork, a native macOS application
for Ubuntu virtual machines on Apple's Virtualization framework. It records how each part
works, the reason for each design choice that is hard to infer from the code, measured
values, the verification status of each feature, known gaps, test aids and build facts. The
user documentation is in `README.md`; the work plan is in `Docs/1.0-beta-plan.md`.

Sections:

1. Test environment
2. Processes, files and settings
3. Image preparation and creation of a virtual machine
4. Guest setup
5. Display through the Virtualization framework
6. The virtio-gpu device of Topwork
7. OpenGL in the guest (virgl)
8. Vulkan in the guest (Venus)
9. Guest channel and guest agents
10. Sleep, clock, shutdown and quitting
11. Host integration: folders, clipboard, audio, ports, files, USB
12. Linux programs as Mac windows
13. Guest memory
14. Build, signing and release
15. Test aids
16. Regression suite
17. Planned work and limits

Marks used in this file: "Verified" states what was checked and how. "Unverified" lists what
was never checked. "(not re-verified)" marks a fact from an early measurement whose validity
for the current code was not confirmed.

## 1. Test environment

All measurements in this file were taken on one Mac unless a section states otherwise.

| Item | Value |
| --- | --- |
| Host | Apple M5, 10 cores, 16 GB, macOS 27.0 (26A428) |
| Toolchain | Swift 6.4.2 from the Command Line Tools, SDK 27.2 |
| Built-in display | 2560x1664 panel in a scaled mode of 1470x956 points, backing scale 2; a full-screen window is 2936x1846 pixels |
| Ubuntu 24.04 guest | 24.04.5, kernel 6.8, GNOME 46, Mesa 25.2.8 |
| Ubuntu 26.04 guest | 26.04.1, kernel 7.0.0-44, GNOME 50, Mesa 26.2.4, WirePlumber 0.5.13 |
| Default guest size | 4 vCPUs; other values are stated with each measurement |

Many checks were made with the screen of the Mac locked, by script, over SSH and from frame
dumps. Each section states which results were seen by a person. Other Macs and other macOS
versions are untested.

Test virtual machines named in this file: `check2404` and `check2604` (one per release),
`vk2604` (created with the Vulkan option, automatic login enabled), `base24`, `base26` and
`base26b` (created from base images with program support), `kr26` and `mem26` (created
for the keyring and memory checks). Except for `check2404`, `check2604` and `vk2604`, these
were moved to the Trash after use.

## 2. Processes, files and settings

This section describes the processes of Topwork, their bundle identifiers, the files of a
virtual machine and the keys of its settings file. Later sections refer to these names.

### Processes and bundle identifiers

| Process | Bundle | Identifier | Purpose |
| --- | --- | --- | --- |
| Manager | `Topwork.app` | `cl.brv.topwork.manager` | List of virtual machines, creation, settings, Programs section |
| VM helper | `Contents/Helpers/TopworkVM.app` (same binary) | `cl.brv.topwork` | One process per running virtual machine: the machine, the GPU device, the desktop window and every Linux window |
| Launcher | `Contents/Helpers/TopworkLauncher`, copied into each launcher app | `cl.brv.topwork.launcher.<vm>-<program>` | Dock icon of one Linux program; passes requests to the VM helper |

- A virtual machine is a process of its own so that it has its own Dock icon and keeps
  running when the manager is closed.
- Running virtual machines are found by the manager through `vm.pid` in the instance
  directory. A stop is requested with SIGTERM, which the VM helper turns into a guest
  shutdown. A start of a virtual machine that already runs brings its process forward.
- The guest itself runs in the system XPC service
  `com.apple.Virtualization.VirtualMachine`. CPU and memory of a guest are measured on that
  process. At the login screen it used 2.3 GB resident and 0.1% CPU, the VM helper 30 MB
  (framework display, 8 GB guest; not re-verified).
- macOS treats the VM helper as an application separate from the manager: microphone and
  notification permissions are requested for the helper.
- SwiftUI is built without Xcode. The `@State` macro requires a compiler plugin that the
  Command Line Tools lack, so all view state is held in `ManagerModel` (`@Published`).
- `VZVirtualMachineView` works with a machine created on a private queue
  (`VZVirtualMachine(configuration:queue:)`); the view was attached on the main thread and
  showed a text console. Input and resize were untested in that arrangement. Topwork uses
  the main queue.
- Synthetic key events posted by automation tools arrive in `VZVirtualMachineView` as key
  code 0 ("A"). Keyboard tests of the desktop window require a person.

### Files of a virtual machine

The instance directory is `~/Library/Application Support/Topwork/<name>/`.

| File | Content |
| --- | --- |
| `config.json` | Settings (next table). Watched by the VM helper for port forwarding changes |
| `disk.raw` | Disk, a sparse raw image |
| `seed.iso` | cloud-init seed (NoCloud) |
| `efivars` | EFI variable store. Created once and reused, so boot entries persist |
| `machine-id` | Generic machine identifier of the framework |
| `vm.pid` | Process ID of the VM helper while it runs |
| `vm.log` | Log of the VM helper |
| `guest-password-hash` | SHA-512 crypt hash of the password, mode 0600 |
| `guest-password` | Clear-text password, only for a virtual machine whose password was generated by Topwork |
| `port-forwards.json` | State of the forwarded ports, written by the VM helper |
| `desktop-shown` | Present while the desktop window is shown |
| `fault` | Written when the renderer stalls (section 6) |
| `frame.png`, `frame-view.png` | Frame dumps written on SIGUSR1 |
| `share/` | Default shared folder |
| `apps/` | `programs.tsv`, one PNG icon per program, `launchers/` |
| `apps-requests/` | One file per request to the VM helper |
| `apps-request` | Single request file, still read for the test verbs |

The cache directory is `~/Library/Caches/Topwork`: cloud images, desktop base images
(`<release>-desktop-base-<version>.raw`) and the serial console log of the base image build
(`<release>-desktop-base.log`).

### Settings in `config.json`

| Key | Default | Meaning |
| --- | --- | --- |
| `cpus`, `memoryMiB` | | Size of the virtual machine |
| `diskGiB`, `release` | | Applied only when the disk is created. `release` is the Ubuntu code name (`noble`, `resolute`) |
| `diskPath`, `seedPath` | unset | Existing disk and seed. With both set, nothing is downloaded or provisioned |
| `sharing` | `folders` | `none`, `folders` (the folders of `sharedFolders`) or `userFolders` (the Mac user folders, followed by the folders of `sharedFolders`) |
| `sharedFolders` | `[]` | Folders of the Mac shared with the guest. With `folders` and an empty list: `share/` of the virtual machine |
| `readOnlyFolders` | `[]` | The folders of `sharedFolders` that the guest cannot change |
| `userFoldersReadOnly` | `true` | With `userFolders`: read-only access to the Mac user folders |
| `portForwards` | `[]` | Port forwarding rules |
| `macAddress` | generated | Kept stable so that the guest keeps its DHCP lease |
| `retina` | `true` | `true`: one guest pixel per screen pixel, GNOME scaled to 200%. `false`: one guest pixel per point, stretched by the host |
| `microphone` | `true` | Audio input stream. The macOS permission is requested when the virtual machine starts |
| `gpuAcceleration` | `false`; on for machines created in the manager on macOS 27 | The virtio-gpu device of Topwork with virgl as the main display. Chosen at creation |
| `vulkan` | `false` | Vulkan through Venus. Requires `gpuAcceleration` and Ubuntu 26.04. Chosen at creation |
| `usbPassthrough` | `false` | Experimental USB controller and USB menu |
| `programsIdleMinutes` | `0` | Idle shutdown of a machine started for its programs; 0 disables it |
| `appsInApplications` | `false` | Launchers of all apps in `~/Applications/Topwork` |
| `appsInOpenWith` | `false` | Apps offered under Open With in the Finder, also while the machine is stopped |
| `customGPU` | `false` | Developer switch: the device in 2D mode, shown in a second window |
| `customGPUOnly` | `false` | Developer switch, with `customGPU`: the device in the main window |
| `customGPU3D` | `false` | Developer switch, with `customGPU`: virgl |
| `customGPUVulkan` | `false` | Developer switch: Vulkan features for a machine created without `vulkan`. The guest kernel is then the responsibility of the developer |

`gpuAcceleration` implies the three `customGPU*` switches. The guest side of `retina` is
fixed at creation; a later change also requires `1` or `2` in `/etc/topwork/scale` in the
guest.

## 3. Image preparation and creation of a virtual machine

A virtual machine is created in three steps: the Ubuntu cloud image is downloaded and
converted, a desktop base image is built once per Ubuntu release, and each new disk is a
copy of the base image with its own cloud-init seed.

### Cloud image conversion

- `QCOW2.swift` is used to convert the cloud image to raw, so that `qemu-img` is not
  required. The output for the 24.04 image is byte-identical (SHA-256) to
  `qemu-img convert -O raw`. The 26.04 image is accepted.
- `--convert-qcow2 <image> <raw>` runs the converter alone.
- `VZDiskImageStorageDeviceAttachment` also opens ASIF images (Apple sparse image, magic
  `shdw`) directly on macOS 27.

### Desktop base image

- `ImagePreparer.desktopBaseImage` converts the cloud image to a 12 GiB raw disk and boots
  it with `BaseImageBuilder`: a virtual machine with disk, seed, network and a serial
  console, without a display.
- The seed `guest/template-user-data.yaml` installs the packages and program support,
  creates no user, empties `/etc/machine-id`, writes `TOPWORK-BASE-OK` to the serial
  console and powers off. The disk is kept only when that line is found.
- The desktop is installed from `runcmd`, after program support is built. With the reverse
  order the build failed on Ubuntu 24.04: after the desktop install, host names were no
  longer resolved in the same boot ("Temporary failure resolving 'ports.ubuntu.com'").
- The result of the program support build is written to the serial console
  (`TOPWORK-PROGRAMS-OK`, or `TOPWORK-PROGRAMS-FAILED` with the last 20 lines of the log).
  A failure fails the base image build, so that a base image without program support is
  never kept.
- The version number in the file name is `ImagePreparer.baseVersion` and is raised when
  the content of the base image changes. Version 2 added program support. Version 3 adds the keyring stand-in for programs, removes the crash-dump
  reservation (`kdump-tools`) and adds compressed swap (`systemd-zram-generator`, half of
  the memory, zstd). Verified on 2026-12-09: both base images were built with version 3 and
  the regression suite passed on them.
  Version 4 contains the sound rules and the authentication agent, and on 24.04 the
  compressed swap, which version 3 lacked there. Version 5, the current value, contains the
  view of the shared folders (`install-host.sh`) and the mark of the boot display
  (`install-display.sh`).
- After a base image is built, base images of the same release with a lower version number
  are deleted from the cache. Disks created from them are independent copies.
- A second virtual machine created while the base image is being built waits for the
  build.
- The New sheet offers "Build a new base image first" when the base image is 30 days old
  or older (`ImagePreparer.baseImageRefreshDays`); `--create … --new-base` does the same
  (not tested). Deleting the file from the cache also causes a rebuild.

### Disk and seed of a virtual machine

- The disk is a `clonefile` copy of the base image (APFS: created at once, blocks shared
  until changed), grown to the requested size. The minimum disk size is the size of the
  base image; the New sheet starts at 20 GB.
- The seed carries a new instance ID, so cloud-init treats the copy as a new machine and
  applies user, password, keys, host name, files and one reboot. A new virtual machine
  restarts once at the end of its first boot, about 40 s after its start.
- `guest/user-data.yaml` adds the user `ubuntu` to the group `render` and enables
  lingering, so that the program runner is started at boot without a login.
- The Vulkan option installs its kernel during the first boot of the virtual machine.

### Guest password

- The password is typed in the New sheet or given to `--create` with `--password-stdin`.
- Its SHA-512 crypt hash is computed by `PasswordHash.swift`, because `crypt()` of macOS
  lacks `$6$`. The hash is written to `guest-password-hash` and to `seed.iso` with
  `type: hash`. The password itself is never written.
- Verified on Ubuntu 26.04: the hash equals `openssl passwd -6` with the same salt,
  `/etc/shadow` holds it, `su` accepts the password and refuses a wrong one, and the seed
  contains no clear text.
- A virtual machine whose password was generated by Topwork keeps it in clear text in
  `guest-password` and in the seed.

### Measurements

| Measure | Value |
| --- | --- |
| Base image build, 26.04, version 1 (desktop only) | 831 s, 7.3 GB on disk |
| Base image build, 24.04, version 1 | 500 s |
| Base image build with program support, 26.04 (`base26`) | 381 s, 7.4 GB on disk |
| Base image build with program support, final build order, both releases built at the same time | 379 s (26.04), 382 s (24.04) |
| First clone of a 26.04 base image | Login screen about 35 s after start |
| Second clone, 26.04 | Guest agent connected after the reboot 25 s after `--create` |
| Clone of a 24.04 base image | Login screen about 2 min after start |
| `base26b` (26.04) | Calculator displayed 30 s after the base image was ready |
| `base24` (24.04) | List of 24 programs answered 2 min 24 s after the base image was ready |
| `base26` (26.04), first build order | List of 22 programs answered 27 s after the base image was ready; Text Editor displayed 1 s after the request |
| Boot to `graphical.target` | 3.0 to 3.2 s (`systemd-analyze`) |

Verified on clones: host name, user and groups, chosen password, SSH key, root file system
grown to 38 GB, guest agent, distinct machine IDs. On `base24`, `base26` and `base26b` after
the restart of the first boot: service active from `/etc/systemd/user`, Calculator
displayed, lingering enabled, user in `render`.

Base image builds of version 3 have no recorded measurement.

## 4. Guest setup

The guest is configured by cloud-init from `guest/user-data.yaml` (per virtual machine) and
`guest/template-user-data.yaml` (base image). The items below are the parts of that setup
whose reason is not evident from the files.

- **Kernel flavour.** The cloud image ships the `virtual` kernel flavour.
  `linux-image-generic` is installed so that `linux-modules-extra` (sound and other
  drivers) is present. Whether the display works without it is untested.
- **Boot delay.** The desktop moves the network to NetworkManager; systemd-networkd then
  manages no link, and `systemd-networkd-wait-online.service` waits for its 120 s timeout
  at every boot. The unit is disabled. Boot time fell from 2 min 3 s to 3.1 s.
- **Two DHCP leases.** On first boot systemd-networkd identifies itself with a DUID; after
  the desktop install a second lease appears, keyed by the MAC address, with a different
  IP. `scripts/guest-ip.sh` matches `/var/db/dhcpd_leases` by MAC or host name and takes
  the newest lease.
- **Automatic updates during the first boot.** `apt-daily.service` and
  `apt-daily-upgrade.service` are masked in `/run` by `bootcmd`, once per machine, until
  the restart at the end of the first boot. On 2026-12-15 an update of `libc6` was
  installed 15 seconds into the first boot; `needrestart` restarted the services,
  `cloud-init-main.service` included (its exclusion list names only the older units of
  cloud-init), and the guest agent was never enabled.
- **virtiofs mount.** The `mounts` module of cloud-init expects a block device name and
  drops other entries, so the `hostshare` line is appended to `/etc/fstab` from `runcmd`.
- **Kernel parameter.** For a virtual machine with `gpuAcceleration`, `video=Virtual-1:d`
  is added to the kernel command line so that the guest ignores the framework display
  (section 6).
- **`gnome-initial-setup`** is removed; its configuration files remain (`rc` state).
- **Session type.** The default session is Wayland with Xwayland running.
- **Network.** `VZNATNetworkDeviceAttachment` is used; guests receive 192.168.64.x
  addresses.
- **Packages.** `neofetch` is absent from the 26.04 archive; `fastfetch` is available.
- **Loaded drivers**, verified over SSH: `virtio_gpu`, `virtio_snd`, `virtiofs` and
  `vmw_vsock_virtio_transport`. SSH from the Mac requires the Local Network permission of
  macOS for the process that connects.

### Differences between Ubuntu 24.04 and 26.04

| Subject | Ubuntu 24.04 | Ubuntu 26.04 |
| --- | --- | --- |
| Scale helper start | Autostart entry (`/etc/xdg/autostart`, `/usr/share/gdm/greeter/autostart`); the login screen never reaches `graphical-session.target` | systemd user unit wanted by `graphical-session.target`; GNOME 50 runs the login screen (user `gdm-greeter`) and the session under systemd only and no longer starts the autostart entry on the login screen |
| Audio rule format | Lua (`51-topwork-audio.lua`) | `wireplumber.conf.d` (`51-topwork-audio.conf`); WirePlumber 0.5 dropped Lua configuration |
| Shutdown inhibitor | `systemctl poweroff` as root is not blocked | `systemctl poweroff` as root is blocked |
| Vulkan | Unavailable: no kernel 7.2 or later | Available with kernel 7.3 from `resolute-proposed` |
| GTK programs and the desktop portal | The first window waits for the portal | Only the portal is delayed |

Both the autostart entry and the systemd unit of the scale helper are installed on every
guest. The helper claims a bus name so that only one copy runs per session. Whether 26.04
also starts the autostart entry after login is untested.

## 5. Display through the Virtualization framework

The framework display (`VZVirtioGraphicsDeviceConfiguration` with `VZVirtualMachineView`)
is the display of a virtual machine without GPU acceleration and the input channel of
every virtual machine. This section covers its scaling and resize behaviour.

- **Resize.** With `automaticallyReconfiguresDisplay` the guest mode follows the window in
  backing pixels: 2560x1600 for a 1280x800 window, 2000x1248 for 1002x652, 2936x1846 in
  full screen. GNOME adapts its layout without black bars. Mouse clicks land at the
  expected position at every size tried.
- **Retina scaling requires a guest helper.** The framework device has no EDID
  (`features: -virgl -edid` in the kernel log), so the guest sees no physical size and
  Mutter selects 100%. A scale set by hand is lost at the next resize, because each resize
  is a hotplug with a new preferred mode. `pixelsPerInch` exists only on
  `VZMacGraphicsDisplayConfiguration`, for macOS guests.
- **Scale helper.** `guest/topwork-scale.py` listens for the `MonitorsChanged` signal of
  Mutter and applies the scale from `/etc/topwork/scale` through
  `org.gnome.Mutter.DisplayConfig.ApplyMonitorsConfig`. It runs in user sessions and in the
  GDM greeter. The scale file is written by cloud-init from the `retina` setting. The guest
  channel is the intended route for a live change; it is unimplemented.
- **`retina: false`.** Automatic reconfiguration is turned off and
  `VZGraphicsDisplay.reconfigure(sizeInPixels:)` is called with the view size in points.
  This mode works with any guest, renders a quarter of the pixels and looks softer.
- **System keys.** Cmd alone, Cmd+Tab, Cmd+Space, Cmd+Q, Cmd+H and Ctrl+Shift+Up reach the
  guest and cause no action in macOS (pressed by Carlos while the guest keyboard device was
  read). Cmd is the Super key in the guest, so copy and paste in the desktop are Ctrl+C and
  Ctrl+V.
- **Window.** Window tabbing is disallowed.
- **Idle cost.** With a desktop session open at 1720x1088 and 200%, the VM XPC service
  used 0.2 to 0.7% of a processor. The desktop with software rendering at Retina
  resolution was judged smooth in normal use by Carlos.

Unverified: moving the window between a Retina and a plain display; unplugging a display;
video playback without GPU acceleration.

## 6. The virtio-gpu device of Topwork

`CustomGPU.swift` implements a virtio-gpu device with the API of macOS 27 for Virtio
devices implemented by the host application (`VZCustomVirtioDeviceConfiguration`). The
public headers of the framework offer no 3D acceleration for Linux guests, so this API is
the only route to it on the Virtualization framework. The device has a 2D mode, an OpenGL
mode (section 7) and Vulkan features (section 8). This section covers the device itself:
binding, input, frame presentation, resize and fault handling.

### Binding and input

- The stock Linux `virtio_gpu` driver binds to the device, and the EFI firmware drives it
  during boot. No extra entitlement is required.
- Beside the framework device it appears as a second card (`card1`), and GDM treats it as
  a second monitor.
- Input requires the framework display. Without a `VZVirtioGraphicsDeviceConfiguration` in
  the machine, `VZVirtualMachineView` forwards nothing: 0 bytes on the guest keyboard and
  pointer devices, against 288 and 3048 bytes with it.
- The API has no callback for guest writes to the device configuration, so a device that
  depends on them, such as virtio-input, cannot be built with it.
- Arrangement in use: the framework display stays attached as the input channel, the frame
  view of Topwork is placed above `VZVirtualMachineView` and passes mouse events through,
  and the guest ignores the framework display through `video=Virtual-1:d`.
- The frame view stays hidden until the Linux virgl driver draws, because the firmware and
  the text console are shown on the framework display.
- The device configuration space must keep its size:
  `updateDeviceSpecificConfiguration` throws when a later update is shorter than the one
  the device was created with.

### Boot display mark and the login screen

- GDM 50 (Ubuntu 26.04) waits up to 10 seconds for a "primary GPU" before it starts the
  login screen (`udev_is_settled` in `gdm-local-display-factory.c`): a DRM card with a
  platform parent, or a PCI parent whose `boot_vga` is 1. The journal then shows "It
  appears that your system does not have a primary GPU! Proceeding with any GPU". This
  was the black display of 10 to 14 seconds after the start and after Switch to Full-desktop Mode.
- Linux gives `boot_vga` to a VGA device whose memory access is enabled when the device
  is found (`vga_is_boot_device`). The firmware of the framework leaves devices disabled,
  so no device has the mark.
- The GPU device of Topwork has the PCI class VGA compatible (`pciSubclassID` 0), so that
  the attribute exists. `topwork-boot-display.service` (`install-display.sh`), ordered
  before the display manager, mounts a file with the value 1 over the attribute.
- Measured on 26.04: GNOME Shell of the login screen starts in the second in which GDM
  starts (before: 11 s later) and logs "Boot VGA GPU /dev/dri/card1 selected as primary".
  The login screen is drawn 6 s after the start of the virtual machine.
- **Starting notice.** `VMWindow.awaitDesktop` shows "Starting the Ubuntu desktop…" with a
  progress indicator while the frame of the device is absent or mostly black (fewer than
  half of 144 sampled points lit; console text and the boot logo stay below that), at the
  start and at Switch to Full-desktop Mode. It ends with the first frame with content or after 3 minutes.

### Resize

After a window resize the display-changed event is raised on the device and Mutter selects
the new mode. Verified: 2560x1600 to 2000x1400 with the scale kept at 2, on both releases.

### Frame presentation

- With acceleration, the scanout is copied on the GPU with `glBlitFramebuffer`
  (`vg_copy_resource_to_surface`, `CustomGPU.copyScanoutToSurface`) into an `IOSurface`
  bound as a rectangle texture (`CGLTexImageIOSurface2D`), and the layer of the window
  shows that surface. Three surfaces are used in turn, so that the surface on screen is
  never drawn into. The surfaces are tagged sRGB.
- The guest pointer is a separate layer above the frame (`GuestDisplayLayers`), placed from
  the cursor commands. A pointer movement costs no frame.
- **Pointer position after a resize.** The framework's view maps the pointer onto the
  framework display, fitted into the view with the proportions that display started with
  (`VMConfig.initialDisplaySize`, 16:10); the size the framework reports follows the view,
  the mapping does not, because the guest ignores that display. After a resize to other
  proportions Ubuntu's pointer was drawn away from the Mac's (at 1000x700, a request for
  25% of the height arrived at 21%). `VMWindow.installPointerCorrection` replaces pointer
  events by events at the matching place inside the fitted rectangle. Verified with the
  request `pointer <x> <y>` at 1280x800, 1000x700 and 1440x817: the guest pointer is within
  1% of the requested place (the rest is the hot spot). Unverified: with the real mouse,
  including drags.
- **Dock icon.** The VM helper shows the icon of Topwork with a display mark while the
  desktop is shown. A click on it brings the desktop window forward, also when Linux
  program windows are open.
- The 2D mode delivers frames as pixels and is unchanged by this path.
- Measured on the GNOME desktop of `check2604` at 2560x1600, glmark2 `shading` in a window
  at 60 frames/s: the VM helper used 36% of a processor, against 71% with the former
  read-back path (`glReadPixels` and a `CGImage` per frame).
- Verified from frame dumps: orientation, colours, and the position of a pointer moved
  with a virtual mouse (uinput). Unverified on a real screen: tearing, because the copy is
  not awaited before Core Animation shows the surface.
- `TOPWORK_READBACK=1` restores the read-back path for the desktop.
- Guest frame pacing is absent for the desktop: under load the guest presents several
  hundred frames per second.

### Renderer faults

- **Hang.** `CustomGPU` records when the device queue hands commands to the render thread.
  A timer on a global queue reports a stall after 20 s (`CustomGPU.stallLimit`). The VM
  process then writes the file `fault` in the instance directory, requests a shutdown of
  Ubuntu through the agent and opens the manager. If the main queue does not respond
  within 15 s, the process ends with status 70.
- **Crash.** A process of a virtual machine that ends without removing `vm.pid` is
  detected by the manager (`InstanceStore.takeStalePID`).
- In both cases the manager shows a message with the path of `vm.log`. After a crash
  Ubuntu was not shut down; a clean stop is not possible from a crashed process.
- Verified on 2026-12-09 on `kr26` (26.04). Hang: with `TOPWORK_TEST_STALL_AFTER=45` the
  render thread was held; the stall was reported after 20 s, Ubuntu shut down 7 s later,
  the manager was opened and took the `fault` file. Crash: the VM process was ended with
  `kill -9` while the manager ran; the manager logged "ended unexpectedly" within 6 s and
  removed `vm.pid`; the virtual machine started again afterwards. The messages were read
  from the log, not viewed on screen.

### Security

Guest command streams for OpenGL and Vulkan are executed by virglrenderer inside the VM
helper process. This arrangement is no security boundary. A guest program can also end its
virtual machine through a fault in Apple's OpenGL (section 7).

### Missing

EDID, and save and restore of the device state.

## 7. OpenGL in the guest (virgl)

With acceleration the device offers the virgl feature. Mesa in the guest sends OpenGL
command streams, and [virglrenderer](https://gitlab.freedesktop.org/virgl/virglrenderer)
replays them on the GPU of the Mac. This section covers the host arrangement, the patches
that Apple's OpenGL requires, the OpenGL level offered, test results and known faults.

### Host arrangement

- virglrenderer is built from its main branch (commit 7b0f9d6) with Venus by
  `scripts/build-virglrenderer.sh`, with the patches in `patches/`, and is linked
  statically. It is built for macOS 14, the minimum version of the app; a function newer
  than that stops its build. `make build` ends with `scripts/check-minimum-macos.sh`, which
  fails when any binary of the app needs a C function newer than macOS 14 at launch.
  `Sources/CVirgl` is a C layer around it; the command handling follows
  `virtio-gpu-virgl.c` of QEMU.
- virglrenderer runs on Apple's OpenGL 4.1 core profile, which is a layer over Metal. CGL
  contexts are supplied through its callbacks. ANGLE and host Mesa are unused.
- OpenGL contexts belong to a thread and the framework calls the device on a dispatch
  queue, so all work is passed to one fixed render thread.
- Fenced commands are answered when the GPU has caught up. Fences are checked after every
  batch of commands and by a strict 2 ms timer without leeway, and a latency-critical
  activity is held so that App Nap does not delay the process. With the timer alone, frame
  rates fell to 20 to 130 FPS while the screen of the Mac was locked.
- `virgl_renderer_fill_caps` queries Apple's OpenGL for values it does not know and leaves
  `GL_INVALID_ENUM` pending in the current context. virglrenderer checks `glGetError`
  after every guest command and refuses a context permanently after an error ("failed to
  dispatch END_TRANSFERS: 22"). With `VIRTIO_GPU_F_CONTEXT_INIT` the guest fetches the
  capset inside the context of gnome-shell, which left the desktop black. `vg_fill_caps`
  clears the errors.

### Patches to virglrenderer

`patches/virglrenderer-0001-apple-opengl.patch` corrects the following faults in the way
virglrenderer drives Apple's OpenGL.

| Fault | Correction |
| --- | --- |
| Shaders that set the `gl_FragCoord` origin failed: `GL_ARB_fragment_coord_conventions` was required, and Apple's OpenGL does not list it although GLSL 1.50 has the feature | The requirement is dropped when the extension is missing |
| Host shaders for ES 3.0 guests were written as `#version 140` with `#extension … : require` lines; Apple's compiler rejects an `#extension` line for anything it does not list, and it lists nothing that is part of its core version | The host's own GLSL version is written and unlisted extensions are left out. This made GTK 4 windows draw |
| Integer vertex attributes arrived as garbage: an integer input was declared only for the vendor "ARM", and integer masks were recorded only with vertex attribute binding (OpenGL 4.3). Firefox WebRender passes data addresses as integer attributes, so pages were empty | Integer masks are recorded without attribute binding, and integer inputs are enabled for Apple |
| Ending a paused transform feedback with no program bound crashes inside Apple's OpenGL (`glEndTransformFeedback_Exec`, null read at 0x40); occurs when the guest destroys a stream output target | The call is skipped when no program is current |
| `EXT_framebuffer_multisample` was missing, which limited the desktop profile to OpenGL 2.1: multisample formats were tested with `glTexStorage2DMultisample` (OpenGL 4.3) whenever the host has texture storage | The test and the allocation fall back to `glTexImage2DMultisample` |
| Blit shaders used `#version 130`, which Apple's core profile lacks | Version 1.50 on such a host, without the `#extension` line for multisample textures |
| A buffer texture bound to texture unit 65 or above makes the next buffer upload or map crash (`gleDirtyBufferObjectCurrentBindPoints`, null read). Apple reports 80 units and virglrenderer binds setup textures on the last unit. Reproduced in 60 lines of plain OpenGL on the Mac; units 0 to 64 are sound | The host is treated as having 64 units |
| A buffer texture over more texels than `GL_MAX_TEXTURE_BUFFER_SIZE` (2^28) aborts (`failed assertion desc.width <= GLR_TEXTURE_BUFFER_MAX_WIDTH`); without `glTexBufferRange` (4.3) the whole buffer is attached | Such a buffer is left out and reads as zero |
| A geometry shader with no `EmitVertex` at all crashes in the draw call, also in plain OpenGL on the Mac | Such draws are skipped; they draw nothing |
| Every tessellation program was refused by the guest: the limits on tessellation outputs were queried only inside the block for atomic counters (OpenGL 4.2), so the guest was told zero | The limits are queried independently |

`patches/virglrenderer-0002-copy-fallback-bounds.patch` corrects
`vrend_resource_copy_fallback`, the texture copy used when the host lacks
`glCopyImageSubData` (absent in Apple's OpenGL 4.1) and a blit is unsuitable, as for
compressed textures. Its bounds check, in virglrenderer since 2023, adds the box and all
slices to the offset (`slice_offset + width * height + cube_slice * slice_size >
total_size`), which fails for every plain 2D texture, so the copy was dropped. The patch
checks what the uploads read: one slice per cube face or plain texture, `depth` slices for
3D and array textures. Symptom before the patch: black ground in a SuperTuxKart race and
`Offset out of bound: 0` in `vm.log`. Carlos confirmed the correction on screen.

Both patches are candidates for submission upstream; this is planned after the first
stable release.

### OpenGL level and test results

The guest reports renderer `virgl (Apple M5)`, OpenGL 4.1 in core and compatibility
profiles, and OpenGL ES 3.0.

| Test | Result |
| --- | --- |
| piglit, 9,196 tests of the `gpu` profile matching OpenGL 3.0 to 4.1, GLSL 1.30 to 4.10, uniform buffers, instancing, multisampling, geometry and tessellation shaders, buffer textures, sampler objects, primitive restart | 7,334 pass, 1,366 fail, 496 skipped; the VM process survives the run |
| piglit, the 141 ES 3 tests | 36 pass, 2 fail (`varying-struct-centroid`, `nv_read_depth`), the rest skipped |
| ES 3.0 probe program (framebuffer object on a surfaceless EGL display, one pixel read back per feature) | 23 probes pass |
| glmark2 on a 4.1 context, three scenes, on `check2404`, `check2604`, `vk2604` | 1403, 1295 to 1368, 1417 |
| glmark2 `build`, `texture`, `shading`, `terrain` on X11 | 1425 |
| Stellarium (requests 3.3 core, receives 4.1 core) | Sky and landscape drawn |
| SuperTuxKart (ES 3.0 build for arm64), advanced pipeline | 116 frames/s average in a race |
| Firefox with hardware WebRender and a WebGL 2 page; Ptyxis (GTK 4) | Drawn correctly on both releases |
| Idle desktop | VM helper and VM XPC service under 1% host CPU |

The piglit failures: about 1,000 in double-precision arithmetic (GLSL 4.00 and 4.10); 145
in GLSL 1.30 (clip distances, where a generated shader uses `clip_dist_temp` undeclared,
and interpolation of the old colour variables); 111 multisample tests; 47 tessellation
tests (wrong colours). The causes are unknown; some may be faults of Apple's OpenGL.

An early full run of `glmark2-es2-wayland` at 800x600 (virglrenderer 1.3.0, guest limited
to ES 3.0 and OpenGL 2.1; not re-verified) compared virgl with llvmpipe on 4 cores:

| Scene | virgl | llvmpipe |
| --- | --- | --- |
| build | 1234 FPS | 1052 FPS |
| texture (linear) | 1261 FPS | 1585 FPS |
| shading (phong) | 1225 FPS | 441 FPS |
| bump (high-poly) | 1187 FPS | 258 FPS |
| desktop (blur) | 859 FPS | 147 FPS |
| jellyfish | 1214 FPS | 264 FPS |
| terrain | 271 FPS | 15 FPS |
| refract | 952 FPS | 44 FPS |
| Score | 1132 | 662 |

In that run the memory of the VM helper rose from 155 MB at start to about 550 MB after
two full benchmark runs and then held (not re-verified).

### Limits and known faults

- **OpenGL 4.2 and later are unavailable.** Apple's OpenGL ends at 4.1. Compute shaders
  and shader storage buffers are absent; Blender (requires 4.3) does not run.
- **Double-precision shader arithmetic gives wrong results** in many cases.
- **A guest program can end its virtual machine.** Three of the faults above were crashes
  or aborts inside Apple's OpenGL on valid requests, and more are to be expected. The whole
  `gpu` profile of piglit once hung the GPU ("Caused GPU Hang Error"), on which Apple's
  OpenGL calls `abort()`; the test responsible is unknown. Only rendering in a separate
  process would contain such faults.
- Xwayland logs `vrend_clear_surface: Illegal surface 0` at session start on 24.04, and the
  guest kernel logs a few failed commands (`response 0x1200`). No visible effect was seen.
- Zink (OpenGL on Vulkan) does not raise the OpenGL level; see section 8.

### Debugging aids

- `TOPWORK_GL_PROBE=1`: logs which device command leaves a GL error.
- `TOPWORK_GL_LEGACY=1`: holds the guest at OpenGL 2.1 and ES 2.0, to separate an ES 3.0
  problem from other problems.
- `VIRGL_DUMP_SHADERS=1`: writes every host shader to `vm.log`. The debug flags of
  virglrenderer are compiled out of release builds, and its own log file is buffered and
  loses its end when the process dies.
- piglit in the guest with verbose output streamed to the Mac over SSH: the last line
  names the test when the VM process dies.

## 8. Vulkan in the guest (Venus)

The Vulkan option gives the guest Vulkan 1.4 through the Venus driver of Mesa,
virglrenderer and MoltenVK. It is experimental. This section covers the components, the
16 KB page alignment that determines the kernel requirement, the verification status and
the evaluation of Zink.

### Components

- **Host Vulkan driver.** MoltenVK 1.4.2 from Homebrew (Vulkan 1.4 on Metal) is copied
  into the app bundle, where virglrenderer loads it by name. virglrenderer opens
  `libvulkan.dylib` before `libMoltenVK.dylib`.
- **virglrenderer.** The main branch is required: only main runs Venus on macOS, with the
  render server as a thread in the process (`-Drender-server-mode=thread`) and memory
  shared by pointer instead of Linux file descriptors.
- **Device.** With `vulkan` or `customGPUVulkan`, the device offers
  `VIRTIO_GPU_F_RESOURCE_BLOB`, `VIRTIO_GPU_F_CONTEXT_INIT`,
  `VIRTIO_GPU_F_BLOB_ALIGNMENT` (bit 5, with `blob_alignment` = 16384 at offset 16 of the
  device configuration), an 8 GB host-visible shared memory region (ID 1) and the VENUS
  capset (4). Commands: `RESOURCE_CREATE_BLOB`, `RESOURCE_MAP_BLOB`,
  `RESOURCE_UNMAP_BLOB`, `SET_SCANOUT_BLOB`, context creation with a capset, and fences on
  per-context timelines. The Vulkan backend is started only for such machines.
- **Framework API.** `VZVirtioSharedMemoryRegionConfiguration` advertises the region (the
  guest kernel logs `Host memory window: 0x400000000 +0x200000000`).
  `VZVirtioSharedMemoryRegion.mapMemory` maps a host pointer into it; it must be called on
  the device queue (it asserts otherwise), and pointer, offset and size must be multiples
  of 16 KB.

### Page alignment and the kernel requirement

The guest kernel assigns offsets in the region in 4 KB steps, and the framework refuses a
mapping whose offset is not a multiple of 16384. `VIRTIO_GPU_F_BLOB_ALIGNMENT` is the
upstream solution: the device states an alignment, the kernel passes it on, and Mesa rounds
blob sizes up to it. Linux has the feature from 7.2 (absent in 7.1, present in 7.2 and 7.3
in the kernel source). Mesa 26.2.4 of Ubuntu 26.04 has the code (`gpu->blob_alignment` in
`vn_renderer_virtgpu.c`); the 7.0 kernel of Ubuntu 26.04 does not report the value.

- With `vulkan`, cloud-init adds `resolute-proposed`, pinned at priority 100, and installs
  `linux-image-generic-hwe-26.04-edge` from it (7.3.0-10 at the time of writing) and
  `vulkan-tools`. The kernel logs `+blob_alignment`, and the unmodified Mesa places every
  blob on a 16 KB boundary.
- The option is offered in the New sheet for Ubuntu 26.04 with GPU acceleration and is
  fixed at creation (`Settings.vulkanReleases`).
- With `customGPUVulkan` on a guest with an older kernel, the desktop works and Vulkan
  programs fail when a mapping is refused.
- A 64 KB-page guest kernel is untested.

### Verification

Verified on a new virtual machine (`--create vk2604 --release=resolute --vulkan`), over
SSH and from frame dumps:

- Install in about 11 minutes (before the base image existed); kernel 7.3.0-10 with
  `+blob_alignment`; no package upgradable from `-proposed`.
- `vulkaninfo`: `deviceName = Virtio-GPU Venus (Apple M5)`, `apiVersion = 1.4.343`,
  `driverName = venus`, `driverInfo = Mesa 26.2.4`.
- `vkcube` on the GNOME desktop at 60 frames/s, 0 device errors, every mapping aligned.
- virgl OpenGL, shared folder, virtio sound sink and source work on the same machine.
- Over SSH the Vulkan device is visible only while a desktop session is logged in, because
  device permissions come with the seat.

Open:

1. Only `vkcube` and `vulkaninfo` were run. Conformance tests, real applications,
   benchmarks and long runs are outstanding, and the output was never viewed on a screen.
2. The kernel comes from `-proposed` and is therefore a kernel in testing; the metapackage
   follows whatever is published there. When a 7.2 or later kernel reaches
   `resolute-updates`, the extra pocket is to be removed.
3. virglrenderer is an unreleased commit, and MoltenVK is taken from Homebrew as built
   there.

### Zink and KosmicKrisp

Zink (OpenGL on Vulkan) was evaluated as a route to OpenGL above 4.1 and was rejected.

- On MoltenVK, Zink does not start: it requires `nullDescriptor`, which MoltenVK lacks.
- KosmicKrisp (the Vulkan driver of Mesa on Metal, from Homebrew `mesa` 26.3.1) runs
  `vkcube` as MoltenVK does, and Zink starts on X11
  (`MESA_LOADER_DRIVER_OVERRIDE=zink glxinfo`). Zink then offers OpenGL 2.1 without a core
  profile, because the Vulkan device lacks `geometryShader`,
  `VK_EXT_transform_feedback` and `fillModeNonSolid`; these are gaps of Metal.
- Zink on Wayland EGL fails to create its screen and falls back to llvmpipe (the device
  has no dma-buf or DRM-modifier extensions; cause unconfirmed).
- glmark2 on X11 (`build`, `texture`, `shading`, `terrain`): Zink 730, virgl 1425.

MoltenVK remains the host driver, and OpenGL remains on virgl. Nothing of the KosmicKrisp
test is part of the build.

## 9. Guest channel and guest agents

Communication between the VM helper and the guest uses vsock. Four ports are in use, each
served by a different guest component. This section lists them and describes the guest
channel on port 5000; the other ports are described with their features.

| Port | Listener | Guest component | Purpose |
| --- | --- | --- | --- |
| 5000 | Host (`GuestChannel`, `VZVirtioSocketListener`) | `guest/topwork-agent.py`, systemd service, unprivileged; `guest/topwork-halting.py` | Guest channel: ping, clock, power-off, login screen |
| 5001 | Guest | `topwork-agent.py` | Port forwarding (section 11) |
| 5002 | Guest | `guest/topwork-session-agent.py`, systemd user unit of the graphical session | Files dropped on the desktop window (section 11) |
| 5003 | Guest | `guest/programs/programs-runner.py`, systemd user unit `topwork-apps.service` | Linux programs (section 12) |

### Guest channel on port 5000

- The host listens and the guest connects. The agent can then start, stop and restart
  without polling by the host, and the host needs no guest address. The agent retries
  every 2 s.
- The listener is set up after `start` succeeds, on the main queue, which is the queue of
  the machine. `VZVirtioSocketDevice` exists only on the running machine
  (`vm.socketDevices`).
- The protocol is one line of text per message:

  | Message from the host | Effect in the guest |
  | --- | --- |
  | `ping` | Answered with `pong`. Sent on each connection and by "Virtual Machine > Ping Guest Agent" |
  | `time <seconds>` | The clock is set when it differs by more than 0.5 s. Answer: `time ok <difference>` |
  | `poweroff` | Normal power-off |
  | `poweroff now` | `systemctl poweroff --check-inhibitors=no` |
  | `desktop on`, `desktop off` | The login screen is started or stopped (from the source; section 13) |

  The guest sends `halting` as the last step of a power-off (section 10).
- The agent runs with `DynamicUser=yes`, limited to the vsock and Unix socket families. Its
  only added privilege is `CAP_SYS_TIME`. For privileged actions it creates a file in
  `/run/topwork-agent`; a path unit (`topwork-poweroff.path`, `topwork-desktop.path`)
  starts a root service that removes the file and calls `systemctl`.
- The channel is unauthenticated: any process in the guest can connect. The host must
  treat everything received as untrusted.
- Measured: round trips of 0.4, 7.5 and 0.4 ms; the agent connected 3 s after the start of
  the machine, before the login screen; after a restart of the agent the disconnect and
  the new connection were logged within the same second. The connection survives a pause
  and resume.
- `guest/install-agent.sh` installs the current agents in an existing guest. Virtual
  machines created with 0.1.0 keep their agent until this script is run; the application
  offers no update for the agents.

## 10. Sleep, clock, shutdown and quitting

This section covers the behaviour of a running virtual machine when the Mac sleeps, when
the guest is shut down from the application, and when the application or the Mac session
ends. The four subjects share the guest channel and the pause mechanism.

### Sleep of the Mac

- `VMWindow` pauses the machine on `NSWorkspace.willSleepNotification` and resumes it on
  `didWakeNotification`. A pause made by the user is left as it is.
- Reason: with the machine running through 14 hours of maintenance sleep and dark wakes,
  a guest froze a few minutes after wake with all four virtual CPUs spinning (400% CPU in
  the VM XPC service), no network and no answer on the guest channel. Pause and Resume did
  not recover it. The cause is unproven. Recovery was Force Stop and a restart; the file
  system and package state were intact.
- Verified by a real lid close of 12 s (2026-12-06): "Host is going to sleep: VM paused",
  "Host woke up: VM resumed", then `time ok +16.899`.
- Unverified: a sleep of a whole night, and the state of sound, network, shared folders
  and forwarded ports afterwards.

### Clock

The guest clock stops while the machine is paused. `time <seconds>` is sent on every
resume and when the agent connects. Measured with `kill -TSTP`: pauses of 25.0 s and
12.0 s were corrected at the moment of resume.

### Shutdown of the guest

`VMWindow.requestShutdown` proceeds in steps:

1. At once: `poweroff` to the guest agent, and the virtual power button (`requestStop`).
   Both are used because an agent of an early version does not know the command.
2. After 20 s: `poweroff now`. This remains a normal shutdown: services stop and disks are
   synced.
3. After 90 s: forced stop, which is a power cut for the guest.
4. At any time: when `halting` is received, the machine is stopped after
   `VMWindow.stopAfterHalting` (4 s) if it still runs.

- Reason for step 2: a program that holds a shutdown inhibitor blocks the power button
  (`systemd-inhibit --what=shutdown --mode=block` reproduces it). On 26.04 an inhibitor
  also blocks `systemctl poweroff` run as root.
- Reason for step 4: on fresh clones, about half a minute after the first boot, Ubuntu
  completed its shutdown ("Reached target poweroff.target") and the machine did not report
  the stop; the forced stop at 90 s then reported "Internal Virtualization error". The
  case was seen once or twice and was not reproduced in nine attempts on fresh 26.04
  clones stopped 5 to 18 s after the first boot (all stopped in 4 to 11 s).
  `guest/topwork-halting.py` is installed in `/usr/lib/systemd/system-shutdown`; systemd
  runs it as the last step of a power-off, after file systems are unmounted or read-only.
- The halting notice applies to virtual machines created with it in the seed and to
  earlier ones after `guest/install-agent.sh`.
- Measured with a user logged in: 4 s on 24.04 and 26.04; 24 s on 26.04 with an inhibitor.
  A request at about 5 s of uptime takes about 10 s, because the guest does not yet listen
  for the power button.
- Verified on a new 26.04 virtual machine: "the guest is powering off" is logged in the
  same second as the stop, 4 s after the request. The faulty case was not produced, so the
  stop after the notice is untested.
- If the faulty case recurs: `sample <pid>` of the VM process while it hangs, and
  `kill -USR1 <pid>` for a picture of the screen.

### Quitting and logout

- `applicationShouldTerminate` answers "later" and confirms when the guest has stopped. An
  answer of "cancel" would also cancel a logout or shutdown of the Mac.
- Timers must be in the common run loop modes to fire during that wait.
- `NSApp.terminate` must be called outside a block on the main dispatch queue: it waits
  inside itself, and nothing else on that queue runs.
- Unverified: a real logout or shutdown of the Mac with a virtual machine running.

## 11. Host integration: folders, clipboard, audio, ports, files, USB

This section covers the features that connect the Ubuntu desktop with the Mac. Shared
folders, clipboard and audio use devices of the Virtualization framework. Port forwarding
and file drop use vsock and the guest agents. USB pass-through uses the AccessoryAccess
framework of macOS 27.

### Shared folders

- The folders are exported through one virtiofs device with the tag `hostshare`, mounted
  read-write at `/mnt/host` from fstab. `~/Host` in the guest points to it.
- Create, append, rename and delete work from both sides. Files created in the guest
  belong to the host user on the Mac; everything is shown as `ubuntu` (uid 1000) in the
  guest.
- Measured with a 256 MB file: 2.1 GB/s write, 3.8 GB/s read (`dd`, one run, the read
  probably cached).
- `VMConfig.guestPath` translates a Mac path inside a shared folder to its guest path.
- **`Host` in the home folder.** With several shared folders, `/mnt/host` is a folder made
  up by the framework. Its answer to `statx` carries type, mode and inode only; GLib
  reports "Numerical result out of range", and Files shows a link to it as broken
  (finding 7 of the second test, with the Mac user folders). `topwork-host.service`
  (`install-host.sh`) builds `/run/topwork-host` at each start: a folder with one link per
  shared folder, or a link to `/mnt/host` when that is a single real folder (recognised
  by a modification time other than 0). `~/Host` points to `/run/topwork-host`. Verified
  on 26.04: `gio info` and `gio list` of `~/Host` succeed.
- **Sharing setting.** `sharing` selects the content of the device: `none`, `folders` or
  `userFolders`. `Instance.shares` is the single source for the device configuration and
  for `guestPath`.
  - `none`: the device is kept with an empty `VZMultipleDirectoryShare`, so that the
    mount from fstab succeeds; `/mnt/host` is an empty folder that refuses writes.
  - `folders`: one folder is mounted at `/mnt/host` itself; several folders appear under
    their names.
  - `userFolders`: Desktop, Documents, Downloads, Pictures, Music and Movies always
    appear under their names, followed by the folders of `sharedFolders`.
- **Read-only access** is `VZSharedDirectory(readOnly: true)` per folder. The mount in
  the guest stays `rw`. Verified on 26.04 beside a read-write folder: reading works;
  create, delete, rename and `mkdir` fail with "Operation not permitted" or "Permission
  denied", also for root.
- **Permission of macOS.** Desktop, Documents and Downloads are protected by macOS. With
  `userFolders` the VM process lists the six folders when the virtual machine starts, so
  that the requests of macOS appear at the start. On the development Mac all six folders
  were listed from Ubuntu; whether a request was displayed is unknown.
- **Home folder.** The home folder of the Mac user contains `~/.ssh`, access tokens,
  `~/Library` and the disks of the virtual machines, and a share cannot exclude
  subfolders. The manager shows a warning under a selected folder that is the home folder
  or contains it. `userFolders` is the preset intended for access to the files of the Mac
  user.

### Clipboard on the desktop

- The clipboard uses the SPICE agent port of the framework (`VZSpiceAgentPortAttachment`)
  and `spice-vdagent` in the guest.
- `spice-vdagent` is an X11 client. In the Wayland session it runs through Xwayland, which
  GNOME starts at login, and Mutter bridges the X11 and Wayland selections. Its log line
  "No SPICE display found for connector Virtual-1" has no effect; only its clipboard
  function is used.
- Verified in both directions by Carlos (Ctrl+C in the guest, Cmd+V on the Mac, and the
  reverse) and by script (`pbcopy`/`pbpaste` against `wl-paste` and `xclip`), with
  non-ASCII and multi-line text, and with GPU acceleration on 26.04.
- `wl-copy` over SSH is unreliable as a test tool: it owns the clipboard only when its
  helper window receives focus.

### Audio

- **Output.** The VirtIO sound card is the default PipeWire sink. Carlos heard the guest
  chime on the Mac.
- **Input** requires two things. The macOS microphone permission for the VM helper: without
  it, reads from the capture device time out and the kernel logs
  `virtio_snd: control message timeout`. A WirePlumber rule
  (`guest/51-topwork-audio.lua`, `guest/51-topwork-audio.conf`): the card has playback on
  `hw:0,0` and capture on `hw:0,1`, the standard profiles of PipeWire probe device 0 only,
  and only the "Pro Audio" profile exposes both.
- Verified on 24.04: `pw-record` from the default source returned non-silent data in four
  runs of 4 to 5 s. On 26.04 only the presence of the capture device was checked.
- Unverified: that recorded audio is intelligible; playback by ear after the switch to the
  "Pro Audio" profile.
- **Device groups and buffers** (`guest/programs/install-audio.sh`, delivered with
  program support, so that existing virtual machines receive it through the update).
  The "Pro Audio" profile places playback and capture in one group. The capture device
  then ran whenever sound was played and was the clock of the group (higher
  `priority.driver`). Effect: about 10 dropouts per second on playback
  (`snd_pcm_avail after recover: Broken pipe` in the journal, `ERR` in `pw-top`), heard as
  broken sound; video that follows the audio clock stuttered, and a YouTube video in
  Firefox ran at 4 to 13 frames/s. The rules give each device its own `node.group`, give
  playback the higher `priority.driver`, and set `api.alsa.period-size` 1024 and
  `api.alsa.headroom` 2048, the values PipeWire applies in virtual machines (Apple's
  hypervisor is not recognised as one: `systemd-detect-virt` reports `apple`).
- **Capture.** The input device has `api.alsa.headroom` 0. With 2048, as for playback,
  about 12% of the frames arrived (33,804 of 288,000 in 6 s with `pw-record`; one
  period every 186 ms), heard in Audacity as a recording that runs too fast. Without
  any rule half of the frames arrived. With headroom 0: 284,684 of 288,000, and a
  1000 Hz tone of the Mac is recorded at 1000 Hz through the ALSA device of PipeWire,
  the path Audacity uses. Reading `hw:0,1` directly was correct in all cases. Measured
  on 26.04 on 2026-12-09; 24.04 has the same value and is unmeasured.
- Measured on 2026-12-09 with a 12 s tone (`pw-play`), `ERR` after 10 s:

  | Release | Before (output / input) | After |
  | --- | --- | --- |
  | 26.04 | 101 / 227 | 0 / device suspended |
  | 24.04 | 8 / 241 | 0 / 0 |

  Playback and recording at the same time on 26.04: 0 errors on both. A YouTube video in
  Firefox then ran at a steady 30 frames/s. Unverified: by ear, and a long video (YouTube
  ended the scripted test with its own error page in a fresh profile).

### Port forwarding

- The VM helper listens on the port of the Mac (`PortForwarder.swift`). For each
  connection it connects to vsock port 5001 and sends `connect <port>`; the guest agent
  connects to that port on the loopback address of the guest, answers `ok` and copies in
  both directions.
- Reason for vsock: development servers listen on `localhost` only by default, and the NAT
  address of the guest does not reach those. The NAT address is the fallback when nothing
  listens on vsock 5001.
- The rules are the `portForwards` key of `config.json`. The VM helper watches the
  instance directory and applies changes while running. `port-forwards.json` reports a
  port that could not be opened, with the reason. A signal is unsuitable for this purpose:
  a VM process of an earlier version would be ended by it.
- `--forward <name> <ubuntu port> [mac port]` adds a rule from a terminal.
- Verified with `curl`: a server on `127.0.0.1:8001` in Ubuntu answers at
  `localhost:18101`; 200 MB arrives with the same SHA-256 at about 500 MB/s; 40
  simultaneous requests are answered; `[::1]` works; a rule with `anyAddress` answers on
  the LAN address of the Mac and a rule without it does not; removed ports close, new
  ports open and a changed guest port takes effect while running; a Mac port in use and
  port 80 are reported.
- Gaps: TCP only. A client that connects to a closed guest port sees the connection close
  after it opened, instead of a refusal. The Add and Remove buttons of the manager were
  never clicked by a person; they call the same model functions as `--forward`.

### Files dropped on the desktop window

- The desktop window is registered for file drags. `FileSender` connects to vsock port
  5002 and sends each file as `put <size> <path>` followed by the bytes, then `done`.
- The receiver is `topwork-session-agent`, a systemd user unit of the graphical session,
  because the system agent has no access to a home folder. It writes into the Downloads
  folder, appends a number to a name already taken, converts decomposed accents of the Mac
  to composed ones, refuses paths that leave the folder and sends a desktop notification.
- `--send <name> <file or folder>…` does the same from a terminal.
- Verified with `--send` on both releases: a name with spaces and `%`, a folder with a
  subfolder and accented names, a 400 MB file (about 1 s, same SHA-256), repeated items
  (" (2)"), a missing path (reported). Carlos confirmed a drop with the mouse on 26.04.
  Whether the notification appeared is unknown.
- A drop onto the program under the pointer is probably infeasible on the GNOME desktop:
  during a drag on the Mac the view receives no pointer events, and a helper cannot fake
  the pressed button that a drag into Wayland programs requires. Dragging from Ubuntu to
  the Mac is undesigned. Both belong to the programs mode, where the compositor sees every
  drag.

### USB pass-through

Status: experimental. First use with a device on 2026-12-09: a Kingston DataTraveler 3.0
was attached to a 26.04 virtual machine, listed by `lsusb` (0951:1666) and mounted by
Ubuntu as `sda1` (exFAT, 230.9 GB). Reading, writing, detaching and other device classes
are untested.

- **Assignment by macOS.** A device reaches Topwork only after the user assigns it. When
  a device is connected while an application listens, macOS starts "Virtual Machine
  Accessories" (`com.apple.accessoryaccess.uiagent`, in the AccessoryAccess framework),
  which adds an item to the menu bar. There the user chooses "Use with Topwork VM"; a
  disk is ejected from the Mac. Only then `usbAccessoryDidConnect` is called. Before the
  assignment the listener has 0 devices, which was the state in both manual tests
  (findings 21 and 3, 17).
- **Attach.** A device that macOS offers is attached to the virtual machine at once
  (`USBPassthrough.add`): the assignment is the user's request. The USB menu of the
  virtual machine detaches and attaches it. With no device the menu names the step in
  the menu bar.
- **Isochronous endpoints.** `VZUSBPassthroughDevice(configuration:)` fails with
  `VZErrorDomain` -6 and the debug description "A USB passthrough device with isochronous
  endpoints is not supported." Seen on 2026-12-09 with an 8BitDo Ultimate Wired Controller
  for Xbox (2dc8:2015, vendor class 255, one isochronous endpoint pair on interface 1).
  Webcams and USB audio devices have such endpoints too. The dialogue states the reason;
  the log has the error with its user info and both descriptors in hexadecimal.
- **Device assigned before the start.** It is attached when the virtual machine reaches
  the running state (`attachWhenRunning`). Scripted requests (`usb <name>`) show no
  dialogue.
- **Application in the Dock.** `AAUSBAccessoryManager.h` states that the manager is to be
  used only from an application that appears in the Dock. The listener is therefore
  registered at the start in Full-desktop mode, or at the switch to it
  (`USBPassthrough.restart`). Whether Apps-only mode receives devices is untested.
- **Setting.** `usbPassthrough` in `config.json`, default off. The USB controller and the
  USB menu exist only when it is on. The manager shows the toggle "USB pass-through
  (experimental)" when the helper app carries the provisioning profile and macOS is 27.
- **Entitlement.** `com.apple.developer.accessory-access.usb` is the capability "Claim USB
  Accessory" of an App ID in the developer portal. It is available without a request and is
  granted by a Developer ID provisioning profile. The profile in use is "Topwork VM
  Developer ID" for the App ID `cl.brv.topwork`; it also grants
  `com.apple.developer.networking.vmnet`, which is unused. The profile is kept outside the
  repository (`PROFILE` in the Makefile).
- **Bundle identifiers.** The profile is valid for one identifier, and the process that
  attaches devices is the VM helper. The helper is therefore `cl.brv.topwork`, the manager
  `cl.brv.topwork.manager`, and launchers `cl.brv.topwork.launcher.<vm>-<program>`.
- **Assignment of devices by macOS.** The AccessoryAccess framework presents its own
  interface (`Virtual Machine Accessories.app` inside the framework; its texts include
  "Use with …" and "… assigned to this Mac") and requires an application that appears in
  the Dock. In Carlos's test on 2026-12-09 a USB stick that the Mac had mounted was not
  offered: the listener, registered with empty criteria ("any accessory"), received 0
  devices. The listener is now registered when the virtual machine starts instead of at
  the first use of the menu. Unverified: that a device connected after the start is
  offered; whether a device already in use by the Mac can be assigned.
- **Build.** With a profile and a Developer ID, the profile is embedded in the helper
  (`Contents/embedded.provisionprofile`) and the helper is signed with
  `Resources/entitlements-usb.plist`. Without a profile the helper is signed with
  `Resources/entitlements.plist` and the USB menu is absent.
- **Implementation.** `USBPassthrough.swift`: an XHCI controller is added to the machine;
  devices are listed with `AAUSBAccessoryManager`, attached with `VZUSBPassthroughDevice`
  on `VZUSBController`, and shown in the USB menu of the VM process, ticked when attached.
  Scripted: the request `usb` lists the devices in `vm.log`, `usb <name>` attaches or
  detaches.
- **Verified.** The helper starts with the entitlement (an ad hoc signed build with it is
  killed at launch with signal 9). The listener is registered without error. The guest has
  the controller (`lspci`: two Apple USB controllers; `lsusb`: buses 3 and 4). No USB
  device was connected to the Mac, so no device has been attached yet.
- **Open.** The first attach; the consent dialogue of macOS; behaviour while the helper has
  no Dock icon (the framework documentation requires an ordinary application); devices in
  use by macOS, such as a mounted USB stick; unplugging. Planned test devices: a USB
  stick, a serial adapter and a webcam.
- **Notarization.** A disk image built with the embedded profile and the USB entitlement
  was accepted by Apple on 2026-12-08 (not published). With that build a program was
  opened through its launcher and the USB device list was read.

## 12. Linux programs as Mac windows

**Names in the interface.** Since 2026-12-09 the interface and the README name the two ways
to use a virtual machine "Full-desktop mode" (the desktop window; apps may be open as Mac
windows) and "Apps-only mode" (apps as Mac windows; no desktop window, earlier "Start
Without Desktop" and "Hide Desktop"), and call Linux programs "apps". The name "Without
Desktop" was read as a start without a graphical stack. The source code, the file names,
the command-line switches (`--programs`) and this document keep "programs".

Topwork offers two views of one virtual machine: the desktop in a window, and Linux
programs as individual Mac windows. This section describes the second view. It covers the
structure, the frame transport, the guest runner and its session environment, the
launcher apps, input, the integration features, the installation and update of program
support, measurements, verification status and gaps. Carlos decided on 2026-12-07 that
both views are parts of the one product.

### Structure

- A headless Wayland compositor runs in the guest, one instance per program: `wdcomp`
  from [Finestra](https://github.com/carlosbravoa/finestra) at the pinned commit 0cf0304,
  with `guest/programs/wdcomp-gpu.patch`. `wdcomp` implements the Wayland protocols and
  runs Xwayland for X11 programs.
- `guest/programs/programs-runner.py` (the runner) listens on vsock port 5003 as the user.
  For `run <scale> <command>` or `rungpu <scale> <command>` it starts `wdcomp` with that
  program as its only client and the vsock connection as the frame channel of `wdcomp`
  (fd 3). From then on the VM helper and `wdcomp` communicate directly.
- On the Mac, `AppWindows.swift` keeps one `NSWindow` per Linux window. Messages are those
  of `ipc.h` of Finestra plus the additions listed below.
- The guest has two virtio-gpu devices. `wdcomp` selects the first render node whose
  driver reports 3D (`VIRTGPU_PARAM_3D_FEATURES`). The program draws without a seat, so
  the user must be in the group `render`.
- The virtual machine must have GPU acceleration.
- Alternatives that were considered: forwarding the Wayland protocol (waypipe, or the
  cross-domain context of ChromeOS), which requires a complete compositor on the Mac;
  keeping GNOME and showing each of its windows, as WSLg does; X11 only (Xpra, XQuartz),
  which excludes Wayland programs and the GPU.

Messages between `wdcomp` and the VM helper that are referred to in this file:

| Message | Content |
| --- | --- |
| `F` | A damaged rectangle as zlib-compressed pixels (CPU path) |
| `M` | A GPU frame: window, virtio-gpu resource number, rectangle of the window in the buffer, scale, alpha flag; 34 bytes |
| `S` | Position and stacking of a subsurface |
| `Y` | Clipboard text, in both directions |
| `R` | Pointer shape (cursor-shape-v1) |
| `V` | Start of a window move by the title bar of the program (`performDrag`) |
| `E` | Number of Wayland clients |
| `J` | xkb keymap from the Mac |
| `K` | Close request for a window |

### Frame transport

- **GPU path (`rungpu`).** `wdcomp` offers `zwp_linux_dmabuf_v1` version 4. The program
  draws with virgl on the GPU device of Topwork and hands over its buffers as dmabufs.
  `wdcomp` imports each buffer on the render node and obtains its virtio-gpu resource
  number (`DRM_IOCTL_PRIME_FD_TO_HANDLE`, then `DRM_IOCTL_VIRTGPU_RESOURCE_INFO`). On each
  commit it waits for the fence of the buffer (`poll` on the dmabuf) and sends `M`. The VM
  helper already holds that resource as a texture; it is copied on the GPU to an
  `IOSurface`, cropped and shown. The buffer is returned to the program when the Mac
  acknowledges the frame; if the program commits faster, only the newest buffer waits.
- **CPU path (`run`).** `wdcomp` instructs the program to draw without the GPU and sends
  each damaged rectangle with `F`. It is kept for comparison.
- Frames are acknowledged at most 60 times per second per window, so that a program that
  draws as fast as possible does not occupy a processor. `TOPWORK_APPS_FPS=0` removes the
  limit.
- `TOPWORK_APPS_READBACK=1` restores the read-back of each frame into memory.
- The resource number is available for every buffer on the stock kernels of 26.04 (7.0)
  and 24.04 (6.8), for GTK 4, Firefox and, on 26.04, plain EGL programs.
- The dmabuf code accepts one-plane buffers only and trusts the size and format given by
  the client.
- The GPU changes to `wdcomp` remain a patch in this repository. Two general corrections
  found in `wdcomp` are open as pull requests at Finestra.

### Measurements

Apple M5, guest Ubuntu 26.04 with 4 processors, scale 2, screen of the Mac locked. Guest
CPU from `top` over 5 s, 100% = one processor. Host CPU is the VM helper.

| Test | Path | Frames/s | Sent by the guest | Guest CPU | Host CPU |
| --- | --- | --- | --- | --- | --- |
| Text editor, 4000 lines, scrolling 12 px per frame, window 800x600 pt | CPU | 60 | 12.5 MB/s | 39% (wdcomp 30, program 9) | 32% |
| same | GPU, with read-back | 60 | 2 kB/s | 3% | 37% |
| same | GPU, frames on the GPU (current) | 60 | 2 kB/s | 3% | 11% |
| glmark2 `shading`, 1600x1000 px | CPU | 59 | 16 MB/s | 172% (program 104, wdcomp 69) | 40% |
| same | GPU, with read-back | 60 | 2 kB/s | 6% | 45% |

- glmark2 score (frames drawn): 150 on the CPU path (llvmpipe), 1567 on the GPU path.
  The host cost of the glmark2 test remains near 40% with frames on the GPU, because the
  program draws about 1500 frames per second regardless of what is shown.
- Calculator window 6 s after the launch of a stopped machine (`check2604`).
- Text Editor with two files, machine stopped: window after 8 s.
- Session end after the last window closed: 0.3 to 0.4 s for Calculator, Terminal, Text
  Editor and Characters.
- Firefox once took 28 s to open after a restart. Cold and warm opening times are
  otherwise unmeasured.

### The runner and the session environment

The runner provides the list of programs and starts each program in an environment that
matches an Ubuntu session.

- **List.** `list` is answered with name, command, icon name and `MimeType` of every
  desktop entry, and `icon <name>` with the icon as a 256-pixel PNG (located in the icon
  themes and read with GdkPixbuf, which needs no display and reads SVG). The VM helper
  fetches both when the machine starts and stores them under `apps/` in the instance
  directory. Icons are fetched one at a time: when all were requested at once, half were
  lost to the listen queue of the runner.
- **Entries.** The list is keyed by the name of the desktop file. Of two entries with the
  same name, the entry whose file is named like it keeps the name, and the other receives
  the last part of its file name: "Terminal" (`org.gnome.Terminal`) and "Terminal
  (Ptyxis)" (`org.gnome.Ptyxis`) on 26.04. Entries are left out as the desktop menu leaves
  them out: `Hidden`, `OnlyShowIn`/`NotShowIn` that exclude `ubuntu:GNOME`, and a
  `TryExec` that is not installed. Ptyxis, although `DBusActivatable`, is opened from its
  `Exec` line.
- **Changes.** The application folders and `/snap/bin` are checked every 3 s. On a change
  the snap wrappers are rebuilt and `{"type": "programs"}` is sent to the Mac, which
  requests the list again. Verified by adding and removing a desktop file.
- **Session bus.** A `dbus-daemon` is started for each program, with the socket name of
  the compositor in its environment, and is stopped when the compositor ends. Reason:
  `gnome-terminal` is a messenger whose window belongs to a service started by the session
  bus, and that service needs `WAYLAND_DISPLAY`.
- **Desktop identity.** `XDG_CURRENT_DESKTOP=ubuntu:GNOME`, `XDG_SESSION_DESKTOP`,
  `DESKTOP_SESSION`, `GNOME_SHELL_SESSION_MODE`, `XDG_DATA_DIRS` (with
  `/usr/share/ubuntu`), `XDG_CONFIG_DIRS` and `XDG_MENU_PREFIX` are set. Reason: the
  defaults of Ubuntu (Yaru theme, fonts) are settings overrides that apply only when
  `XDG_CURRENT_DESKTOP` contains `ubuntu`, and Settings refuses to start outside GNOME.
- **Snaps.** A snap requests a scope from systemd over the session bus, and the private
  bus of a program has no systemd. A folder placed first in `PATH`
  (`$XDG_RUNTIME_DIR/topwork-apps-snapbin`) holds a wrapper for `snap` and for every name
  in `/snap/bin`; the wrapper sets `DBUS_SESSION_BUS_ADDRESS` to the bus of the user for
  that command only. A script that calls `/snap/bin/…` by its full path bypasses the
  wrappers. On the bus of the user, with a GNOME session also running, the first start of
  a snap waited about 25 s for a portal (not re-verified).
- **Programs started from a terminal** are windows of the session of the terminal: they
  appear under the Dock icon of the terminal and end with it.
- **Keyring.** The desktop portal requests `org.freedesktop.secrets` when it starts. On a
  private bus the stock service (`gnome-keyring-daemon --start`) hands over to the keyring
  daemon of the login session, which answers on the bus of the user, so the request ended
  after 25 s. On 24.04, GTK programs wait for the portal before the first window, and
  `gnome-terminal-server` exceeded the activation timeout of `gnome-terminal`. The private
  bus is therefore given a data directory, first in `XDG_DATA_DIRS`, with a replacement
  `org.freedesktop.secrets.service`.
  Current replacement: one keyring daemon serves all programs on a bus
  kept by the runner (`$XDG_RUNTIME_DIR/topwork-apps-keyring-bus`), with its own files in
  `~/.local/share/topwork-apps/keyring` and a key file beside them, so that it is unlocked
  without a password whether or not a desktop session is logged in.
  `guest/programs/programs-keyring.py` takes the name `org.freedesktop.secrets` on the bus
  of each program and relays calls and signals (`TOPWORK_KEYRING_BUS`). This keyring is
  separate from the keyring of the desktop session and protects its content as the other
  files of the user are protected. `scripts/test.sh` contains a check for it.
  A first design with one keyring daemon per program on shared files lost entries: of six
  entries stored by six programs at the same time, two were missing. With the single
  daemon all six were stored. Verified on `kr26` (26.04) on 2026-12-09 with `secret-tool`:
  an entry stored by one program was read by another, with a desktop session logged in and
  without, with no password prompt; Text Editor opened in 2 s. On 24.04 the check of the
  regression suite passed.
- **Authorisation requests (polkit).** polkit sends the request of a process outside a
  login session to the authentication agent of the user's display session. Programs
  opened as Mac windows run outside a login session, as do the programs of a GNOME
  desktop (systemd user scopes). Without a desktop login there is no display session and
  no agent ("no agent is available"); with one, the prompt of GNOME Shell appeared on the
  desktop, also while it was hidden.
  `install-auth.sh` installs a PAM service (`/etc/pam.d/topwork-apps`, `pam_systemd.so
  class=user type=tty`) and the unit `topwork-apps-session@<user>.service`, which holds a
  session open. It is the user's display session while no desktop is logged in. Its type
  is `tty` because logind prefers a graphical session as the display session: a first
  version with `type=wayland` kept that place after a desktop login, and GNOME Shell,
  which finds its seat through the display session, ran without a screen ("No seat
  assigned, running headlessly").
  `programs-auth.py`, started by the runner, is the agent
  (`org.freedesktop.PolicyKit1.AuthenticationAgent` on the system bus). It registers for
  the session of the unit and, on logind's `SessionNew`, for each graphical session of the
  user. That registration precedes the start of GNOME Shell in the session, whose own
  registration then fails ("Failed to register AuthenticationAgent", without further
  effect). All requests therefore reach `programs-auth.py`. Where GNOME Shell registered
  first (the runner was started during a desktop session), the prompt of GNOME remains.
  Each request is sent as an `auth` event to the app. `AuthPrompt.swift` shows a dialogue;
  the password returns through the runner's `auth` request and is checked by polkit's own
  helper (`PolkitAgent.Session`). A rejected password is asked for again, three times at
  most. Requests that wait are sent again to an app that connects later.
  The interface is implemented with Gio: `PolkitAgent.Listener` through pygobject accepted
  the password and polkit still logged "FAILED to authenticate". The session of the unit
  is found by its PAM service, because the columns of `loginctl list-sessions` differ
  between systemd 255 and 259. The earlier rule
  `/etc/polkit-1/rules.d/49-topwork-programs.rules` is removed by `install-auth.sh`.
  Verified by script (`pkcheck -u` from a program): on 26.04 right password, wrong
  password then right password, cancel, `snap install hello`, and the same request with a
  desktop logged in (desktop displayed, dialogue on the Mac). Unverified: the Install
  button of App Center.
- **Desktop portal for snaps.** A snap uses the user's bus (see the snap wrappers). The
  portal services on that bus are started by systemd, which has no display in its
  environment before a desktop login: `xdg-desktop-portal-gtk` failed to start, and a snap
  waited 25 seconds for each of several calls. App Center took 29 to over 90 seconds to
  its window. `lend_display()` in the runner sets `WAYLAND_DISPLAY` of the starting
  program in the environment of the user's systemd while no GNOME Shell is on the bus, and
  `take_display_back()` removes it when that program ends. Measured on 26.04: App Center's
  window after 1 second; the file chooser of the portal is a window of the program; a
  desktop login during a lent display started normally. With a desktop logged in, the
  portal dialogues of snaps belong to GNOME and appear in the desktop.
- **Other services of the GNOME session.** Audit of 2026-12-09 on 26.04, in a virtual
  machine without a desktop login, with a probe program opened as a Mac window. Each
  program has a private session bus, on which `xdg-desktop-portal` and its GNOME and GTK
  back ends are started on demand.

  | Service | Result |
  | --- | --- |
  | Notifications (`org.freedesktop.Notifications`) | Shown on the Mac. |
  | Notifications of the portal and of GTK (`org.gtk.Notifications`) | Were dropped; `programs-notify.py` now answers to this name as well. |
  | Keyring (`org.freedesktop.secrets`) | Stand-in of Topwork, see above. |
  | Authorisation (polkit) | Dialogue on the Mac, see above. |
  | File chooser and print dialogue of the portal | Shown as Mac windows. |
  | Opening a link (`xdg-open`, portal `OpenURI`) | Failed for a snap browser ("cannot track application process"): the launcher's command is an absolute path, which the wrappers in `PATH` do not cover. The runner now writes copies of the snap launchers with the wrappers as commands and puts their folder first in `XDG_DATA_DIRS`. Firefox then opens as a Mac window. |
  | Settings of the portal (colour scheme) | Answered. |
  | Background permission | Granted without a dialogue. |
  | Camera, screenshot, screen sharing | Refused at once (responses 1, 2, 2): the dialogues and the capture belong to GNOME Shell. The virtual machine has no camera. |
  | Location | Refused: location services are off. |
  | Inhibit (keep awake) | Refused (response 2); no effect on the Mac. |
  | Passwords for network shares and encrypted disks | Not tested. GTK shows its own dialogue when GNOME Shell is absent. |
  | Secrets of network connections (VPN, Wi-Fi) | Not applicable to the network device of the virtual machine; a VPN configured in Ubuntu has no agent for its password in programs mode. |
  | "Not responding" dialogue | Absent: it belongs to GNOME Shell. A program that hangs is closed from its window or with the hang handling of Topwork. |
  | `gvfs` FUSE mount (`/run/user/<uid>/gvfs`) | `fusermount3` is refused on the private bus; network locations are reachable through GIO only. |

- **Program names.** The list shows the name of the desktop entry: the snap `snap-store`
  is listed as "App Center".
- **Apps set to X11.** A desktop entry may select X11 (`Exec=env GDK_BACKEND=x11 audacity
  %F`). The compositor of a Mac window has no X server (no Xwayland), so such a program
  ended with status 1; in the desktop it ran through the Xwayland of GNOME. The runner
  removes `GDK_BACKEND=x11`, `QT_QPA_PLATFORM=xcb`, `SDL_VIDEODRIVER=x11` and
  `CLUTTER_BACKEND=x11` from a leading `env` of the command (`without_x11`). A program
  that works only with X11 does not open as a Mac window.
- **Notifications in front.** macOS shows no banner for the application in front unless
  the delegate of `UNUserNotificationCenter` asks for it (`willPresent`).
  `NotificationPresenter` asks for banner, list and sound: a Linux window that sends a
  notification is a window of the application in front. Before 2026-12-09 the log read
  "shown" and nothing appeared (finding 16 of the second test session, second report).
- **Notifications.** `guest/programs/programs-notify.py` runs on each session bus that the
  programs use. Where `org.freedesktop.Notifications` has no owner (the private bus of a
  program) it is the service; where a desktop owns it (the bus of the user with GNOME
  logged in, used by snaps) it listens with `busctl monitor` to `Notify` and to
  `AddNotification` of GTK. Each notification is passed as a JSON line through a socket in
  the runtime directory to the runner, and on a kept connection (`events`) to the VM
  helper, which posts a Mac notification (`UNUserNotificationCenter`). A notification
  that a desktop session received carries `"desktop": true` and is left to the desktop
  while the desktop window is on screen. A notification of a program with its own bus
  always goes to the Mac: the desktop never receives it. (Until 2026-12-09 every
  notification was dropped while the desktop window was on screen; `notify-send` in a
  Linux terminal window then had no effect.) Actions, icons and closing
  from the other side are unimplemented.
- **Sound.** With lingering, PipeWire of the user runs without a login and owns the virtio
  sound card; programs started by the runner find it through the runtime directory.
- **Files.** `put <size> <name>` stores a file in `~/Topwork` in the guest; a name already
  taken receives a number.
- **Session end.** A session is ended by the Mac side 0.3 s after the number of Wayland
  clients (`E`) drops while no window is left, and 10 s after its last window closed when
  clients remain connected. Reason for the 10 s limit: helpers started by the bus (portals,
  accessibility) connect to the compositor and would keep it alive.

### Windows on the Mac

- **Title bars.** GNOME programs draw their own. The Mac window has a transparent, empty
  title bar and hidden buttons, so that it keeps the shadow, corners and resize edges of
  macOS. Programs that expect the desktop to draw their title bar receive none.
- **Resize by the user.** During a live resize the Mac window keeps the size of the
  pointer and the frames of the program follow. Until 2026-12-09 each frame of an earlier
  size set the window size with the top-left corner fixed, so a drag of the left or top
  edge moved the window. After the resize the window takes the size of the last frame
  (the program may refuse a size), with the corner opposite to the dragged edges fixed
  (`LinuxSurface.fit`). The drag itself is untested by script.
- **Transparency.** The windows are clear, so that the rounded corners that the program
  leaves transparent show what is behind.
- **Key window.** `LinuxWindow.canBecomeKey` tests `styleMask.contains(.titled)`. A test
  against `.borderless` is always true, because `.borderless` is the empty option set.
- **Pop-ups** are borderless child windows. `wdcomp` keeps pop-ups inside the window, so a
  long menu scrolls where GNOME would let it extend beyond.
- **Subsurfaces** (Firefox draws its page and interface in them) are layers in the Mac
  window, placed and stacked according to `S`; the pointer is sent to the one under it. A
  subsurface whose window is unknown, and the last picture of an unknown surface, are kept
  and applied when the window is announced. Reason: Firefox creates the subsurface of a
  menu before the surface of the menu itself.
- **Resize.** GTK 4 takes a configured size as an upper bound and keeps a remembered
  smaller size, so windows could shrink and never grow. `wdcomp` sends the `resizing`
  state with sizes that come from the shell and drops it 300 ms after the last one. The
  requested height is taken from the content rectangle, which excludes the title bar strip.
- **Activation.** All Linux programs of a machine are windows of one process. The process
  is activated only after the new window, or for a Dock click the window of the program,
  has been made key, and never for the launch notice, which is a floating panel.
  `NSRunningApplication.activate` without `ignoringOtherApps` is refused by macOS when
  another application is active.
- **Launch notice.** `LaunchNotice` is a small panel in the middle of the screen with the
  icon of the program: "Starting Ubuntu…" while the guest is not up, "Opening <program>…"
  until the first window, and the reason when the guest never answers.

### Keyboard, pointer and clipboard

- **Layout.** `MacKeymap.swift` queries the current layout of the Mac (`UCKeyTranslate`,
  public Carbon API) for the 49 character keys alone, with Shift, with Option and with
  both, and writes an xkb keymap: four levels per key, Option as the level-3 key (AltGr),
  Mac dead keys as xkb dead keys. The text (about 3 kB; it includes the stock `evdev`,
  `complete` and `pc+us` parts by name) is sent with `J`; `wdcomp` compiles it with
  xkbcommon and sends it to every `wl_keyboard`. It is sent when a Linux window becomes
  the key window and when the layout is changed in the menu bar.
  `TOPWORK_APPS_KEYMAP=0` leaves the US layout of the guest.
- **Option.** The right Option key always types (AltGr). The left Option key is Alt for
  shortcuts, unless the layout needs Option for plain ASCII (`@ [ ] { } \ |` on Spanish,
  German, French); then it also types and an Alt key is absent.
- **Command** is sent as Ctrl, so Command-C, -V and -S act as a Mac user expects. A key
  pressed with Command is sent to the Linux program and bypasses the application menu:
  Command-Q closes the window of that program and leaves the machine running.
- **Caps Lock** is sent as a press and a release for each change.
- **Pointer shape.** The shape requested by the program is mapped to the nearest Mac
  cursor.
- **Clipboard**, text only: text copied by the program becomes the clipboard of the Mac;
  the clipboard of the Mac is offered to the program when one of its windows becomes the
  key window. Verified with Text Editor: paste from `pbcopy`, then select all and copy of
  a 447 kB document to `pbpaste`.
  When the clipboard changes hands, `wdcomp` sends `cancelled` to the source that had it
  (`selection_replace_source`). Without it, a GTK program that had copied something
  continued to paste its own text and ignored the clipboard of the Mac.
  `TOPWORK_PASTEBOARD=<name>` in the environment of the virtual machine process selects a
  named pasteboard for tests in place of the real clipboard. Verified on 26.04 with GTK 3
  and GTK 4: copy in the program, copy on the Mac, paste in the program.
- Verified with `wev` and layouts chosen by name (`layout`): Spanish-ISO (ñ, Ñ, Option-2
  @, Option-`[`, dead acute), French (a on Q, é, Shift for digits), German (z/y, ü,
  Option-L @), US and ABC (left Option remains Alt, Option-E dead acute, Caps Lock).
- Verified in a program: a terminal window running `cat > /tmp/k.txt`, keys sent through
  AppKit (`type`). With `com.apple.keylayout.Spanish-ISO`: dead acute (key 39), `a`, `ñ`
  (key 41), dead acute, `e`. With `com.apple.keylayout.LatinAmerican`: dead acute (key 33)
  and the same letters. The file contains `áñé` twice (UTF-8 checked with `od`).
- Unverified: typing on the physical keyboard, the layout change from the menu bar, input
  methods that compose text.
- Gaps: with a layout without Latin letters (Russian, Greek), Ctrl-C and similar shortcuts
  do not match; the numeric keypad is unmapped; the ISO key beside the left Shift is
  mapped and untested; input methods (Chinese, Japanese, Korean) are unhandled.

### Launcher apps and the Dock

- The Dock shows one icon per Mac process, and all Linux windows belong to the VM helper.
  The launcher app of a program therefore stays running and serves as its Dock icon. The
  VM helper has no Dock icon while it shows only programs (activation policy `accessory`;
  `regular` when the desktop window is shown).
- Every program is opened through a launcher. The manager creates one in
  `<instance>/apps/launchers/<Program>.app` and opens it. The setting
  `appsInApplications` and "Add to Applications" create the same launchers in
  `~/Applications/Topwork`, named "Calculator (check2604)", where Spotlight, Launchpad and
  the Dock find them. Both copies have the same bundle identifier, so macOS treats them as
  one application.
- `Sources/TopworkLauncher` is a regular AppKit application without windows; a copy of it
  is the executable of each launcher. Reason for a program instead of a shell script:
  files opened with an application arrive as an event that a script cannot receive. Its
  `Info.plist` names the machine and the command (`TopworkVM`, `TopworkCommand`,
  `TopworkApp`).
- On start the launcher runs `Topwork --apps <vm> launch <its pid> <command> <file>…`. A
  click in the Dock or a selection with Command-Tab posts `raise <pid>`. A quit posts
  `quit <pid>`, on which the windows of the program receive a close request, and the
  launcher waits up to 8 s.
- The VM helper keeps the launcher pid with each session, raises the windows of that
  program on `raise`, and ends the launcher with SIGTERM when the last session of its
  program has ended, when a launch is abandoned and when the machine stops. A launcher
  also ends when the VM helper has gone.
- **Signature.** Each launcher is signed ad hoc after it is created
  (`/usr/bin/codesign --force --sign -`). Reason: the Developer ID signature of
  `TopworkLauncher` does not cover the `Info.plist` and icon of the bundle, and macOS
  reports such a launcher of a notarized build as damaged. A release check must open a
  program from the built disk image.
- **Icon.** `icon.icns` is written directly (a header and PNG entries `ic08` and `ic09`),
  drawn at 82% of its square, with a badge in the lower right corner: the penguin of the
  Topwork icon on a disc (`ProgramStore.drawBadge`, same measures as
  `scripts/make-icon.swift`). The launcher sets the same picture on itself when it runs.
  The grid of the manager shows the icons without the badge.
- **Open With.** `CFBundleDocumentTypes` of the launcher lists the Mac types for the
  `MimeType` values of the desktop entry (`UTType(mimeType:)`) with rank `Alternate`, so
  the Finder offers the launcher under Open With and never makes it the default.
  Launchers are registered with `LSRegisterURL`. Only the launchers in the virtual
  machine's own folder (`<instance>/apps/launchers`) carry the types. With more than one
  virtual machine the display name carries the name of the virtual machine.
- **Settings.** `appsInApplications` and `appsInOpenWith` in `config.json`, both off by
  default (since 2026-12-16). Before, every running virtual machine registered its apps
  for Open With, and launchers in Applications were created with a button.
  `ProgramStore.syncLaunchers` brings the launchers in line with the settings: when a
  switch changes, when the list of programs arrives in the process of the virtual
  machine, and for every virtual machine when the manager starts. With `appsInOpenWith`
  on, the launchers stay after the virtual machine stops. With it off, a launcher in the
  virtual machine's folder carries no types, stands for an app opened by the manager and
  is removed at the end of the virtual machine; the launcher of an app that is open at
  the moment of the change keeps its types until then. Switching `appsInApplications` off
  removes all launchers of the virtual machine from `~/Applications/Topwork`, including
  those added one by one. Moving a virtual machine to the Trash does the same.
  Checked on 26.04 with `NSWorkspace.urlsForApplications(toOpen:)`: the text editor is
  listed for a text file with the setting on and the virtual machine stopped, the file
  opens after a start of the virtual machine, and the app is absent with the setting off.
- **Opening files.** A file inside a shared folder is opened in place through its guest
  path, so saving writes to the Mac. Any other file is copied to `~/Topwork` in the guest
  and the copy is opened; changes saved there stay in the guest. Folders outside shared
  folders are not copied.
- Limits of this arrangement: the menu bar shows "Topwork VM" while a Linux window is in
  front; Mission Control and Command-` treat all Linux windows of a machine as windows of
  one application; a click on a Linux window does not move its launcher to the front of
  the Command-Tab order. A structure with one Mac process per program is proposed in
  `Docs/design-one-process-per-program.md`.

### Requests to the VM helper

- Requests are one file each in `<instance>/apps-requests/` (`LinuxApps.post`). Reason: a
  single request file can lose one of two requests written at the same moment.
- A request is written under a name that starts with a dot and then renamed; the reader
  skips dot names. Reason: `String.write(atomically: true)` places its temporary file in
  the same folder under a visible name, and each request was read twice.
- The single file `apps-request` is still read; `--apps` writes the test verbs to it. The
  verbs are listed in section 15.

### Manager and the two views

- The manager shows a Programs section for machines with GPU acceleration: a grid of
  icons read from `apps/`, available while the machine is stopped. The programs are read
  together with the list of machines. A running machine without a list shows "Loading the
  list of programs…". A second click within 1.5 s is ignored.
- The Dock menu of the manager (`applicationDockMenu`) has an Applications entry with the
  programs of the running machines, one submenu per machine when there are several, and a
  Show or Switch to Apps-only Mode entry per running machine. Programs of stopped machines are opened
  from the manager window.
- **Start for a program.** `Topwork --apps <vm> open <command>` writes the request and
  starts a stopped machine with `--programs`: the desktop window stays hidden, and the
  runner is tried every 2 s for up to 3 minutes. The machine stays up after the last
  program window closes.
- **Idle shutdown.** With `programsIdleMinutes` above 0, a machine whose desktop window is
  hidden shuts down that long after the last program closed, including a machine that was
  started as a desktop. The setting is read every 20 s, so a change applies to a running
  machine. Verified with 1 minute.
- **Switching.** `AppDelegate.showDesktop` and `hideDesktop` are triggered by the requests
  `desktop` and `hidedesktop`, by "Switch to Apps-only Mode" in the Virtual Machine menu, and by the
  close button of the desktop window when the machine also shows programs or was started
  for them (`VMWindow.onCloseRequest`). On a machine used only as a desktop the close
  button shuts it down.
- The manager reads the state from `<instance>/desktop-shown` and `<instance>/ready`.
  Its button reads "Switch to Full-desktop Mode" or "Switch to Apps-only Mode". The status line reads "Starting…"
  with a progress indicator until the VM helper writes `ready`, then "Running" or "Ready,
  desktop hidden". `ready` is written when the runner answers the list of programs (with
  GPU acceleration) or when the guest agent answers (without), and removed at the start
  and at the end of the process. A process older than five minutes counts as ready.
- The Dock icon of the VM helper takes the icon of the program whose window has the
  keyboard (not re-verified since launchers became the Dock icons).
- The views are separate sets of windows: a program opened as a Mac window is absent from
  the desktop, and a program started on the desktop is absent from the Mac. They share
  files, settings and services. A single-instance program open in one view may answer a
  second start in the other view by using the first.
- **Login screen.** `desktop off` is sent when the desktop window is hidden and
  `desktop on` when it is shown. `topwork-desktop.service` then stops or starts
  `display-manager.service`; the login screen uses about 700 MB. A logged-in desktop
  session is never stopped. Verified on `mem26` (26.04) on 2026-12-09: the login screen
  was inactive 6 s after a start for programs, active after Switch to Full-desktop Mode (login screen
  seen in a frame dump), and inactive again after Switch to Apps-only Mode. Stopping with a logged-in
  session was not tested. Virtual machines created before this change keep the login
  screen running.

### Installation and update of program support

Program support is the set of files in `guest/programs`: `programs-runner.py`,
`programs-notify.py`, `programs-keyring.py`, `programs-auth.py`, `install.sh`,
`install-base.sh`, `install-audio.sh`, `install-auth.sh`, `install-host.sh`,
`install-display.sh` and `wdcomp-gpu.patch`. The scripts `install-*.sh` other than
`install.sh` and `install-base.sh` configure the system as root and are also the way to
update system files of a virtual machine from the app. A script that ends with an error
ends the update: `install-auth.sh` did so from 2026-12-09 until its correction on the same
day (a loop whose last test was false under `set -e`), whenever the session for
authorisation prompts was running; the app logged "program support not updated (error )". In the app bundle they are in `Contents/Resources/guest/programs`,
with `programs-setup.sh`, `guest-ssh.sh` and `guest-ip.sh` in
`Contents/Resources/scripts`. Three mechanisms install or update it.

- **Base image.** `guest/template-user-data.yaml` writes the files to
  `/usr/local/lib/topwork-apps` and runs `install-base.sh`. The script installs the build
  packages, builds `wdcomp` from Finestra at the pinned commit with the patch, and enables
  `/etc/systemd/user/topwork-apps.service` for all users (`systemctl --global enable`).
  The unit has `ConditionGroup=render`.
- **Set Up Apps.** The manager button and `Topwork --programs-setup <vm>` run
  `scripts/programs-setup.sh`, which copies the files to the guest over SSH and runs
  `install.sh`: build tools, the Finestra clone, the user added to `render`, and the
  runner as a service of the user in `~/.config/systemd/user` with lingering. It requires
  the SSH key of the Mac in the guest and Internet access, and takes about 1 minute. A
  setup interrupted by the restart of the first boot is retried three times, 20 s apart.
  It remains for virtual machines created from a base image without program support.
- **Precedence.** A unit installed by `install.sh` in `~/.config/systemd/user` takes
  precedence over the unit of the base image.
- **Update from the app.** `version` is answered by the runner with a SHA-256 over the
  installed files. `update <size>` receives a tar archive of the files and runs the
  installer in a transient unit (`systemd-run --user`): `sudo -n sh install-base.sh` for an
  installation in `/usr/local/lib`, `sh install.sh` for an installation in the home
  directory. The answer is `busy` while a program is open. `install-base.sh` builds the
  compositor only when the pinned commit or the patch differs from `built-from`, copies
  the files, and restarts the service of logged-in users. The version is compared once
  after each start of a virtual machine (`LinuxApps.updateProgramSupport`), and the update
  is sent when it differs and no program is open. The result is judged by the version that
  the restarted runner reports.
- A runner from 0.4.1 or earlier does not know `version` and is left unchanged; Set Up
  Programs replaces it.
- Verified on `base26` and `base24`: a line was appended to the installed
  `programs-notify.py`; after the next start the log shows "program support updated"
  within 4 s, and the file is restored. On `base26`, `built-from` was also overwritten; the
  compositor was built again and Calculator opened afterwards.
- The names `/usr/local/lib/topwork-apps` and `topwork-apps.service` are fixed. Runner
  output: `journalctl --user -u topwork-apps`.

### Verification status

Seen by Carlos on screen (26.04): windows are drawn correctly and move smoothly, Firefox
included; typing works after the key-window correction; the Dock icon per program.

Verified by script on 26.04 (`check2604`):

- gnome-calculator, gnome-text-editor, Firefox (snap), weston-simple-egl and glmark2 on
  the GPU path; three programs at once.
- List and icons (25 programs), a launcher opened with `open`, the machine started without
  its desktop window.
- `open -a "Text Editor (check2604)"` with one file outside and one inside a shared
  folder.
- Notifications from all three forms arrive in the VM helper. macOS refused to show them
  ("not allowed for this application") because the permission request had not been
  answered.
- `pw-play` started by the runner: stream on the virtio sink, card running.
- Two launchers running; quit sent to one launcher closed the window of its program;
  closing a window ended its launcher.
- Desktop shown, hidden, program opened, desktop shown and hidden again: the window
  visibility and `desktop-shown` followed each step.
- Text Editor, Terminal, Ptyxis and Settings are displayed within 1 s.

Verified by script on 24.04 (`check2404`, 8 GB, 2026-12-08):

- `Topwork --programs-setup check2404` completes; 24 programs are listed.
- Calculator, Text Editor, Terminal, Files, Settings and Firefox are displayed within
  about 1 s (Firefox 2 s) and are drawn correctly with the Yaru theme. Text typed by
  script appears in Text Editor. The menu of Text Editor is displayed as a popup.

Unverified:

- On screen: the Programs section and buttons of the manager, launchers in Spotlight, Open
  With in the Finder, a notification, sound by ear, Firefox notifications and sound, raise
  by Dock click, Command-Tab, the close button of the desktop window, the Dock menu, the
  position of pop-ups, window move by the title bar of the program, cursor shapes, focus
  between windows, the corners of menus.
- On 24.04: use by a person, snaps from a terminal, notifications, sound, opening files
  from the Finder, launchers in the Dock.
- Xwayland programs on the GPU path.
- While the screen was locked, the window server listed windows at 0.9 of their size and
  kept a closed window listed. One check on screen that a closed window disappears is
  outstanding.

### Gaps

- Clipboard content other than text; drag and drop.
- `es2gears_wayland` (libdecor) draws only a strip 43 pixels high on both paths.
- The requirements of a guest without any GNOME session are unexamined.
- The runner in a virtual machine created from a base image without the update mechanism
  stays as old as that base image until Set Up Apps is run.

## 13. Guest memory

Measured on `check2604` (26.04, 4096 MiB, kernel 7.3.0-10) immediately after a start for
its programs, with no program open and with automatic login enabled in that machine
(`/etc/gdm3/custom.conf`; set by hand). The values predate base image version 3.

- `MemTotal` is 3,462,896 kB of 4,194,304. The kernel reserved 833 MB at boot, of which
  512 MB for the crash kernel (`crashkernel=…4G-32G:512M…`, from `kdump-tools`, enabled by
  default on 26.04).
- `free`: 1870 MB used, 472 free, 1511 available. No swap.
- By cgroup (`memory.current`, anonymous part in brackets): `user@1000.service` 2050 MB
  (1094), of which `session.slice` 1154 (779) and `app.slice` 829 (281); `system.slice`
  521 (270).
- Largest processes of the GNOME session: gnome-shell 207 MB PSS, the desktop icons
  extension 63, mutter-x11-frames 50, Xwayland 42, four evolution processes about 130, two
  gjs services 57, ibus about 75.
- `topwork-apps.service`: 76 MB anonymous (runner 51 MB PSS, which includes the image
  library loaded for icons; notification helper 24).
- With the desktop session, Ptyxis, Files, Text Editor, a snap installation and Firefox
  open at once, 66 MB were free and `kswapd` was busy; Firefox felt sluggish. 4 GB is
  little for the desktop and the programs together.

Measures implemented in base image version 3 and in the guest agent, measured on `mem26`
(26.04, 8192 MiB) on 2026-12-09 and compared with `kr26` (same size, base image
version 2):

| Measure | Before | After |
| --- | --- | --- |
| Removal of `kdump-tools` and its crash-kernel reservation | `MemTotal` 7,580,120 kB | `MemTotal` 8,104,408 kB (512 MB more) |
| Compressed swap (`systemd-zram-generator`, half of the memory, zstd) | No swap | 3.9 GB on `/dev/zram0` |
| Login screen stopped while only programs are used | 1,616 MB used with no program open | 716 MB used with no program open |

With the desktop window shown and nobody logged in, 1,503 MB were used on `mem26`.

Unmeasured: the same values on Ubuntu 24.04 and with 4 GB; the behaviour under memory
pressure with zram.

Measurements of 2026-12-09 on 24.04 (`m24`, 4096 MiB, base image version 4, started for
its programs, no desktop login):

- Idle: 507 MB used, 3,397 available; swap 1,952 MB on zram, unused.
- With Firefox on one page: 1,023 MB used, 2,881 available.
- With 3,000 MB allocated beside Firefox (half random bytes, half a repeated byte): 3,548
  MB used, 890 MB in swap, held in 395 MB of memory by zstd; no process was killed, and
  the program list was answered in 1 second. After the release: 899 MB used.
- The same test on a 24.04 virtual machine without swap ended with the kernel killing the
  allocating process. Base images of 24.04 before 2026-12-09 lack
  `systemd-zram-generator`: its download followed the desktop installation, during which
  names are not resolved on 24.04. The package is now installed in the same step as the
  desktop.
- 26.04 (`ag26`, 8192 MiB, programs only, idle): 989 MB used, 6,924 available, 3.9 GB swap.

Playback, 2026-12-09: a 10-minute 720p VP9 video with sound from Wikimedia Commons, in
Firefox as a Mac window, sampled once a minute with `pw-top` and the frame counter of the
app. 26.04: 0 errors on the playback device and on the Firefox stream, 59.9 to 60.0
frames/s (minimum 58.7), while a base image was being built on the same Mac. 24.04: 0
errors, 59.7 to 59.9 frames/s (minimum 58.2).

## 14. Build, signing and release

This section lists the facts of the build that are not evident from the `Makefile`.

- **Targets.** `make build`, `make open` (manager), `make run INSTANCE=<name>` (one
  instance with logs in the terminal), `make test`, `make dist` (disk image),
  `make notarize`, `make ip`, `make ssh`.
- **Dependencies.** virglrenderer is built once into `vendor/` and linked statically.
  libepoxy and MoltenVK are taken from Homebrew, copied into `Contents/Frameworks` and
  found by rpath. `otool -L` on the built application shows only system libraries and
  those. The application was never run on a second Mac or on a Mac without Homebrew (not
  re-verified).
- **Signing.** A "Developer ID Application" certificate in the keychain is used when
  present, with the hardened runtime; otherwise the build is signed ad hoc, which is
  sufficient on the Mac that built it. `make SIGN_ID=-` forces ad hoc.
- **Timestamp.** A timestamp from Apple's server is requested only for `dist` and
  `notarize`. Reason: when the server does not answer, the bundle is left half signed and
  the VM process is killed at start ("Code Signature Invalid"). Running the build again
  corrects this.
- **Notarization.** `make notarize` submits the disk image with `notarytool` (keychain
  profile `topwork`), staples the ticket and checks it with `spctl`.
- **USB.** See section 11 for the provisioning profile and entitlements.
- **Version.** The About panel shows the version and the commit of the build
  (`CFBundleVersion`).
- **Release check.** A program must be opened through its launcher from the built disk
  image before publication (section 12, launcher signature).
- The error type of the application is `TopworkError`.

## 15. Test aids

The aids below allow tests without a person at the screen. They are grouped by mechanism:
command-line switches, request verbs, signals and environment variables.

### Command-line switches of `Topwork`

| Switch | Purpose |
| --- | --- |
| `<name>` | Runs one virtual machine in this process |
| `<name> --programs` | Starts the machine for its programs; the desktop window stays hidden |
| `--create <name> [--release=<codename>] [--new-base] [--vulkan] [--password-stdin] [--sharing=none|folders|userFolders] [--read-only=<folder>] [shared folder]` | Creates and starts a virtual machine as the New sheet does with its default values |
| `--forward <name> <ubuntu port> [mac port]` | Adds a forwarded port |
| `--send <name> <file or folder>…` | Copies files into the Downloads folder of a running machine |
| `--programs-setup <vm>` | Runs Set Up Apps |
| `--apps <vm> <verb> …` | Sends a request to the VM helper (next table) |
| `--apps <vm> applications on\|off`, `--apps <vm> openwith on\|off` | Changes the setting and makes or removes the launchers |
| `--apps <vm> start <program name>` | Opens a program as a click in the manager does |
| `--snapshot <manager\|new\|instance name> <png>` | Renders a view of the manager to a picture |
| `--convert-qcow2 <image> <raw>` | Runs the image converter |

### Verbs for scripts and the MCP server

`Sources/Topwork/Agent.swift` holds `AgentTools` (list, create, start, stop, exec, windows,
screenshot, open, forward) and `MCPServer`. The command line (`--list`, `--start`,
`--stop`, `--exec`, `--windows`, `--screenshot`) and `--mcp` call the same functions;
`AgentTools.runCommandLine` is the first check in `main.swift`.

- **Path of a request.** The command-line process posts `agent <id> <verb> <payload in
  base64>` (tab separated) to the request folder of the virtual machine. The process of
  the virtual machine (`LinuxApps.answerAgent`) writes the answer as JSON to
  `<instance>/agent-answers/<id>.json`, which the caller reads and removes.
- **exec.** Passed to the runner in Ubuntu as `exec <size>` with a JSON body (`command`,
  `cwd`, `timeout`, `stdin`). The runner starts `bash -lc` as the user of the desktop in
  its own process group, ends the group after the timeout and answers with `exit`,
  `stdout`, `stderr` (last 200,000 characters each), `timed_out`, `truncated` and
  `milliseconds`. The request is repeated for 30 seconds when the runner answers
  nothing: right after a start the app support may be in its update.
- **screenshot.** A Linux window is rendered from its view (`LinuxSurface.savePicture`),
  the desktop from the view of the desktop window; no screen recording permission is
  involved. The MCP server halves pictures wider than 1,600 pixels.
- **Window ids** are the window numbers of AppKit, unique in the process.
- **create.** The server runs its own binary with `--create … --apps-only`, so the first
  start has no desktop window. The password is the generated one, available in the
  manager.
- **MCP.** JSON-RPC 2.0, one message per line: `initialize`, `ping`, `tools/list`,
  `tools/call`. Tool faults are returned as results with `isError`.
- **Tested on 2026-12-14** with a test client (26.04): creation with a shared folder,
  a C file of the shared folder compiled and run, a GTK program written, opened and
  pictured, the desktop pictured, a port forwarded and reached from the Mac, a read-only
  folder refused a write, timeout with exit status 124. Untested: 24.04, an MCP client
  other than the test client.

### Time zone

The time zone of the Mac (`TimeZone.current.identifier`) is sent to the runner with the
request `zone <name>` when the list of programs is fetched and at
`NSSystemTimeZoneDidChange`. The runner checks the name against `/usr/share/zoneinfo` and
runs `sudo -n timedatectl set-timezone`. A new virtual machine has the zone UTC. Virtual
machines without program support keep UTC.

### Pointer picture of the desktop

The cursor commands of virtio-gpu (`UPDATE_CURSOR`, `MOVE_CURSOR`) carry the position of
the top-left corner of the pointer picture, as the cursor plane of the guest's driver has
it, and the hot spot as separate information. The picture is drawn at that position.
Until 2026-12-13 the hot spot was subtracted again: the arrow was drawn 4 points up and
left of the place where clicks arrive, the text cursor 12 points (Retina display), which
selected the line below in a terminal. Measured with `pointer <x> <y>`, `kill -USR1`
(`frame.png` without and `frame-view.png` with the pointer) and `TOPWORK_POINTER_DEBUG`,
which logs position and hot spot and writes the picture to the temporary folder. Example
on 26.04 without Retina: asked 384,480; position 379,475; hot spot 4,4.

### Request verbs

Requests are passed with `--apps <vm> …` or written to the request files (section 12).

| Verb | Effect |
| --- | --- |
| `click <x> <y>` | A click in the desktop window at fractions of the view, with the pointer correction |
| `desktopsize <w> <h>` | Gives the desktop window a content size in points |
| `list` | Prints the installed programs: name, tab, command |
| `run <scale> <command>`, `rungpu <scale> <command>` | Opens a program on the CPU or GPU path; scale 2 for a Retina screen |
| `open <command>` | Opens a program; starts a stopped machine |
| `openfiles <command> <file>…` | Opens files with a program; words separated by tabs |
| `launch <pid> <command> <file>…`, `raise <pid>`, `quit <pid>` | Sent by launchers |
| `desktop`, `hidedesktop` | Shows or hides the desktop window |
| `usb`, `usb <name>` | Lists USB devices in `vm.log`; attaches or detaches one |
| `programs` | Fetches the program list from the runner again |
| `dump` | Logs the Mac windows and writes, per Linux window, `app-<id>.png` (composed pictures) and `app-<id>-view.png` (the view as AppKit draws it, layers included) |
| `click <id> <x> <y>` | Pointer click; positions in points |
| `key <id> <evdev code>` | Key press and release sent to the guest, bypassing AppKit |
| `combo <id> <evdev code>…` | Keys pressed in order and released in reverse |
| `type <id> <Mac key code>` | Key event through `NSWindow.sendEvent`, as the keyboard sends it |
| `layout <id> [input source id]` | Sends the keymap of the Mac layout or of a named layout |
| `scroll <id> <x> <y> <pixels per step> <steps>` | One scroll step per display frame |
| `resize <id> <width> <height>` | Sets the content size of the window |
| `offer <id>` | Offers the clipboard of the Mac to the program |
| `focus <id>` | Activates the application and makes the window key |
| `close <id>` | Sends a close request |

### Signals to the VM helper

| Signal | Effect |
| --- | --- |
| `SIGTERM`, `SIGINT` | Guest shutdown |
| `SIGUSR1` | Writes `frame.png` (the surface) and `frame-view.png` (the view with the pointer layer) to the instance directory. Works while the screen is locked |
| `SIGUSR2` | Steps the window through 1000x700, 1440x900 and 1280x800, for display resize tests |
| `SIGTSTP` | Pauses or resumes the machine, as the menu does |

### Environment variables of the VM helper

| Variable | Effect |
| --- | --- |
| `TOPWORK_GL_PROBE=1` | Logs the device command that leaves a GL error |
| `TOPWORK_GL_LEGACY=1` | Holds the guest at OpenGL 2.1 and ES 2.0 |
| `VIRGL_DUMP_SHADERS=1` | Writes every host shader to `vm.log` |
| `TOPWORK_READBACK=1` | Read-back path for the desktop display |
| `TOPWORK_APPS_READBACK=1` | Read-back path for Linux windows |
| `TOPWORK_APPS_FPS=0` | Removes the limit of 60 acknowledged frames per second |
| `TOPWORK_APPS_KEYMAP=0` | Leaves the US layout of the guest |
| `TOPWORK_APPS_DEBUG=1` | Logs every GPU frame of Linux windows |
| `TOPWORK_POINTER_DEBUG` | Logs pointer image and position of the desktop display |
| `TOPWORK_TEST_STALL_AFTER=<seconds>` | Holds the render thread once, to simulate a renderer hang |

### Other aids

- `scripts/guest-ip.sh <instance>` and `scripts/guest-ssh.sh` (`make ip`, `make ssh`).
- `wev` in the guest for keyboard checks; a virtual mouse (uinput) for pointer checks.
- Automatic login (`/etc/gdm3/custom.conf`) on test machines for checks that need a
  logged-in session over SSH.

## 16. Regression suite

`make test` runs `scripts/test.sh` for `resolute` and `noble`: create, boot, agent ping,
program list, program launch, keyring of programs, shared folder in both directions, port
forward, shutdown. A passed run moves its virtual machine to the Trash; a failed run keeps
it. The first run for a release builds the desktop base image. Requirements: `make build`
done, an SSH key in `~/.ssh`, and a login session on the Mac.

Result on 2026-12-08, before the keyring check was added: all nine checks passed on Ubuntu
24.04 and 26.04, shutdown in 4 s on both. `Docs/1.0-beta-test-checklist.md` lists the
checks that require a person.

## 17. Planned work and limits

This section collects the work that is planned, the questions that remain open and the
limits that follow from the platform. Items already listed as "Open" or "Unverified" in
the sections above are not repeated in full.

### Tests that require a person at the Mac

1. A sleep of a whole night with a virtual machine running; logout and shutdown of the Mac
   with a virtual machine running.
2. Moving the window between a Retina and a plain display; unplugging a display.
3. The first USB attach.
4. The on-screen checks listed in section 12, keyboard layouts and dead keys on the
   physical keyboard, tearing of the desktop display.

### Planned

1. Each Linux program as a separate application to macOS (name in the menu bar, own entry
   in Mission Control and Command-Tab); see `Docs/design-one-process-per-program.md`.
2. Drag and drop between Mac and Linux windows.
3. Input methods that compose text.
4. The engine (virtual machine, GPU device, guest channel, image preparation) as a library
   target of its own.
5. Rendering in a separate process, to contain faults of Apple's OpenGL and to place a
   boundary between guest GPU commands and the application.
6. Vulkan with real programs and games; identification of what MoltenVK lacks for them.
7. Repetition of the Zink test with newer KosmicKrisp and MoltenVK releases.
8. Analysis of the failing piglit tests.
9. Submission of the virglrenderer patches upstream, after the first stable release.
10. Tests on other Macs and macOS versions.
11. Smaller memory use of the runner (image library loaded for icons; one session bus and
    one notification helper per program).
12. UDP in port forwarding; an update of the guest agents offered by the application; a
    live change of the display scale through the guest channel.

### Limits of the platform

- OpenGL 4.2 and later in the guest: Apple's OpenGL ends at 4.1 and is no longer
  developed, and Zink requires Vulkan features that Metal lacks.
- Vulkan on Ubuntu 24.04 and on the stock 26.04 kernel: Linux 7.2 or later is required.
- Custom Virtio devices that depend on guest writes to the device configuration, such as
  virtio-input.
