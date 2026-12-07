# Topwork

*Topworking is grafting a new variety onto an established tree.*

A native macOS app that runs Ubuntu virtual machines with Apple's Virtualization framework.
It shows a machine in two ways, and a running machine switches between them at any time:

- **The Ubuntu desktop in a window** (`VZVirtualMachineView`).
- **Linux programs as Mac windows**, without the desktop: each program in windows of its
  own, with its own icon in the Dock. New in 0.4.0 and early.

No RDP, VNC or X11 forwarding in either. On macOS 27 both draw with the Mac's GPU.

![Linux programs as Mac windows: Ptyxis with fastfetch, GNOME Text Editor and Files next to the Mac's About window, with their icons in the Dock](Docs/programs.png)

*Linux programs of an Ubuntu 26.04 VM as Mac windows on a MacBook Air: the terminal
(Ptyxis) with fastfetch, Text Editor and Files, beside the Mac's own About window. Each has
its icon in the Dock, at the right, marked with Topwork's penguin. A screenshot of the Mac.*

![Ubuntu 26.04 desktop in the app: a terminal with fastfetch, glxinfo and vulkaninfo, and vkcube running](Docs/screenshot.png)

*The guest display of an Ubuntu 26.04 VM created with the Vulkan option, at 2560x1600, saved
by the app. fastfetch shows the virtual hardware the guest sees. The `glxinfo` lines show
OpenGL rendered by the Mac's GPU through virgl, the `vulkaninfo` lines show Vulkan 1.4
through Venus, and the cube on the left is `vkcube` drawing with it.*

It has a manager window to create, configure, start and delete VMs, shares folders of the Mac
with the guest, forwards ports of the guest to the Mac, and on macOS 27 gives the guest
OpenGL 4.1 and OpenGL ES 3.0 on the Mac's GPU through its own virtio-gpu device, with Vulkan
as an experimental option. It started as a proof of concept for a Multipass desktop window ("Multipass Desktop
PoC", later "Ubuntu on Mac", in older notes and commits); it runs standalone and does not touch `multipassd`. The original spec is in
[Docs](Docs/Spec%20Multipass%20desktop%20window%20on%20macOS%20(PoC).md); findings are in
[NOTES.md](NOTES.md), and the path to a `multipassd` integration is in the
[integration note](Docs/Integration%20note.md).

## What has been tested

Everything in this README was run on one machine only:

| | Tested |
| --- | --- |
| Mac | Apple M5, 16 GB memory |
| macOS | 27.0 (build 26A428) |
| Guest | Ubuntu 24.04.5 LTS arm64 (the `noble` cloud image, desktop installed by cloud-init), kernel 6.8.0-155-generic, GNOME 46 on Wayland, Mesa 25.2.8 |
| Guest | Ubuntu 26.04.1 LTS arm64 (the `resolute` cloud image, same setup), kernel 7.0.0-44-generic, GNOME 50 on Wayland, Mesa 26.2.4 |
| Guest (Vulkan option) | Ubuntu 26.04.1 with kernel 7.3.0-10-generic from `resolute-proposed`, Mesa 26.2.4: `vulkaninfo` and `vkcube` only |
| OpenGL in the guest | 4.1 core and compatibility, ES 3.0. Run: glmark2, Firefox with WebGL 2, GTK 4 apps, SuperTuxKart (ES 3.0), Stellarium (4.1 core), and 9,196 piglit tests for OpenGL 3.0 to 4.1 (7,334 pass, 1,366 fail, none crashes the VM) |
| By hand, 0.3.0 | On a new 26.04 VM made in the manager: a chosen password and login with it, files dropped on the window with the mouse and the notification in Ubuntu, the shared folder, closing the lid and opening it again, closing the window (clean shutdown), the About panel |
| Programs as Mac windows, 0.4.0 | On the 26.04 VM only. By a person: Terminal, Text Editor, Firefox and others opened from the manager and the Dock, typing with a US layout, moving and resizing, Show and Hide Desktop, raising a program from its Dock icon. By script only: other keyboard layouts, opening files, notifications. Not tried: 24.04 |
| Port forwarding | `curl` on the Mac to Python's `http.server` in 24.04 and 26.04 guests; the manager's buttons for it were not clicked by hand |
| Build | Swift 6.4.2 from the Command Line Tools (no Xcode), Homebrew libepoxy 1.5.10, meson 1.12.1, ninja 1.13.2, pkgconf 3.0.11, virglrenderer main (commit 7b0f9d6), MoltenVK 1.4.2 |

Not tested, so do not rely on it:

- **Any other macOS version.** The package declares macOS 14 as its minimum and the code
  guards the GPU device with an availability check for macOS 27, but the app has never been
  run on anything but 27.0. GPU acceleration uses an API that only exists in macOS 27.
- **Any other Mac**, including installing the disk image on a Mac without Homebrew or
  developer tools. The bundle was only inspected (`otool -L`, `codesign --verify`) here.
- **Other Ubuntu releases and other distributions.** The cloud-init setup is written for
  24.04 and 26.04.
- **Building with Xcode.**
- **Much of the use by hand.** Most checks were made with the screen locked, through logs,
  SSH and pictures rendered off screen. What a person did by hand is in the table above
  and in [NOTES.md](NOTES.md); the manager's port-forwarding buttons, the microphone in a
  recording program and Ubuntu 24.04 with the GPU device have not had a person in front of
  them.
- **The disk image on a second Mac.** Gatekeeper accepts it here as notarized; opening a
  downloaded copy on another Mac was not tried.

## Install (no developer tools needed)

Download `Topwork.dmg` from the
[latest release](https://github.com/carlosbravoa/topwork/releases/latest), or build it with
`make dist` (it lands in `build/Topwork.dmg`). The intended steps on the target Mac (Apple
Silicon; see above for what was tested) are:

1. Open the disk image and drag the app to Applications.
2. Open it. From version 0.3.0 the app is signed with a Developer ID and notarized by
   Apple, so macOS opens it without objection. (0.2.0 and earlier were signed ad hoc and
   needed System Settings > Privacy & Security > "Open Anyway" on first launch.) A disk
   image you build yourself is signed ad hoc unless your keychain has a Developer ID
   certificate; on another Mac it then needs "Open Anyway", or
   `xattr -dr com.apple.quarantine "/Applications/Topwork.app"`.

The app carries everything it needs: the two libraries outside macOS it uses (libepoxy and
MoltenVK) are inside the bundle, and qcow2 images are converted by the app itself. At run time it uses only
`hdiutil`, which ships with macOS. The Ubuntu image is downloaded on first use.

## Using the app

Opening the app shows the list of virtual machines.

- **New** (the + button): name, Ubuntu release, password, CPUs, memory, disk size, Retina
  display, GPU acceleration, Vulkan (experimental, see below), and an optional folder of the
  Mac to share. The first virtual machine of an Ubuntu release takes long: the app downloads
  the Ubuntu arm64 cloud image (24.04: about 600 MB, 26.04: about 900 MB; checksum verified)
  and installs the desktop into a base image, with no window for that part, only a status
  line. That took 14 minutes here. Every later virtual machine of that release starts as a
  copy of the base image and shows its login screen about half a minute after Create. The
  images are kept in `~/Library/Caches/Topwork`; deleting that folder only costs the wait
  again.
- **About Topwork**, in the app menu, shows the version and the build. The manager shows
  them at the bottom of its list.
- **Start / Show Desktop / Hide Desktop / Shut Down** for the selected VM. Each VM runs in
  its own process, so the manager can be closed while VMs run; its Dock icon is there while
  its desktop window is shown. With the desktop hidden the VM runs on for its programs. Closing a VM
  window, Shut Down or quitting asks Ubuntu to shut down. If a program in Ubuntu holds that
  back, the app asks again after 20 seconds in a way programs cannot refuse, and stops the
  VM by force only after 90 seconds. Logging out of the Mac waits for this. After a pause,
  and after the Mac wakes from sleep, the app sets Ubuntu's clock.
- **Programs** (new in 0.4.0, early; use 0.4.1 or later, in 0.4.0 macOS refuses to open them): the Linux programs of a virtual machine as Mac
  windows, without the desktop. The manager lists them with their icons; a click opens one in
  its own window, with its own icon in the Dock, marked with Topwork's penguin. If the
  virtual machine is stopped it starts without its desktop window, and then keeps running so
  that the next program opens at once ("Shut down when no program is open" changes that).
  Show Desktop and Hide Desktop switch a running machine between the two. "Add to
  Applications" makes a small launcher app in `~/Applications/Topwork`, which Spotlight and
  Launchpad find and the Finder offers under Open With. Topwork's Dock menu lists the
  programs too. Keys type what the Mac's keyboard layout types, and notifications of the
  programs appear as Mac notifications once you allow them for Topwork.
  A virtual machine needs its program support once: start it, wait until the manager says
  the list is loading and press **Set Up Programs** (or `Topwork --programs-setup <vm>`).
  That reaches Ubuntu over SSH with the Mac's key in `~/.ssh` that the machine was created
  with, installs build tools there, builds a small Wayland compositor (Finestra's `wdcomp`
  with Topwork's patch) and starts a service. It needs the Internet and takes a few minutes.
  Needs GPU acceleration (macOS 27).
- **Files from the Mac**: drop files or folders on a VM's window and they are copied to the
  Downloads folder in Ubuntu, which shows a notification. Someone has to be logged in to
  Ubuntu. From a terminal: `Topwork --send <vm> <file or folder>…`.
- **Sound**: Ubuntu plays through the Mac and can record from its microphone. macOS asks
  for the microphone permission once, when a virtual machine starts (in 0.2.0 the question
  came whenever Ubuntu first opened the device, which could be during a shutdown). If you
  refuse, Ubuntu gets no microphone. "Let Ubuntu use the microphone" (`"microphone": false`)
  turns it off for one virtual machine.
- **Resources**: CPUs, memory and disk size. Changes apply at the next start; the disk can
  only grow.
- **Shared Folders**: add or remove folders of the Mac. They appear in the guest under
  `/mnt/host` (one folder: directly there; several: one subfolder each), and as `~/Host` in
  VMs created by this version. Changes apply at the next start.
- **Port Forwarding**: makes a port of Ubuntu reachable on the Mac, for work on web apps
  and the like. Enter the Ubuntu port (and a different Mac port if you want one) and press
  Add: a server on port 3000 in Ubuntu is then at `http://localhost:3000` on the Mac.
  Changes apply at once, also while the VM runs. Details below.
- **Access**: log in as `ubuntu` with the password you chose in the New sheet. The app keeps
  only its hash (`guest-password-hash`), which also goes into the cloud-init seed. If you let
  the app generate the password instead, it is stored in clear text in the file
  `guest-password`, and "Copy to Clipboard" copies it.
- **Delete** moves the VM's files to the Trash.

## Port forwarding

Each forwarded port has a port on the Mac and a port in Ubuntu. The VM's process listens
on the Mac's port and carries every connection into the guest.

- **Servers that only listen on `localhost` in Ubuntu are reached too**, which is what
  development servers do by default (Vite, Django, Rails and so on). The connection
  travels over the VM's own channel to a small agent in the guest, which connects to the
  port from inside, so there is no need to make the server listen on `0.0.0.0`.
- **By default only this Mac can connect** (`localhost`, IPv4 and IPv6). With "Let other
  computers on the network connect" the port is open on all of the Mac's addresses.
- Ports below 1024 on the Mac work only with that option on; macOS does not let an
  ordinary program open them on `localhost` alone.
- If the Mac's port cannot be opened (another program uses it, for example), the manager
  shows why under the port.
- TCP only.

VMs created with version 0.1.0 have an older agent. For them the connection goes to the
guest's network address instead, which reaches only servers that listen on all addresses.
To update the agent in such a VM, copy the folder `Topwork.app/Contents/Resources/guest`
into the VM's shared folder and run this in Ubuntu:

```bash
sudo sh ~/Host/guest/install-agent.sh
```

The same update gives an older VM the clock correction after a pause and the quicker
shutdown (see "Using the app").

Without the manager: `Topwork.app/Contents/MacOS/Topwork --forward <vm> <ubuntu port> [mac port]`,
or the `portForwards` key of the VM's `config.json` (see "Instance state").

## Roadmap

The list is in six parts: desktop integration, Linux programs as Mac windows, what cannot
be done today, what is worth trying later, further optimizations, and smaller gaps.

### Next: desktop integration

In this order. Each item ends with a test on `check2404` and `check2604`.

1. **Sleep and wake, tested for real.** Done so far: the app sets the guest clock after
   every pause, shuts the guest down properly when it quits, and no longer blocks a logout
   or shutdown of the Mac. Still to do, and it needs someone at the Mac:
   - A short lid close worked (VM paused, resumed, clock set right; see NOTES.md). Still
     to do: a whole night. Check the log lines
     ("Host is going to sleep: VM paused", "Host woke up: VM resumed", "time ok"), the
     guest, sound, the network, shared folders and forwarded ports afterwards.
   - Log out of the Mac and shut it down with a VM running; the guest should stop cleanly.
   - Move the window between a Retina and a plain display, and unplug a display.
2. **Drag and drop of files.**
   - Stage 1, Mac to Ubuntu: done. Dropped files go to `~/Downloads` and Ubuntu shows a
     notification. Tested with `--send`, and Carlos confirmed a drop with the mouse on a
     new 26.04 virtual machine. Whether the notification appeared was not reported.
   - Stage 2, the drop lands on the program under the pointer: probably not possible on
     the GNOME desktop. Thought through, not tried: while something is dragged on the Mac,
     the VM's view gets no pointer events, so Ubuntu's pointer does not follow; and a drag
     started by a helper through Xwayland needs a real pressed button, which a helper
     cannot fake for Wayland programs. A compositor of our own sees and decides both, so
     this moves to the programs mode below.
   - Stage 3, Ubuntu to Mac: dragging a file out of the window. Harder, because GNOME has
     to be told where the window ends. To be designed after stage 2, and it may be easier
     in the programs mode below, where the app's own compositor sees every drag.
3. **USB pass-through.** macOS 27 has a public API for exactly this:
   `VZUSBPassthroughDevice`, attached to a running VM through `VZUSBController`, with the
   devices listed by the new AccessoryAccess framework.
   - Tested: macOS kills a program that is signed ad hoc and carries the entitlement
     `com.apple.developer.accessory-access.usb` (it ends with signal 9 at launch). So USB
     needs the app signed with a certificate of a paid developer account and a
     provisioning profile that grants this entitlement. Whether Apple grants it to every
     account or only on request is not known yet.
   - With that in place: add a USB controller to the VM, a "USB" menu in the VM window
     listing the Mac's devices, attach and detach while running, and handle unplugging.
   - Test with a USB stick, a serial adapter and a webcam.

### Linux programs as Mac windows

In the app since 0.4.0; "Programs" under "Using the app" says how to use it. This part
says how it works and what is left.

**How it works.** A small headless Wayland compositor runs in the guest, one per program:
`wdcomp` from [Finestra](https://github.com/carlosbravoa/finestra), which shows Linux
programs in a browser, with a patch of Topwork's (`spike/apps/wdcomp-gpu.patch`). The
programs connect to it, and it hands every window to the Mac, where each becomes an
`NSWindow`. `wdcomp` speaks the Wayland protocols and runs Xwayland for X11 programs.

What Topwork adds is the transport. It owns the guest's GPU device, so the compositor takes
the program's GPU buffer, asks the kernel for its virtio-gpu resource number and sends only
that number over the guest channel. The app already holds that resource as a texture and
shows it in the window without a copy. Programs keep OpenGL. Measured at 60 frames a
second, against sending pixels: the guest's processor use fell from 172% to 6% in a 3D
test, and the guest sends 2 kB/s instead of 12 to 16 MB/s.

A runner in the guest (`spike/apps/wdrun.py`, a service of the user) lists the programs
from their `.desktop` files, starts them in a session that looks like Ubuntu's to them
(session bus, desktop name, themes), and passes notifications on. On the Mac, each
program gets a small launcher app that stands for it in the Dock, and the keyboard layout
of the Mac goes to the guest as an xkb keymap.

**Other ways that were considered:** forwarding the Wayland protocol to the Mac (waypipe,
or the virtio-gpu "cross-domain" context of ChromeOS), which needs a complete compositor
on the Mac; keeping GNOME and showing each of its windows, as WSLg does; X11 only (Xpra,
XQuartz), which leaves out Wayland programs and the GPU.

**Done:** windows, menus and pop-ups, resizing from both sides, Retina scale; the text
clipboard both ways; programs listed in the manager and in the Dock menu; a Dock icon per
program; launcher apps and Open With; the Mac's keyboard layout; notifications; snaps, also
from the Linux terminal; switching between desktop and programs while running; setup from
the app.

**Next:**

1. Program support in the base image, so that a new virtual machine has it from the
   start, with no SSH key, no build in the guest and no button.
2. Ubuntu 24.04, which has not been tried.
3. Each program as an app of its own to macOS: its name in the menu bar, its own entry in
   Mission Control and Cmd-Tab. Today every Linux window of a machine belongs to one
   process, "Topwork VM".
4. Drag and drop between Mac and Linux windows, which the compositor makes possible (see
   "Drag and drop of files" above).
5. Input methods that compose text.
6. A person in front of the screen for what was only checked by script: other keyboard
   layouts and dead keys, opening files from the Finder, notifications, sound.
7. The engine (VM, GPU device, guest channel, image preparation) as a library target of
   its own.

The two general fixes found in `wdcomp` on the way are open as pull requests at Finestra;
the GPU changes stay a patch here. NOTES.md has the measurements and the findings.

### Not feasible right now

- **OpenGL 4.2 and later in the guest.** virgl draws with Apple's OpenGL, which ends at 4.1
  and is no longer developed. So there are no compute shaders and no shader storage buffers,
  and programs that need them (Blender needs 4.3) do not run. The other way, OpenGL on top
  of Vulkan (Zink), was tried and is not ready: on MoltenVK Zink does not start, and on
  KosmicKrisp it starts but offers only OpenGL 2.1 at half the speed, because Metal has no
  geometry shaders and no transform feedback (see "Vulkan (experimental)" below). This
  changes only if a Vulkan driver for the Mac emulates those features.
- **Vulkan on Ubuntu 24.04, or on the stock 26.04 kernel.** The guest needs Linux 7.2 or
  later. 24.04 has no such kernel, and 26.04 has it only in `resolute-proposed`. When a 7.2
  or later kernel reaches the normal 26.04 updates, the Vulkan option can stop using the
  proposed pocket.

### To explore later

1. **Drawing in a process of its own.** Apple's OpenGL can crash, abort or hang the GPU on
   what a guest program asks for, and that takes the VM with it. The cases found are worked
   around (see NOTES.md), but only a separate process would contain the ones not found yet,
   and it would also put a real boundary between guest GPU commands and the app.
2. **Vulkan beyond the basics.** Only `vulkaninfo` and `vkcube` have been run. Next: real
   programs and games, and what MoltenVK lacks for them.
3. **Zink again, as the Mac Vulkan drivers grow.** Repeat the test with newer KosmicKrisp
   and MoltenVK releases. Also open: why Zink on Wayland EGL fails to create its screen.
4. **The OpenGL tests that still fail.** Of 9,196 piglit tests, 1,366 fail: about 1,000 in
   double-precision shader arithmetic, 145 in GLSL 1.30 (clip distances, old colour
   interpolation), 111 multisample, 47 tessellation. None of the causes is known yet; some
   may be faults of Apple's OpenGL that cannot be fixed from here.
5. **Sending the virglrenderer changes upstream.** The app carries one patch for Apple's
   OpenGL. Parts of it would help any virglrenderer user on macOS.
6. **Other Macs and macOS versions.** Everything was run on one Apple M5 with macOS 27.0.

### Further optimizations

For the last pass, when the product is more finished. Not started on purpose.

**Memory of the guest.** Measured on the 26.04 machine with 4 GB and no program open
(NOTES.md, "Where the guest's memory goes"): about 1.6 GB goes to things the programs do
not need.

1. The crash-dump reservation. Ubuntu 26.04 has `kdump-tools` on by default, and the kernel
   keeps 512 MB aside for it at boot, so a 4 GB machine reports 3.3 GB. Remove it in the
   setup of new machines (and offer it for existing ones). Cost: no kernel crash dumps.
2. The desktop when only programs are wanted. A machine started for its programs still
   starts the login screen, and with automatic login a whole GNOME session (about 1.1 GB).
   Start the desktop only for Show Desktop and stop it for Hide Desktop. Needs the guest
   agent to switch between the two.
3. Compressed swap in memory (zram). There is no swap, so when memory runs out everything
   stalls at once.
4. Smaller ones: the runner keeps the image library loaded for icons (51 MB), and each
   program has its own session bus and notification helper.

**Not measured yet:** how long a program takes to open, cold and warm (Firefox took 28
seconds once after a restart), and the memory with automatic login off.

### Smaller gaps

- Port forwarding carries TCP only, not UDP.
- Now and then a VM does not stop when Ubuntu powers off, and the app stops it by force
  after 90 seconds. Seen on fresh virtual machines shortly after their first boot; cause
  not known (see "Desktop base image" in NOTES.md).
- The desktop base image is never refreshed, so a virtual machine made from an old one has
  more updates to install. There is no button to rebuild it; deleting it from
  `~/Library/Caches/Topwork` does that.
- The manager's buttons for adding and removing a forwarded port were not clicked by hand;
  forwarding was tested through the config file and `--forward`.
- VMs created with 0.1.0 keep their old guest agent until it is updated by hand (see "Port
  forwarding"). The app could offer the update; the work above changes the agent again.

## Building

Requirements:

- Apple Silicon Mac with macOS 27 (the only version tried)
- Swift from the Command Line Tools (`xcode-select --install`); 6.4.2 was used
- Build tools and libraries for virglrenderer, which backs the GPU device:
  `brew install libepoxy meson ninja pkgconf vulkan-headers vulkan-loader molten-vk`.
  The first `make build` downloads virglrenderer (main branch, commit 7b0f9d6; the 1.3.0
  release cannot do Vulkan on macOS), applies the patches in `patches/` and builds it into
  `vendor/`
- An SSH public key in `~/.ssh` (optional, for `make ssh`): `ssh-keygen -t ed25519`

`qemu-img` is no longer needed.

```sh
make build   # swift build, assemble build/Topwork.app, sign (Developer ID if there is one, else ad hoc)
make open    # build, then open the manager
make run     # build, then run the default instance with logs in the terminal
make dist    # build, then create build/Topwork.dmg
make ssh     # open a shell in the running guest
make ip      # print the guest's IP address
make clean
```

Use `INSTANCE=name` with `run`, `ssh` and `ip` to work with another instance.

The bundle holds the manager and, in `Contents/Helpers/TopworkVM.app`, the same
binary as a second app. Started with an instance name it runs that VM; started with no
argument it shows the manager. A VM started by the manager logs to `vm.log` in its instance
directory and records its process in `vm.pid`.

A guest agent connects to the app over vsock as soon as the guest boots. The app pings it on
each connection and logs `Guest channel: received pong`. "Virtual Machine > Ping Guest Agent"
sends another ping.

Aids for development and for testing without a screen:

| Command | Effect |
| --- | --- |
| `<binary> --create <name> [--release=noble\|resolute] [--password-stdin] [folder]` | Creates an instance like the New sheet does. `--password-stdin` reads the `ubuntu` password as one line from standard input; without it the app generates one |
| `<binary> --programs-setup <name>` | Gives a running instance its program support, like the manager's Set Up Programs |
| `<binary> --apps <name> list` | Lists the Linux programs of a running instance: name, command, icon, kinds of file |
| `<binary> --apps <name> start <program's name>` | Opens a program as the manager does, starting the instance if needed |
| `<binary> --apps <name> desktop\|hidedesktop` | Shows or hides the desktop window of a running instance |
| `<binary> --apps <name> launchers` | Makes the launcher apps of all programs, like Add All to Applications |
| `<binary> --snapshot manager\|new\|<instance> <png>` | Renders a manager screen to a file |
| `<binary> --convert-qcow2 <image> <raw>` | Runs the built-in qcow2 converter |
| `kill -USR1 <VM pid>` | Writes the current frame to `frame.png` in the instance directory (GPU device only) |
| `kill -USR2 <VM pid>` | Cycles the VM window through test sizes |
| `kill -TSTP <VM pid>` | Pauses the VM, or resumes it, like the menu |

## Booting a copy of a Multipass instance

Multipass keeps its instances under `/var/root`, so the copy needs `sudo`. The instance must be
stopped; the original files are only read.

```sh
multipass stop my-instance
sudo scripts/copy-multipass-instance.sh my-instance      # creates the PoC instance mp-my-instance
```

Then write `~/Library/Application Support/Topwork/mp-my-instance/config.json`.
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

Each instance lives in `~/Library/Application Support/Topwork/<instance>/`:

| File | Content |
| --- | --- |
| `config.json` | Instance settings (below) |
| `disk.raw` | Raw disk image, sparse |
| `efivars` | EFI variable store |
| `seed.iso` | cloud-init NoCloud seed (`user-data`, `meta-data`) |
| `machine-id` | `VZGenericMachineIdentifier` |
| `guest-password-hash` | SHA-512 crypt hash of the `ubuntu` password, when the user chose it |
| `guest-password` | The `ubuntu` password in clear text, when the app generated it |
| `share/` | Default shared folder, used when `sharedFolders` is empty |
| `vm.pid`, `vm.log` | Process and log of the running VM |
| `port-forwards.json` | While the VM runs: which forwarded ports are open, for the manager |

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
  "portForwards": [{ "hostPort": 8080, "guestPort": 80, "anyAddress": false }],
  "retina": true,
  "gpuAcceleration": false,
  "customGPU": false,
  "customGPUOnly": false,
  "customGPU3D": false,
  "macAddress": "generated on first run"
}
```

`gpuAcceleration: true` (macOS 27; the default for VMs created in the manager there) shows the
guest on the app's own virtio-gpu device with OpenGL acceleration through virglrenderer, and
the guest display follows the window size. The guest must have been created with it, or have
the kernel parameter `video=Virtual-1:d`, so that it ignores the framework's display, which
stays attached because the framework only forwards keyboard and pointer when it is there.
`customGPU`, `customGPUOnly` and `customGPU3D` are developer switches for the same device:
second window, main window, and acceleration. `customGPUVulkan` offers the Vulkan features to a VM
that was created without the Vulkan option; its kernel is then yours to take care of.

### Vulkan (experimental)

The **Vulkan** option in the New sheet (`"vulkan": true`) gives the guest Vulkan 1.4 through
Mesa's Venus driver, virglrenderer and MoltenVK. It needs GPU acceleration and Ubuntu 26.04,
and is chosen when the VM is created, because the guest needs Linux 7.2 or later: the Mac
maps GPU memory in 16 KB pages and older kernels do not tell Mesa. Ubuntu 26.04 ships 7.0, so
the first boot adds the `resolute-proposed` pocket, pinned so that nothing is taken from it
by default, and installs its 7.3 kernel (`linux-image-generic-hwe-26.04-edge`). That is a
kernel still in testing. Only `vulkaninfo` and `vkcube` have been run.

Vulkan does not raise the guest's OpenGL version above the 4.1 that virgl gives it. The
way to get there would be Zink, Mesa's OpenGL on top of Vulkan, and it was tried with both
Vulkan drivers for the Mac (when virgl still offered only OpenGL 2.1):

- **MoltenVK** (the one in the app): Zink does not start; it needs a feature MoltenVK lacks.
- **KosmicKrisp** (Mesa's driver, from Homebrew's `mesa`; tested, not shipped): Vulkan works
  as on MoltenVK, and Zink starts, but offers only OpenGL 2.1, because Metal has no
  geometry shaders and no transform feedback. It was also half as fast as the current
  OpenGL path (glmark2, four scenes: 730 against 1425).

So MoltenVK stays, and OpenGL keeps going through virgl. See [NOTES.md](NOTES.md).

`retina: true` gives the guest one pixel per screen pixel and scales GNOME to 200%. `false`
gives it one pixel per point and stretches the picture: softer, but lighter to render. The
guest side of this setting is fixed when the instance is created; to change it later, also
write `1` or `2` to `/etc/multipass-desktop/scale` in the guest.

`diskGiB` and `release` only apply when the disk is created. To start over, delete the
instance directory.

## Layout

| Path | Purpose |
| --- | --- |
| `Sources/Topwork/Instance.swift` | Instance directory and `config.json` |
| `Sources/Topwork/VMConfig.swift` | Builds the `VZVirtualMachineConfiguration` |
| `Sources/Topwork/PortForwarder.swift` | Forwarded ports: listens on the Mac, carries connections to the guest agent over vsock |
| `Sources/Topwork/FileSender.swift` | Sends dropped files to the guest over vsock |
| `Sources/Topwork/Manager.swift` | Manager window (SwiftUI), instance list, starting and stopping VM processes |
| `Sources/Topwork/ImagePreparer.swift` | Image download, seed ISO |
| `Sources/Topwork/QCOW2.swift` | qcow2 to raw conversion |
| `Sources/Topwork/VMWindow.swift` | Window, `VZVirtualMachineView`, VM lifecycle |
| `Sources/Topwork/CustomGPU.swift` | Prototype virtio-gpu device (2D and virgl) on the macOS 27 custom Virtio device API |
| `Sources/Topwork/AppWindows.swift` | Linux programs as Mac windows: the connection to the guest's compositor, one window per Linux window, input, clipboard, requests from launchers and the manager |
| `Sources/Topwork/Programs.swift` | The list of a machine's programs in the manager, launcher apps and their icons, the setup of program support |
| `Sources/Topwork/MacKeymap.swift` | The Mac's keyboard layout as an xkb keymap |
| `Sources/TopworkLauncher/` | The small app that stands for one Linux program in the Dock |
| `spike/apps/` | The guest side of the programs: the runner (`wdrun.py`), notifications (`wdnotify.py`), the patch for Finestra's `wdcomp` and `install.sh` |
| `Sources/CVirgl/` | C layer around virglrenderer and Apple's OpenGL, used by the prototype device |
| `Sources/Topwork/GuestChannel.swift` | vsock listener for the guest agent (`ping` and `pong`) |
| `Sources/Topwork/main.swift` | Manager or VM mode, app delegates and menus |
| `guest/user-data.yaml` | cloud-init template |
| `guest/multipass-desktop-scale.py` | Guest helper that keeps the GNOME scale across resizes |
| `guest/multipass-desktop-agent.py` | Guest agent and its systemd unit; connects to the host over vsock. Answers pings, sets the clock, asks for a shutdown, carries forwarded ports |
| `guest/multipass-desktop-poweroff.*` | The units that shut Ubuntu down when the agent, which has no privileges, asks |
| `guest/multipass-desktop-session-agent.py` | The agent's part that runs as the logged-in user (a systemd user unit): receives dropped files |
| `guest/install-agent.sh` | Installs or updates the agent in an existing VM |
| `guest/multipass-desktop-scale.desktop`, `.service` | Start the scale helper: autostart entry (24.04) and systemd user unit (26.04) |
| `guest/51-multipass-desktop-audio.lua`, `.conf` | WirePlumber rule that exposes the microphone, for WirePlumber 0.4 (24.04) and 0.5 (26.04) |
| `scripts/` | `guest-ip.sh` and `guest-ssh.sh`, used by `make ip` and `make ssh`; `apps-setup.sh`, which installs the program support and travels in the app; `build-virglrenderer.sh`; `make-icon.swift` |
| `patches/` | Changes to virglrenderer needed on Apple's OpenGL |
| `Resources/` | `Info.plist` of the app and of the VM helper, the icon, and the `com.apple.security.virtualization` entitlement |
| `LICENSE`, `THIRD-PARTY-NOTICES.md`, `licenses/` | Licence of the app, and the licences of the software inside the bundle |

## Licence

Topwork is free software under the [GNU General Public License, version 3](LICENSE).
It comes with no warranty.

The app bundle contains virglrenderer and libepoxy (MIT) and MoltenVK (Apache 2.0); see
[THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md). The changes to virglrenderer in `patches/`
are under virglrenderer's MIT licence.

Topwork is an independent project. It is not affiliated with or endorsed by Canonical or
Apple. Ubuntu and Multipass are trademarks of Canonical Ltd; Mac and macOS are trademarks of
Apple Inc. The names are used here only to say what the app runs and where.
