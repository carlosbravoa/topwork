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
- The desktop feels smooth in normal use at Retina resolution, with software rendering
  (Carlos's judgment, after using a terminal and the desktop).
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
- Video playback without GPU acceleration.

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

The `default` instance got the helper by hand. Its delivery through cloud-init was checked
later on a second instance; see "Fresh-instance check".

## Milestone 3: host integration

Same host and guest. No app code changed for this milestone: the devices were configured in
milestone 1.

**Works**

- Shared folder. `/mnt/host` is the host's `share/` directory, mounted read-write from fstab.
  Create, append, rename and delete work from both sides. Files made in the guest belong to
  the host user on the host, and everything shows as `ubuntu` (uid 1000) in the guest.
  256 MB test file: 2.1 GB/s write, 3.8 GB/s read (`dd`, one run, read likely cached).
- Clipboard, host to guest. Text copied on the host with `pbcopy` was read in the guest with
  both `wl-paste` (Wayland) and `xclip` (X11), including non-ASCII text and two lines.
- Clipboard, guest to host. Text set in the guest with `xclip`, and once with `wl-copy`, was
  read on the host with `pbpaste`.
- Audio output, guest side. The VirtIO sound card is the default PipeWire sink; `paplay`
  finished without error and the sink went to RUNNING.
- Audio output, host side. Carlos heard the guest's chime on the Mac, with the guest sink at
  40% volume.

- Copy and paste by hand, both directions (checked by Carlos): Ctrl+C in the guest then Cmd+V
  on the Mac, and Cmd+C on the Mac then Ctrl+V in the guest. The `wl-copy` test tool was
  unreliable over SSH (one of three attempts), because it only owns the clipboard when its
  helper window gets focus; real apps do not have that problem.

- Audio input, after two fixes (below). `pw-record` from the default source returned
  non-silent data in four runs of 4 to 5 s.

**Not verified yet**

- That the recorded audio is intelligible. Only "not silent" was checked.
- Recording on a fresh instance. The rule's delivery is checked (see "Fresh-instance check"),
  an actual recording there is not.
- Playback after the switch to the "Pro Audio" profile was checked from the guest side only
  (stream RUNNING, no errors), not by ear.

**Audio input needed two things**

1. The macOS microphone permission for the app. Until Carlos allowed the prompt, reads from the
   capture device timed out and the kernel logged `virtio_snd: control message timeout`. The
   prompt appears at the first capture, not at VM start.
2. A WirePlumber rule. The card has playback on `hw:0,0` and capture on `hw:0,1`. PipeWire's
   standard profiles only probe device 0, so the default profile had a sink and no source. Only
   the "Pro Audio" profile exposes both. `guest/51-multipass-desktop-audio.lua` selects it.

PipeWire logged a few `snd_pcm_avail after recover: Broken pipe` underruns on this card, and
one recording attempt before a PipeWire restart returned nothing. PipeWire does not recognise
Apple's hypervisor as a virtual machine (`systemd-detect-virt` says `apple`, PipeWire sets no
`cpu.vm.name`), so it does not apply its own VM defaults (larger headroom). A rule setting
those by hand was tried and did not take effect; it is not in the repo. Worth revisiting if
audio crackles.

**Clipboard under Wayland (open question)**

It works in the default Wayland session. `spice-vdagent` is an X11 client, so it runs through
Xwayland, which GNOME starts for it at login; Mutter bridges the X11 and Wayland selections.
The agent logs "No SPICE display found for connector Virtual-1", which is harmless here: only
its clipboard function is used.

## Milestone 4: guest channel

Same host, `default` instance.

**Works**

- The host app listens on vsock port 5000 (`GuestChannel`, `VZVirtioSocketListener`). The guest
  agent (`guest/multipass-desktop-agent.py`, a systemd service) connects to it.
- On each connection the host sends `ping` and logs the `pong`:
  `Guest channel: received pong (0.4 ms)`. Three round trips measured: 0.4, 7.5 and 0.4 ms.
- The agent connected 3 s after VM start, before the login screen.
- "Virtual Machine > Ping Guest Agent" sends a ping on demand.
- Reconnect. After `systemctl restart multipass-desktop-agent` the host logged the disconnect
  and the new connection within the same second.
- The agent runs unprivileged (`DynamicUser=yes`), limited to the vsock and Unix socket
  families.

**Not verified yet**

- Delivery of the agent through cloud-init on a fresh instance. The `default` guest got it by
  hand. The rendered `user-data` passes `cloud-init schema`.
- Pause and resume was checked later: the connection survives a short pause (see "The guest
  hung after the Mac slept").

**Design notes**

- The host listens and the guest connects. The agent can then start, stop and restart without
  the host polling, and the host needs no guest address. The agent retries every 2 s until the
  host is there.
- The protocol is one line of text per message. `ping` and `pong` are the only ones.
- The listener is set up after `start` succeeds, on the main queue, which is the VM's queue.
  `VZVirtioSocketDevice` only exists on the running VM (`vm.socketDevices`), not on the
  configuration.
- No authentication. Any process in the guest can connect to the port. A real agent protocol
  needs to decide whether that matters, since the host must not trust what the guest sends.
- This channel is the natural way to send the display scale to the guest at run time, instead
  of the fixed `/etc/multipass-desktop/scale` file from milestone 2.

## Milestone 5: Multipass instance

Same host. Multipass 1.17.2 with `local.driver=applevz`. Source instance: `poc-src`, Ubuntu
24.04, 2 CPUs, 2 GB, 15 GB disk, created with `multipass launch` and then stopped.

**Works**

- A copy of the stopped instance boots in the app. The window shows the text console
  (`Ubuntu 24.04.5 LTS poc-src tty1`) at 1280x800.
- It is the same system: the copy's SSH host key equals the one read from the original with
  `multipass exec`, and it takes the host name `poc-src` on the network.
- Network works: DHCP lease from the NAT network, ping answered, SSH port open.
- Shut Down Guest stopped it in under a second.
- The original is intact: Multipass started and stopped it again after the copy was made, and
  the marker file written before the copy is there.

**Not verified yet**

- Logging in. The instance has no password, and Multipass's SSH private key is root-only, so
  there is no credential to use. Keyboard input in the console is therefore not checked either.
- A graphical session. The stock image has no desktop.

**Where Multipass stores an instance**

`/var/root/Library/Application Support/multipassd/applevz/vault/instances/<name>/`

The path comes from the source (`AppDataLocation` of the root daemon, backend directory
`applevz`, then `vault/instances`). `/var/root` is mode 0750 root:wheel, so a normal user
cannot even list it. Reading needs root.

| File | Content |
| --- | --- |
| `ubuntu-24.04-server-cloudimg-arm64.asif` | The disk. ASIF (Apple sparse image, magic `shdw`), 15 GB virtual, 3.5 GB on disk |
| `cloud-init-config.iso` | NoCloud seed, 54 KB: `meta-data`, `network-config`, `vendor-data`, and an empty `user-data` |
| `efivars` | EFI variable store, 128 KB. Multipass recreates it at every start |

The instance's CPU count, memory, disk size and MAC address are not in that directory. They are
in the daemon's database, `multipassd-vm-instances.json`, also under `/var/root`.

**What had to change**

1. Access. The copy has to be made as root. `scripts/copy-multipass-instance.sh`, run with
   `sudo`, refuses unless the instance is stopped, clones the directory (APFS clone, no extra
   space) and hands the copy to the user. This is the one step the app cannot do itself.
2. Disk format. Nothing. `VZDiskImageStorageDeviceAttachment` opens ASIF directly on this
   macOS, so no conversion to raw was needed.
3. The app. It always prepared its own disk and seed. Two settings were added, `diskPath`
   (already there) and `seedPath`, and with them the app neither downloads nor provisions.
4. MAC address. Multipass's `network-config` matches the interface by MAC
   (`match: macaddress`), so the copy needs the original's address, taken from the daemon's
   database. With a random one the guest would have no network.
5. Seed ISO. The copy boots with Multipass's own ISO, so cloud-init sees the same
   `instance-id` and does not provision again.
6. Display. `"retina": false`, because a stock instance has no scale helper.
7. EFI variables. A new store was created, as Multipass itself does at each start.

Network attachment differs: Multipass uses its own vmnet network (192.168.252.x here), the app
uses `VZNATNetworkDeviceAttachment` (192.168.64.x). The guest does not care.

**Consequences for the integration (milestone 6)**

- A stock instance already has what the display needs: the `virtio_gpu` driver is in the cloud
  image kernel, and the console appears with no guest change. Input devices, sound and the rest
  are only added by the host configuration.
- The user-session app cannot open the files where they are. Either the daemon passes file
  descriptors to the helper, or the instance storage moves somewhere the user can read.
- The copy and the original must never run at once with the same MAC on the same network.

## Milestone 6: integration note

See [Docs/Integration note.md](Docs/Integration%20note.md). It is a design note. The only new
test behind it is the private-queue experiment listed under the open questions.

## The guest hung after the Mac slept

Seen once, on the `default` instance (2026-12-05 to 12-06, times in UTC).

- 12:46 VM started. 12:55 the lid was closed ("Clamshell Sleep" in `pmset -g log`). For the
  next 14 hours the Mac cycled between maintenance sleep and short dark wakes, with the VM
  running. 03:03 the Mac woke for use.
- Carlos used the guest for a few minutes (an `apt install` finished), then it froze.
- State when examined at 03:07: the display frozen, the guest clock still showing 13:12, the VM
  XPC service at 400% CPU (all four virtual CPUs spinning), no ping, no SSH, no `pong` on the
  guest channel. The host had 71% memory free.
- Pause and Resume from the menu worked at the framework level (CPU went to 0% and back to
  400%) but did not revive the guest.

The cause is not proven. The sleep cycles are the only unusual event, and the app does nothing
about host sleep: the VM keeps running through every dark wake and its clock falls 14 hours
behind.

**Recovery.** Force Stop from the menu, then a restart. The guest booted in 3.2 s with no ext4
errors, `systemctl is-system-running` says `running`, `dpkg --audit` is clean, and the package
installed just before the hang is present.

**Fix added.** `VMWindow` now pauses the VM on `NSWorkspace.willSleepNotification` and resumes
it on `didWakeNotification`. A pause the user made by hand is left alone.

- Not tested through a real sleep. The code compiles and the VM runs with it; the sleep and
  wake notifications have not fired yet. The next time the lid is closed, the log should show
  "Host is going to sleep: VM paused" and "Host woke up: VM resumed".
- Tested by hand instead: Pause, a few seconds, Resume on the healthy guest. The guest came
  back and the guest channel answered a ping on the same connection.
- The guest clock does not catch up after a pause: it was 5 s behind the host after a pause of
  about that length. After a night of sleep it will be hours behind until the guest's time
  service corrects it, which was not observed. Sending the time over the guest channel would
  need a privileged agent.

## Shutdown is not always graceful

"Shut Down Guest" calls `requestStop`, which presses the guest's virtual power button. Two
results so far with a user logged in to GNOME:

- Powered off in 4 s (milestone 2).
- Did not power off within the 30 s timeout, after Carlos had used Text Editor for the
  copy and paste test. The app then called `stop`, and 8 s later the delegate reported
  "Internal Virtualization error. The virtual machine stopped unexpectedly."

The likely cause of the second case is GNOME holding the power-off for an app with unsaved
work, but that was not confirmed. A forced stop is a power cut for the guest. The `default`
instance booted cleanly afterwards (3.1 s, `systemctl is-system-running` says `running`, no
ext4 errors in the kernel log).

**Later: the cause and the fix.** A program holding a shutdown inhibitor blocks the power
button; `systemd-inhibit --what=shutdown --mode=block` reproduces it on 26.04 (the VM was
still running 20 s after the request). Without an inhibitor the power button shuts a
logged-in GNOME session down in 4 s, so GNOME's own dialog is not the cause. On 26.04 an
inhibitor also blocks `systemctl poweroff` run as root; on 24.04 it did not.

What the app does now (`VMWindow.requestShutdown`):

1. At once: `poweroff` to the guest agent and the power button. Both, because an old agent
   does not know the command.
2. After 20 s: `poweroff now`, which runs `systemctl poweroff --check-inhibitors=no`. Still
   a normal shutdown: services stop and disks are synced.
3. After 90 s: forced stop.

The agent stays without privileges (`DynamicUser`). It creates a file in its runtime
directory; `multipass-desktop-poweroff.path` sees it and starts a root service that removes
the file and calls `systemctl`. Its only added privilege is `CAP_SYS_TIME`, for the clock.

Measured, user logged in: 4 s on 24.04 and 26.04; 24 s on 26.04 with an inhibitor (before:
forced stop at the timeout); the journal of the previous boot ends with "Reached target
poweroff.target".

**Quitting.** `applicationShouldTerminate` used to answer "cancel", which also cancels a
logout or shutdown of the Mac. It now answers "later" and confirms when the guest has
stopped. Two traps: timers must be in the common run loop modes to fire during that wait,
and `NSApp.terminate` must not be called from a block on the main dispatch queue, because
it waits inside itself and nothing else on that queue runs (the quit signal did that; the
guest stopped but the app never noticed). A real logout of the Mac is not tested yet.

**Clock.** The guest clock stops while the VM is paused. On every resume, and when the
agent connects, the app sends `time <seconds>` and the agent sets the clock if it is more
than half a second off. Measured with `kill -TSTP`: 25.0 s and 12.0 s pauses corrected at
the moment of resume.

**A real sleep, 2026-12-06.** Carlos closed the lid with a VM running and opened it again.
The Mac's power log shows "Clamshell Sleep" at 19:43:27 and a full wake at 19:43:39. The
VM's log: "Host is going to sleep: VM paused" at 19:43:22, "Host woke up: VM resumed" at
19:43:39, then `time ok +16.899`: the guest clock was 16.9 s behind and was set right. A
sleep of a night is still to be tried.

## Fresh-instance check

A second instance, `fresh`, was created from the committed code to prove that cloud-init
delivers the guest fixes that the `default` instance had received by hand.

| Check | Result |
| --- | --- |
| VM start to reboot after the desktop install | 5 min 17 s (9 min on the first instance; the difference is download speed, not measured further) |
| Boot after the install | 3.2 s |
| `systemd-networkd-wait-online` | disabled |
| Scale helper | installed, running in the greeter, login screen drawn at 200% on a 2560x1600 mode |
| Audio rule | installed; the greeter session has a VirtIO sink and a VirtIO source |
| `/mnt/host` | mounted (virtiofs) |
| cloud-init | `status: done`; the only errors in its log are tmpfiles warnings about users that packages create later |

Not checked on `fresh`: logging in, and the scale helper inside a user session.
`gnome-initial-setup` is removed but its configuration files remain (`rc` state).

## Prototype: a virtio-gpu device implemented by the app

macOS 27 added an API for Virtio devices implemented by the host app
(`VZCustomVirtioDeviceConfiguration` and related classes). The public headers still have no 3D
acceleration for Linux guests, so this API is the only route to it on the Apple engine.
`CustomGPU.swift` is a first step on that route: a virtio-gpu device with the 2D command set
only, where the guest still renders in software, plus an accelerated mode described below.

Tested on macOS 27.0 with the `fresh` instance (Ubuntu 24.04), settings `customGPU` and
`customGPUOnly`:

- The stock Linux `virtio_gpu` driver binds to the device (`Initialized virtio_gpu` in
  `dmesg`). No extra entitlement was needed. The EFI firmware also drives it during boot.
- Next to the framework's device it shows up as a second card (`card1`), and GDM treats it as
  a second monitor.
- With `customGPUOnly`, the boot console and the GDM login screen are drawn in the main
  window from the frames the app receives, cursor included.
- Input needs the framework's display. With no `VZVirtioGraphicsDeviceConfiguration` in the
  VM, `VZVirtualMachineView` forwarded nothing: 0 bytes on the guest's keyboard and pointer
  event devices during test clicks and keystrokes, with the view at alpha 0 on top and also
  fully visible underneath. With the framework display attached, the same test gave 288 and
  3048 bytes. An earlier note here that the pointer worked was wrong: the arrow seen in the
  screenshots came from the test tooling.
- So the framework display stays attached as the input channel, the app's frame view sits
  on top of `VZVirtualMachineView` and passes mouse events through, and the guest is told to
  ignore the framework display with the kernel parameter `video=Virtual-1:d` (set by hand
  on the test instance, in `/etc/default/grub.d/99-custom-gpu.cfg`). In that setup a click
  on the login screen selected the user, and the pointer was in the right place.

Keyboard events were then confirmed the same way (288 bytes for two test keystrokes). A
logged-in session was tested with automatic login. Typing real text by hand is not verified.

Missing in the prototype: resize (the display is fixed at 1920x1200), EDID, pause and
save/restore handling.

The API has limits for other device types: there is no callback for guest writes to the
device configuration, so a device that depends on them (virtio-input, for one) cannot be
built this way. That is why input still goes through the framework's view and display.

### OpenGL acceleration (virgl)

With `customGPU3D` the device also offers the virgl feature and two capsets. The guest's Mesa
then sends OpenGL command streams instead of pixels, and
[virglrenderer](https://gitlab.freedesktop.org/virgl/virglrenderer) (open source) replays
them on the Mac's GPU. It is built from source by `scripts/build-virglrenderer.sh` with the
patches in `patches/`; the Homebrew build fails on some shaders (below). `Sources/CVirgl` is a small C layer around it; the
command handling follows QEMU's `virtio-gpu-virgl.c`.

How it fits together:

- virglrenderer runs on Apple's own OpenGL (4.1 core, which is a layer over Metal). The app
  gives it CGL contexts through its callbacks. No ANGLE, no Mesa on the host.
- OpenGL contexts belong to a thread, and the framework calls the device on a dispatch queue,
  so all the work is passed to one fixed thread.
- Commands that carry a fence are answered only when the GPU has caught up. A 2 ms timer
  polls virglrenderer while any are waiting.
- A frame is shown by reading the scanout texture back (`glReadPixels`) in a separate context
  that shares objects with virglrenderer's, then handing a `CGImage` to the layer.

Measured on macOS 27.0, Apple M5, guest Ubuntu 24.04 with Mesa 25.2.8, display 1920x1200:

- `eglinfo`: renderer `virgl (Apple M5)`, OpenGL ES 3.0, OpenGL 2.1 compatibility profile.
- GNOME Shell (Wayland) starts on it and draws the login screen and the desktop correctly.
- `glmark2-es2-wayland`, 800x600, full default run, accelerated against software
  (`LIBGL_ALWAYS_SOFTWARE=1`, llvmpipe on 4 cores; the compositor stays accelerated). All
  33 scenes ran in both. A selection:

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
  | **Score** | **1132** | **662** |

- Idle desktop: the app and the VM process stay under 1% host CPU.
- App memory went from 155 MB at start to about 550 MB after two full benchmark runs, then
  held (563 MB after two more short runs). Most of it is GPU memory and malloc.
- The 2D mode still works after these changes (checked with a logged-in session).

Two problems found and fixed on the way:

- Shaders that set the `gl_FragCoord` origin failed to compile, because virglrenderer
  required `GL_ARB_fragment_coord_conventions`, which Apple's OpenGL does not list although
  GLSL 1.50 has the feature. After that the guest program's context was in error and every
  draw failed. `patches/virglrenderer-0001-apple-opengl.patch` drops the
  requirement when the extension is missing.
- Frame rates fell to 20-130 FPS once the Mac's screen was locked. Fenced commands were
  answered from a 2 ms timer, and the system delayed it. Fences are now also checked after
  every batch of commands, the timer is strict with no leeway, and the app holds a
  latency-critical activity so App Nap leaves it alone.

Known problems:

- (Then:) the guest got OpenGL ES 3.0 and desktop OpenGL 2.1 only, and no Vulkan. Both
  changed later; see "OpenGL 4.1 in the guest" and the Vulkan spike.
- Xwayland reports context errors (`vrend_clear_surface: Illegal surface`, GL error 1280) and
  the guest kernel logs a few failed commands (`response 0x1200`) at session start. No visible
  effect was seen.
- Nothing paces the guest: under load it presents several hundred frames per second, each one
  read back and copied. A zero-copy path (IOSurface) and frame pacing are not done.
- `sudo poweroff` from a logged-in session sometimes did not finish in 60 s (twice, once in
  each mode); other times it took 4 s. This looks like the shutdown problem noted above for
  the stock device, not something the prototype adds, but that is not confirmed.
- The guest can send any command stream to virglrenderer in the app's process. That is not
  a security boundary.

State of the `fresh` test instance: automatic login is on (`/etc/gdm3/custom.conf`), the
kernel parameter `video=Virtual-1:d` is set, and `mesa-utils` and `glmark2` are installed.

Debugging aid: `kill -USR1 <pid of the app>` writes the current frame to `frame.png` in the
instance directory. It works when the screen is locked and the window cannot be captured.

## Manager, installer and shared folders

Done after the GPU prototype, with the screen locked and nobody at the Mac, so the checks
below are from logs, SSH and pictures rendered off screen, not from looking at windows.

**Process model.** The app is the manager. Each VM is a process of a second app nested in
the bundle (`Contents/Helpers/TopworkVM.app`, same binary, its own bundle
identifier), so a VM has its own Dock icon and outlives the manager. The manager finds
running VMs through `vm.pid` and stops them with SIGTERM, which the VM process turns into a
guest shutdown. Starting a VM that already runs brings its process forward and exits.

**No outside tools.** `QCOW2.swift` converts the cloud image; its output for the 24.04 image
is byte-identical (sha256) to `qemu-img convert -O raw`. libepoxy is copied into
`Contents/Frameworks` and the binaries find it by rpath; virglrenderer is linked statically.
`otool -L` on the app inside the disk image shows only system libraries and that one.
Not tested on a second Mac, and not on one without Homebrew.

**Signing.** Ad hoc. A Developer ID and notarization are needed before a downloaded copy
opens without the Gatekeeper step in the README.

**SwiftUI without Xcode.** The `@State` macro needs a compiler plugin that the Command Line
Tools do not ship, so all view state is in `ManagerModel` (`@Published`).

**`gpuAcceleration`.** One setting for the accelerated device in the main window. For such
instances cloud-init adds `video=Virtual-1:d` to the kernel command line. The frame view
stays hidden until the Linux virgl driver draws, because the firmware and text console are
on the framework's display. The guest display follows the window: after a resize the device
raises the display-changed event and Mutter picked the new mode (2560x1600 to 2000x1400,
scale kept at 2).

**End-to-end test (`test1`).** Created through the manager's code path with a shared folder:
install took about 13 minutes, the guest rebooted with the kernel parameter, files written
in the shared folder were visible on both sides, `~/Host` pointed at it, Shut Down took 5 s,
and a restart came back up on the accelerated device.

Not verified: clicking through the manager by hand (it was only rendered to pictures),
typing in an accelerated VM by hand, the clipboard in accelerated mode, and the
progress display of the first start in a VM window.

## Ubuntu 26.04

Ubuntu 26.04.1 (kernel 7.0.0-44, GNOME 50, Mesa 26.2.4, WirePlumber 0.5.13) installs and
runs with the same cloud-init setup after two changes. Checked on a fresh install of each
release (`check2604`, `check2404`), unattended, with commands over SSH.

**The scale helper was not started.** GNOME 50 runs the login screen and the session under
systemd only, and the autostart entry (which carries `X-GNOME-Autostart-Phase`) is not
started on the login screen any more; the login screen came up at 100% on a 2560x1600
display. A systemd user unit wanted by `graphical-session.target` fixes that, on the login
screen (user `gdm-greeter`) and after login. It does not help 24.04, whose login screen
never reaches that target, so both the autostart entry and the unit are installed and the
helper claims a bus name so that only one copy runs per session. Whether 26.04 would also
start the autostart entry after login was not tested separately.

**The microphone rule was ignored.** WirePlumber 0.5 dropped the Lua configuration. The
same rule in the new format (`wireplumber.conf.d/…conf`) brings the capture device back.
Only that the device appears was checked on 26.04, not a recording.

Also checked on 26.04: the built-in qcow2 converter accepts the image, GPU acceleration
(`virgl (Apple M5)`, OpenGL ES 3.0, glmark2-es2-wayland score 1172 for build, texture,
shading and terrain), clipboard in both directions with GPU acceleration on (`pbcopy` to
`xclip -o`, `xclip -i` to `pbpaste`), shared folder both ways, the display following the
window (2560x1600 to 2000x1400, scale stays 2), the guest agent, and shutdown from the app
in 4 s. The install took about 10 minutes.

`neofetch` is not in the 26.04 archive; `fastfetch` is.

## Spike: Vulkan in the guest (Venus)

Question: can the guest get Vulkan from the Mac's GPU through the app's virtio-gpu device?
Answer: yes. In an Ubuntu 26.04 guest, `vulkaninfo` reports

```
deviceName = Virtio-GPU Venus (Apple M5)    apiVersion = 1.4.343
driverName = venus                          driverInfo = Mesa 26.2.4
```

and `vkcube --c 300` (Wayland) runs its 300 frames and exits with status 0. At that point the desktop itself broke while the Vulkan features were on; that is fixed,
see the update below. Done unattended, over SSH.

How it is put together:

- **Host Vulkan driver:** MoltenVK 1.4.2 from Homebrew (Vulkan 1.4 on Metal), copied into
  the app bundle, where virglrenderer loads it by name.
- **virglrenderer:** the main branch (commit 7b0f9d6), not 1.3.0. Only main can run Venus on
  macOS: the render server as a thread in the app's process (`-Drender-server-mode=thread`)
  and memory shared by pointer instead of by Linux file descriptors.
  `scripts/build-virglrenderer-venus.sh` builds it into `vendor/venus`, and
  `UBUNTU_ON_MAC_VENUS=1 make build` builds the app against it. The normal build is
  unchanged and still uses 1.3.0.
- **Device:** with `"customGPUVulkan": true` in `config.json` the device offers
  `VIRTIO_GPU_F_RESOURCE_BLOB` and `VIRTIO_GPU_F_CONTEXT_INIT`, an 8 GB host-visible shared
  memory region (ID 1), and the VENUS capset (4). New commands: `RESOURCE_CREATE_BLOB`,
  `RESOURCE_MAP_BLOB`, `RESOURCE_UNMAP_BLOB`, `SET_SCANOUT_BLOB`, context creation with a
  capset, and fences on per-context timelines.
- **Apple's API is enough.** `VZVirtioSharedMemoryRegionConfiguration` advertises the region
  (the guest kernel logs `Host memory window: 0x400000000 +0x200000000`) and
  `VZVirtioSharedMemoryRegion.mapMemory` maps a host pointer into it. It must be called on
  the device queue (it asserts), and pointer, offset and size must be multiples of 16 KB.

**The page-size problem is real, and already solved upstream.** The guest kernel hands out
offsets in the region in 4 KB steps. The first blob (135168 bytes at offset 0) mapped; the
second, at offset 0x21000, was refused: "The offset must satisfy alignment requirement of
16384 bytes". The upstream fix is the feature `VIRTIO_GPU_F_BLOB_ALIGNMENT`: the device
states an alignment, the kernel passes it on (Linux 7.2 and later, per the research; not
checked here), and Mesa rounds blob sizes up to it. Ubuntu 26.04's Mesa 26.2.4 already has
that code (`gpu->blob_alignment` in `vn_renderer_virtgpu.c`); its 7.0 kernel does not
report the value, so the alignment stays 1. For the spike the Venus driver alone was rebuilt
in the guest from the Ubuntu source package with that default changed to 16384, installed in
`/opt/venus16k` and selected with `VK_ICD_FILENAMES`. With it every mapping was aligned and
succeeded. So a stock Ubuntu should work once its kernel is 7.2 or later and the device
offers the feature (not implemented yet); until then the guest needs a one-line Mesa change
or another kernel. A 64 KB-page kernel was not tried.

**Update, 6 December 2026: the desktop and Vulkan now run together, on a stock guest.**
`vkcube` draws on the GNOME desktop at the display's 60 frames/s, with no device errors
(frame dump checked, over SSH; nobody has looked at it on the screen).

- **Why the desktop went black.** Not blobs. `virgl_renderer_fill_caps` asks Apple's OpenGL
  for values it does not know and leaves `GL_INVALID_ENUM` pending in the current context.
  virglrenderer checks `glGetError` after every guest command and, once it sees an error,
  refuses that context for good (hence "failed to dispatch END_TRANSFERS: 22" for a command
  that does nothing). Without context types the guest fetches the capset before it has a
  context, so the error landed where nobody looked. With `VIRTIO_GPU_F_CONTEXT_INIT` it
  fetches it later, and the error landed in gnome-shell's context. `vg_fill_caps` now
  clears the errors. `TOPWORK_GL_PROBE=1` logs which device command leaves a GL
  error; that is how this was found.
- **`VIRTIO_GPU_F_BLOB_ALIGNMENT` (bit 5) is offered**, with `blob_alignment` = 16384 in the
  device configuration (offset 16). Linux has the feature from 7.2 (checked in the kernel
  source: absent in 7.1, present in 7.2 and 7.3).
- **Stock Ubuntu 26.04 works with kernel 7.3.** `linux-image-7.3.0-10-generic` from
  `resolute-proposed` logs `+blob_alignment`, and the unmodified Mesa 26.2.4 then places
  every blob on a 16 KB boundary. No patched driver, no `VK_ICD_FILENAMES`. On the 7.0
  kernel the patched driver in `/opt/venus16k` is still needed.
- The config space has to keep its size: `updateDeviceSpecificConfiguration` throws if a
  later update is shorter than the one the device was created with.

**Update, later on 6 December 2026: Vulkan is an option of the app.**

- **One build.** `scripts/build-virglrenderer.sh` now builds virglrenderer's main branch
  (commit 7b0f9d6) with Venus for every build; 1.3.0 and `UBUNTU_ON_MAC_VENUS` are gone.
  MoltenVK is copied into the bundle next to libepoxy. OpenGL on the newer renderer is no
  slower: glmark2 (build, texture, shading) scored 1432, against 1172 for the full run on
  1.3.0 earlier (different scene sets, so only "not worse").
- **Setting `vulkan`**, a toggle in the New sheet, available with GPU acceleration on Ubuntu
  26.04, fixed at creation. `customGPUVulkan` stays as the developer switch for VMs created
  without it. The Vulkan backend only starts for VMs that have one of the two.
- **Guest kernel.** With `vulkan`, cloud-init adds `resolute-proposed` (pinned at priority
  100) and installs `linux-image-generic-hwe-26.04-edge` from it, which today is 7.3.0-10,
  plus `vulkan-tools`.
- **Checked on a fresh VM** (`--create vk2604 --release=resolute --vulkan`): install took
  about 11 minutes and came up on 7.3.0-10 with `+blob_alignment`; no package is upgradable
  from `-proposed`; `vulkaninfo` shows "Virtio-GPU Venus (Apple M5)" with the stock Mesa;
  `vkcube` on the desktop at 60 frames/s, 0 device errors, every mapping aligned; virgl
  OpenGL and the shared folder work; the virtio sound sink and source are there. Over SSH
  the Vulkan device only shows while a desktop session is logged in (device permissions
  come with the seat), so the test VM was switched to automatic login.

Open problems, in order of importance:

1. **OpenGL on Vulkan (Zink) does not lift the OpenGL 2.1 limit**, on either host driver.
   See "KosmicKrisp" below.
2. **Only `vkcube` and `vulkaninfo` were run.** No conformance run, no real application, no
   benchmark, no long run, and nobody has looked at it on the screen.
3. **The kernel comes from `-proposed`**, so it is a kernel still in testing, and the
   metapackage will follow whatever lands there. When 7.2 or later reaches
   `resolute-updates` the extra pocket should go.
4. virglrenderer is an unreleased commit, and MoltenVK comes from Homebrew as built there.
5. As with OpenGL, the guest's commands run inside the app's process. Not a security
   boundary.
6. `customGPUVulkan` on a guest with an older kernel: the desktop works, Vulkan programs
   fail when a mapping is refused.

### KosmicKrisp instead of MoltenVK (tried, not adopted)

KosmicKrisp is Mesa's Vulkan driver on Metal. Homebrew's `mesa` (26.3.1) ships it for macOS
26 and later, so nothing had to be built. virglrenderer opens `libvulkan.dylib` before
`libMoltenVK.dylib`, so for the test the Homebrew Vulkan loader was copied into the bundle's
Frameworks under that name and the VM process started with `VK_ICD_FILENAMES` pointing at
`kosmickrisp_mesa_icd.aarch64.json`. `vmmap` confirmed `libvulkan_kosmickrisp.dylib` loaded.
Guest: `vk2604`, stock Mesa 26.2.4, kernel 7.3.

- `vkcube` on the desktop: 60 frames/s, 0 device errors. Same as MoltenVK.
- `nullDescriptor` is there, so Zink gets past the check that stops it on MoltenVK.
- Zink through X11 (`MESA_LOADER_DRIVER_OVERRIDE=zink glxinfo`) works: "zink Vulkan 1.4
  (Virtio-GPU Venus (Apple M5) (MESA_KOSMICKRISP))". But it offers **OpenGL 2.1**, no core
  profile: the Vulkan device has no `geometryShader`, no `VK_EXT_transform_feedback` and no
  `fillModeNonSolid`, which OpenGL 3 needs. Those are gaps of Metal itself.
- Zink on Wayland EGL fails to create its screen and falls back to llvmpipe (the device has
  no dma-buf or DRM-modifier extensions; cause not confirmed).
- Speed, glmark2 on X11 (build, texture, shading, terrain): Zink 730, virgl 1425.

So Zink on KosmicKrisp gives the same OpenGL version as virgl at half the speed. No reason
to switch: MoltenVK stays, and nothing of this test is in the build. Homebrew's `mesa` and
its dependencies are still installed on the development Mac.

Test VMs: `vk2604` (created with the option, automatic login on) and `check2604` (the spike
VM: kernel 7.3 added by hand, the old patched driver still in `/opt/venus16k`).

## Empty Firefox and GTK 4 windows (OpenGL ES 3.0)

Reported by the user on 0.1.0: Firefox showed no working window. Reproduced from frame
dumps on both releases: the Firefox window was transparent with a few white rectangles on
a 512-pixel grid, and Ptyxis (GTK 4) was invisible unless started with `GSK_RENDERER=cairo`.
glmark2 (OpenGL 2.1) and software-drawn windows were fine, and the device and virglrenderer
logged no errors, with `TOPWORK_GL_PROBE=1` too.

What the broken programs share is OpenGL ES 3.0. virglrenderer reports GLSL level 410 on
Apple's OpenGL 4.1, so the guest offers ES 3.0 and OpenGL 3+ core next to OpenGL 2.1
compatibility. Firefox's snap carries its own Mesa (26.0.3), which is why 24.04 had it as
well. With `MESA_GLES_VERSION_OVERRIDE=2.0` in the guest Firefox drew correctly.

First fix (0.1.0 plus one commit): `vg_fill_caps` set the GLSL level in the capset to 120, so every guest was offered
OpenGL 2.1 and ES 2.0 only, with no change in the guest. Checked after the change: Firefox
on 24.04 and 26.04 and Ptyxis on 26.04 draw correctly; glmark2 is as fast as before (1308
on three scenes).

That limit was a stopgap and is gone (2026-12-06). There were three separate faults, all
in how virglrenderer drives Apple's OpenGL, and `patches/virglrenderer-0001-apple-opengl.patch`
now fixes each one:

1. **Shaders did not compile.** For ES 3.0 and newer guests virglrenderer writes host
   shaders as `#version 140` plus `#extension GL_ARB_uniform_buffer_object : require` and
   the like. Apple's compiler rejects an `#extension` line for anything it does not list,
   and it lists nothing that is already part of its core version. On such a host the patch
   writes the host's own GLSL version and leaves out extensions the host does not list.
   This alone made GTK 4 windows draw.
2. **Integer vertex attributes arrived as garbage.** virglrenderer declares an integer
   attribute as an integer in the host shader only when the host's vendor string is "ARM",
   and only records which attributes are integers on hosts with vertex attribute binding
   (OpenGL 4.3). Elsewhere it sets the attribute up with `glVertexAttribIPointer` but
   declares a float input and reads the bits back; Mesa and others let that through,
   Apple does not. Firefox's WebRender passes every primitive's data address as an integer
   attribute, so each lookup missed and the page came out empty while its debug overlay,
   which does not use them, drew fine. The patch records the integer masks without
   attribute binding and turns integer inputs on for Apple.
3. **Ending a paused transform feedback with no program bound crashes inside Apple's
   OpenGL** (`glEndTransformFeedback_Exec`, null read at 0x40), which took the VM process
   down. It happens when the guest destroys a stream output target. The patch skips the
   call when no program is current.

Found with a 200-line ES 3.0 program in the guest that draws into a framebuffer object on
a surfaceless EGL display and reads one pixel back per feature; 23 probes pass now.

Checked with the default build on `check2404`, `check2604` and `vk2604`: desktop, Firefox
with hardware WebRender and a WebGL 2 page, Ptyxis, glmark2 (1186, 1310, 1418 on three
scenes), `vkcube` on the Vulkan VM. The 141 ES 3 tests of piglit: 36 pass, 2 fail
(`varying-struct-centroid`, `nv_read_depth`), the rest are skipped.

`TOPWORK_GL_LEGACY=1` in the VM process's environment holds the guest at OpenGL 2.1 and
ES 2.0 again, to tell an ES 3.0 problem from another one.

What was not delivered at that point: desktop OpenGL above 2.1 (next section), and on
24.04 Xwayland still logs `vrend_clear_surface: Illegal surface 0` at session start, with
no visible effect.

## OpenGL 4.1 in the guest

The guest offered only OpenGL 2.1 on the desktop side because it lacked
`EXT_framebuffer_multisample`, which OpenGL 3.0 requires: virglrenderer tests which
formats can be multisampled with `glTexStorage2DMultisample` (OpenGL 4.3) whenever the
host has texture storage, and Apple has texture storage but not that call. With the test
and the allocation falling back to `glTexImage2DMultisample`, the guest reports
**OpenGL 4.1, core and compatibility profiles**, next to ES 3.0.

Offering it exposed more faults. Each was found with piglit in the guest, with its
verbose output streamed to the Mac over ssh so the last line names the test when the VM
process dies. All are fixed in `patches/virglrenderer-0001-apple-opengl.patch`:

1. **Blit shaders did not compile**: they say `#version 130`, which Apple's core profile
   does not have. They are now 1.50 on such a host, without the `#extension` line for
   multisample textures.
2. **A buffer texture bound to texture unit 65 or above makes the next buffer upload or
   map crash** inside Apple's OpenGL (`gleDirtyBufferObjectCurrentBindPoints`, null read).
   Apple reports 80 units and virglrenderer binds textures for setup on the last one.
   Reproduced in 60 lines of plain OpenGL on the Mac; units 0 to 64 are fine. The
   renderer now treats the host as having 64 units.
3. **A buffer texture over more texels than `GL_MAX_TEXTURE_BUFFER_SIZE` (2^28) aborts**
   (`failed assertion desc.width <= GLR_TEXTURE_BUFFER_MAX_WIDTH`). Without
   `glTexBufferRange` (4.3) the whole buffer is attached, so such a buffer is now left
   out and reads as zero.
4. **A geometry shader with no `EmitVertex` at all crashes in the draw call**, also in
   plain OpenGL on the Mac. One that emits nothing only at run time is fine. Such draws
   are skipped; they draw nothing anyway.
5. **Every tessellation program was refused by the guest**: the limits on tessellation
   outputs were only asked for inside the block for atomic counters (OpenGL 4.2), so the
   guest was told zero.

`VIRGL_DUMP_SHADERS=1` in the VM process's environment writes every host shader to
`vm.log` (the renderer's own debug flags are compiled out of release builds, and its log
file is buffered, so it loses the end when the process dies).

Checked with the default build (2026-12-06):

- piglit, the 9,196 tests of the `gpu` profile that match OpenGL 3.0 to 4.1, GLSL 1.30 to
  4.10, uniform buffers, instancing, multisampling, geometry and tessellation shaders,
  buffer textures, sampler objects, primitive restart: **7,334 pass, 1,366 fail, 496
  skipped, and the VM process survives the whole run.** Before the fixes it died within
  the first 230 tests. The failures: about 1,000 are double-precision arithmetic (GLSL
  4.00 and 4.10), 145 in GLSL 1.30 (clip distances, where a generated shader uses
  `clip_dist_temp` undeclared, and interpolation of the old colour variables), 111
  multisample tests, 47 tessellation tests (wrong colours, not looked into).
- Stellarium asks for 3.3 core, gets a 4.1 core context, and draws its sky and landscape.
- SuperTuxKart (built for ES 3.0 on arm64) runs a race at 116 frames per second on
  average, with its advanced pipeline.
- `check2404`, `check2604`, `vk2604`: desktop, Firefox with a WebGL 2 page, glmark2 on a
  4.1 context (1403, 1295 to 1368, 1417 on three scenes), the 23 ES 3.0 probes, `vkcube`.

What is not delivered:

- **OpenGL 4.2 and later**: Apple's OpenGL ends at 4.1. No compute shaders, no shader
  storage buffers; Blender (4.3) does not run.
- **Double-precision shader arithmetic gives wrong results** in many cases.
- **A guest program can still take its VM down.** Three of the faults above were crashes
  or aborts inside Apple's OpenGL on valid requests, and there is no reason to think they
  were the last. Separately, piglit's whole `gpu` profile once hung the GPU ("Caused GPU
  Hang Error"), on which Apple's OpenGL calls `abort()`; which test did it is not known.
  Only drawing in a process of its own would contain these.

## Port forwarding

Asked for by the user for the release after 0.1.0: a way to expose ports of the guest for
people working on web apps, configurable in the manager.

How it works: the VM's process listens on the Mac's port (`PortForwarder.swift`), connects
to vsock port 5001 in the guest for each connection, sends `connect <port>`, and the guest
agent connects to that port on the guest's loopback address, answers `ok` and copies both
ways. The vsock route was chosen over the guest's NAT address because development servers
listen on `localhost` only by default, and the NAT address does not reach those. The NAT
address (from `/var/db/dhcpd_leases`, as `scripts/guest-ip.sh` does) is the fallback when
nothing listens on vsock 5001, which is the case in VMs made with 0.1.0.

The rules are the `portForwards` key of `config.json`. The VM's process watches its
instance directory and applies changes while running, so the manager only has to save the
file; it reads back `port-forwards.json` to show a port that could not be opened. A signal
was not used for this because a VM process of an older version would die of it.

Checked on 2026-12-06 (screen locked, so with `curl` on the Mac and the manager's
`--snapshot`, not by clicking):

- `pf2604`, created new with this version: a server on `127.0.0.1:8001` in Ubuntu answers
  at `localhost:18101` on the Mac, added with `--forward` while the VM was still installing.
- `check2604` and `check2404` with the old agent: a server on all addresses answers, one
  on `127.0.0.1` does not; after installing the new agent by hand both do.
- 200 MB through each route arrives with the same SHA-256, at about 500 MB/s. 40 requests
  at once all answer. `[::1]` works. A rule with `anyAddress` answers on the Mac's LAN
  address and one without does not.
- Changing `config.json` while running: removed ports close, new ones open, a changed
  guest port takes effect. A Mac port in use and port 80 on `localhost` are reported in
  `port-forwards.json` with the reason.

Not done: UDP; the Add and remove buttons were not clicked by hand (they call the same
model functions as `--forward` and the config edits above); a client connecting to a
closed guest port sees the connection close after it opened, not a refusal.

## Desktop base image

Installing the desktop took 10 to 13 minutes on the first boot of every new VM, almost all
of it apt inside the guest; the cloud image itself was already cached. Now it is done once
per Ubuntu release.

- `ImagePreparer.desktopBaseImage` converts the cloud image to a 12 GiB raw disk and boots
  it with `BaseImageBuilder`: a VM with disk, seed, network and a serial console, no
  display. Its seed (`guest/template-user-data.yaml`) installs the packages, creates no
  user, empties `/etc/machine-id`, writes `TOPWORK-BASE-OK` to the serial console and powers
  off. The app looks for that line before it keeps the disk as
  `<release>-desktop-base-1.raw` in the cache folder. The guest's console is kept beside it.
- A new VM's disk is a `clonefile` copy of the base image (APFS: made at once, sharing
  blocks until they change), grown to the size asked for. Its own seed has a new instance
  id, so cloud-init treats it as a new machine: user, password, keys, host name, files,
  and the reboot. The packages are already there.
- If a second VM is created while the base image is being built, it waits for the first.
- The Vulkan option still installs its kernel on the VM's own first boot.

Measured on 26.04: base image 831 s, 7.3 GB on disk. First clone: login screen about 35 s
after the VM started; second clone: guest agent up after the reboot 25 s after `--create`.
Checked on the clones: host name, user and groups, chosen password, SSH key, root file
system grown to 38 GB, guest agent, different machine ids. 24.04 (noble) was run later: base image in 500 s, the clone at the login screen about two minutes after start, chosen password accepted, 38 GB file system.

The disk size in the New sheet now starts at 20 GB, because a disk cannot be smaller than
the base image.

**Open: a power-off that the VM does not notice.** Seen on one fresh clone, about half a
minute after its first boot, and probably on a second one: the app asked for a shutdown,
the guest's journal shows a normal shutdown ending in "Reached target poweroff.target" and
"Shutting down" 4 s later, but the VM kept running until the forced stop at 90 s, which
then reported "Internal Virtualization error". Not reproduced on the next start of the same
VM (4 s), after a reboot inside the guest (3 s), or on another fresh clone (under 30 s).
The guest had already stopped its services by then, so the forced stop is unlikely to
lose data, but the cause is not known.

A later attempt to reproduce it failed: nine fresh 26.04 clones, each stopped between 5 and
18 s after the guest's first boot, all stopped in 4 to 11 s (the 10 s ones are those asked
at about 5 s of uptime, before the guest listens for the power button). The remaining
difference from the two bad cases is the wait of about half a minute, when first-boot
jobs of the clone are running. If it shows again: `sample <pid>` of the VM process while
it hangs, and `kill -USR1 <pid>` for a picture of the screen.

### Keyboard layout (Linux windows)

The Linux windows type what the Mac's layout types. `MacKeymap.swift` asks the Mac's
current layout (`UCKeyTranslate`, public Carbon API) what each of the 49 character keys
gives alone, with Shift, with Option and with both, and writes that as an xkb keymap:
four levels per key, Option as the level-3 key (AltGr), Mac dead keys as xkb dead keys.
The text (about 3 kB; it includes the stock `evdev`, `complete` and `pc+us` parts by name)
goes to wdcomp in a new message `J`; wdcomp compiles it with xkbcommon and sends it to
every `wl_keyboard`. It is sent when a Linux window becomes the key window and again when
the layout is changed in the Mac's menu bar. `TOPWORK_APPS_KEYMAP=0` leaves the guest's US
layout.

- **Option.** The right Option key always types (AltGr). The left one is Alt for the Linux
  program's shortcuts, unless the layout needs Option for plain ASCII (`@ [ ] { } \ |` on
  Spanish, German, French …); then it types too, and there is no Alt key.
- **Caps Lock** is now sent as a press and a release for each change (before, it stayed
  held).
- Checked with `wev` in the guest and layouts chosen by name, without changing the Mac's
  own (`layout <window> <input source id>` in the request file): Spanish-ISO (ñ, Ñ,
  Option-2 @, Option-`[`, dead acute), French (a on Q, é, Shift for digits), German (z/y,
  ü, Option-L @), US and ABC (left Option stays Alt, Option-E dead acute, Caps Lock).
- Not checked: typing on the real keyboard, a dead key followed by a letter inside a GTK
  program, the layout change from the menu bar.
- Known gaps: with a layout that has no Latin letters (Russian, Greek) Ctrl-C and the
  like will not match, since the letters are not there; the numeric keypad is not mapped;
  the ISO key next to the left Shift is mapped but untested.

## Files dropped on the window

The VM window is registered for file drags and passes them to `FileSender`, which connects
to vsock port 5002 and sends each file as `put <size> <path>` plus the bytes, then `done`.
The receiver cannot be the system agent, which has no access to a home folder, so there is
a second agent, `multipass-desktop-session-agent`, a systemd user unit of the graphical
session. It writes into the Downloads folder, gives a taken name a number, turns the Mac's
decomposed accents into composed ones, refuses paths that leave the folder, and sends a
desktop notification. It is the place for the next stages of drag and drop.

Tested with `--send` on 24.04 and 26.04: a file with spaces and `%` in its name, a folder
with a subfolder and accented names, a 400 MB file (about one second, same SHA-256), the
same items a second time (they get " (2)"), a path that does not exist (reported).
Later the same day Carlos created a 26.04 VM from the base image with a password of his
own, logged in with it, dropped files on the window with the mouse and used the shared
folder: all worked. Whether the notification appeared was not reported.

## Spike: Linux programs as Mac windows

The desktop-less exploration (see the README's roadmap). Nothing here is a feature; it is
in the build behind `--apps` so that it can be tried. State on 7 December 2026: steps 1 to
4 of the roadmap have a working first version, checked without a screen (see "How it was
checked"). Nobody has yet looked at the windows on a real screen.

**To try it.** The VM must be running (start it from the manager) and built from this
tree (`make build`). The guest must have been created by Topwork with GPU acceleration.

    scripts/apps-setup.sh check2604          # once per VM (again after changes); ~1 min
    A=build/Topwork.app/Contents/MacOS/Topwork
    $A --apps check2604 list                 # installed programs: name<TAB>command
    $A --apps check2604 rungpu 2 firefox
    $A --apps check2604 rungpu 2 gnome-text-editor
    $A --apps check2604 run 2 gnome-calculator     # the same without the GPU, for comparison

`2` is the scale (pixels per point; 2 for a Retina screen). `apps-setup.sh` copies
`spike/apps/` to the guest and runs `install.sh` there: build tools, a clone of Finestra at
commit 0cf0304 with `wdcomp-gpu.patch` applied, the user added to the `render` group, and
`wdrun.py` installed as a service of the user (`topwork-apps.service`, with lingering, so
it starts at boot without a login). After a reboot of the VM the programs open without
running the script again (checked). Its output: `journalctl --user -u topwork-apps`.

**How it is put together.** In the guest, `wdrun.py` listens on vsock port 5003 as the
user. The host sends `run <scale> <command>` or `rungpu <scale> <command>`; the script
starts Finestra's compositor, wdcomp, with that program as its only client and the vsock
connection as wdcomp's frame channel (fd 3). From there the Mac and wdcomp talk directly.
On the Mac, `AppWindows.swift` keeps one `NSWindow` per Linux window. Messages are those
of Finestra's `ipc.h` plus one new one (`M`).

- **CPU path (`run`)**: wdcomp tells the program to draw without the GPU, copies each
  damaged rectangle, packs it with zlib and sends it (`F`). wdcomp unchanged.
- **GPU path (`rungpu`)**: wdcomp (patched) offers `zwp_linux_dmabuf_v1` version 4, so
  the program draws with virgl on the app's GPU device and hands over its buffers as
  dmabufs. wdcomp imports each one into its own handle on the render node and asks the
  kernel which virtio-gpu resource it is (`DRM_IOCTL_PRIME_FD_TO_HANDLE`, then
  `DRM_IOCTL_VIRTGPU_RESOURCE_INFO`). On each commit it waits for the buffer's fence
  (`poll` on the dmabuf) and sends 34 bytes: window, resource number, the window's
  rectangle in the buffer, scale, whether it has alpha (`M`). The app reads that resource
  on its GPU thread (`CustomGPU.readResource`, the same read-back the desktop's display
  uses), crops it and shows it. The buffer goes back to the program when the Mac
  acknowledges the frame; if the program commits faster, only the newest waits.
- The guest has two virtio-gpu devices (Apple's and the app's). wdcomp picks the first
  render node whose driver reports 3D (`VIRTGPU_PARAM_3D_FEATURES`).
- Frames are acknowledged at most 60 times a second per window, so a program that draws
  as fast as it can no longer keeps a processor busy. `TOPWORK_APPS_FPS=0` in the VM
  process's environment removes the limit.

**Measured** (Apple M5, macOS 27.0, guest Ubuntu 26.04 with 4 processors, scale 2, the
Mac's screen locked; guest CPU from `top` over 5 s, 100% = one processor; host CPU is the
VM helper process, which includes the GPU device and the windows):

| Test | Path | Frames/s | Sent by the guest | Guest CPU | Host CPU |
| --- | --- | --- | --- | --- | --- |
| Text editor, 4000 lines, scrolling 12 px per frame, window 800x600 pt | CPU | 60 | 12.5 MB/s | 39% (wdcomp 30, program 9) | 32% |
| same | GPU | 60 | 2 kB/s | 3% | 37% |
| glmark2 `shading`, 1600x1000 px | CPU | 59 | 16 MB/s | 172% (program 104, wdcomp 69) | 40% |
| same | GPU | 60 | 2 kB/s | 6% | 45% |
| Text editor as above | GPU, no read-back | 60 | 2 kB/s | 3% | 11% |

glmark2's own score, which counts frames drawn and not frames shown: 150 on the CPU path
(llvmpipe), 1567 on the GPU path (`virgl (Apple M5)`). So the answer to the roadmap's
step 2 is yes: the resource number is enough, programs keep OpenGL, and the guest's work
for showing a window falls to almost nothing.

The host's cost in that table is the read-back of the whole window from the GPU into
memory for every frame. That is gone too, see "Frames stay on the GPU" below: with it the
text test costs the host 11% instead of 37%. (The glmark2 test stays near 40%, because the
program draws 1500 frames a second whatever is shown; that is the cost of its drawing.)

### Programs in the manager, and launcher apps

Decided (2026-12-07): this is part of Topwork, one product with two ways to use a virtual
machine, the desktop in a window or its programs in Mac windows.

- **The list.** The guest's runner answers `list` with name, command and icon name of
  every desktop entry, and `icon <name>` with the icon as a 256-pixel PNG (found in the
  icon themes by hand and read with GdkPixbuf, which needs no display and reads SVG). The
  VM's process fetches both when the machine starts and keeps them in the instance
  directory under `apps/` (`programs.tsv` and one PNG per program). Icons are fetched one
  at a time: asked for all at once, half were lost to the runner's listen queue.
- **The manager** shows a Programs section for machines with GPU acceleration: a grid of
  icons read from that folder, so it is there while the machine is stopped too. A click
  opens the program.
- **A stopped machine starts for the program.** `Topwork --apps <vm> open <command>` (and
  the manager's click) writes the request and starts the machine with `--programs`: the
  desktop's window is not shown, the request is taken when the process is up, and it
  tries the guest's runner every 2 s for up to 3 minutes. Measured on check2604: the
  calculator's window 6 s after the launch of a stopped machine. The machine then stays
  up after the last program's window closes; it is stopped from the manager or by
  quitting it. The manager's Show Window and a click on the Dock icon bring the desktop.
- **Launcher apps.** "Add to Applications" (context menu) and "Add All to Applications"
  write a small app per program into `~/Applications/Topwork`, named
  "Calculator (check2604)": an `Info.plist`, a shell script that calls
  `Topwork --apps <vm> open <command>` (it looks for Topwork where it was, then in
  `/Applications`), and the program's icon set with `NSWorkspace.setIcon`. Unsigned, which
  macOS accepts for an app made on the same Mac. Spotlight and Launchpad find them, and
  they can be kept in the Dock. `--apps <vm> launchers` does the same from a terminal.
- **Limit: the Dock.** The launcher only passes the request on (`LSUIElement`); the
  windows belong to the machine's process, so while a program runs the Dock shows the
  machine's icon, not the program's. A Dock icon per running program needs one Mac
  process per program that holds its windows, with the frames (IOSurfaces) handed over
  from the machine's process; that is a change of the structure and is left for later.
- **Checked** on check2604 with the screen locked: list and icons (25 programs, 25
  icons), a launcher opened with `open`, the machine started without its desktop window
  (AppKit's own list of windows: desktop not visible, Calculator visible, gone after
  close). **Not checked:** the manager's Programs section itself (nobody clicked it), the
  launchers in Spotlight and the Dock, the icons' look. While the screen was locked the
  window server listed windows at 0.9 of their size and kept a closed one listed, which
  looks like its open and close animations standing still; worth one look that a closed
  window really goes away.

### Files, notifications and sound for the programs

- **Launchers hold a program, not a script.** Files opened with an app arrive as an event
  that a shell script cannot take. `Sources/TopworkLauncher` is a small AppKit program
  (second target in `Package.swift`, signed in `Contents/Helpers/TopworkLauncher`); a copy
  of it is each launcher's executable. Its `Info.plist` names the machine and the command
  (`TopworkVM`, `TopworkCommand`, `TopworkApp`). It calls `Topwork --apps <vm> open …` or
  `openfiles <command> <file>…` and ends.
- **Open With.** The runner's `list` has a fourth column, the desktop entry's `MimeType`.
  The launcher's `CFBundleDocumentTypes` lists the Mac types for them
  (`UTType(mimeType:)`), rank `Alternate`, so the Finder offers "Text Editor (check2604)"
  under Open With and never makes it the default by itself. Launchers are registered with
  `LSRegisterURL`.
- **Where the file is opened.** A file inside a shared folder is opened in place
  (`VMConfig.guestPath`: `/mnt/host/…`), so saving writes to the Mac. Any other file is
  copied to `~/Topwork` in the guest (`put <size> <name>` to the runner; a taken name gets
  a number) and the copy is opened; what is saved there stays in the guest. Folders
  outside shared folders are not copied.
- **Notifications.** `wdnotify.py` runs on each session bus the programs use. Where nobody
  answers to `org.freedesktop.Notifications` (the private bus of a program) it is the
  service; where a desktop does (the user's bus with GNOME logged in, used by snaps) it
  listens with `busctl monitor` to `Notify` and to GTK's `AddNotification`. Each goes as a
  JSON line through a socket in the runtime directory to the runner, and on a kept
  connection (`events`) to the VM's process, which posts a Mac notification
  (`UNUserNotificationCenter`). While the desktop's window is on screen they are left to
  the desktop. No actions, no icons, no closing from the other side.
- **Sound.** Nothing had to change: with lingering, the user's PipeWire runs without a
  login and owns the virtio sound card; programs started by the runner find it through
  the runtime directory.
- **Checked** on check2604, screen locked: `open -a "Text Editor (check2604)"` with one
  file outside and one inside the shared folder, the machine stopped: window with both
  after 8 s. Notifications from all three forms arrive in the VM's process; the Mac
  refused to show them ("not allowed for this application") because nobody has answered
  the permission question for Topwork yet. `pw-play` started by the runner: stream on the
  virtio sink, card running. **Not checked:** hearing it, Open With in the Finder itself,
  a notification on screen, Firefox's notifications and sound.

### First test by a person, and what it changed

The user tried the programs on screen (2026-12-07): windows looked right and moved
smoothly, Firefox too. What was wrong, and the cause of each:

- **No typing.** `LinuxWindow.canBecomeKey` was `!styleMask.contains(.borderless)`.
  `.borderless` is the empty option set, which every set contains, so no Linux window
  could ever be the key window. All earlier keyboard checks had sent keys past AppKit.
  Now `contains(.titled)`; a window takes the keyboard when it is shown and when it is
  clicked. Checked with key events sent through `NSWindow.sendEvent` (`type <id> <Mac key
  code>` in the request file) and `wev` in the guest.
- **Black corners on menus and popups.** The windows were opaque. Now clear, so the
  rounded corners the program leaves transparent show what is behind. Not seen on screen.
- **Terminal did not open.** `gnome-terminal` is a messenger: the window belongs to a
  service the session bus starts. Under `dbus-run-session` that service had no
  `WAYLAND_DISPLAY` and died with the messenger. The runner now starts `dbus-daemon`
  itself for each program, with the compositor's socket name in its environment, and
  stops it when the compositor ends.
- **Settings did not open.** It refuses outside GNOME; the runner names the desktop.
- **Programs did not look like Ubuntu's** (seen in Terminal: Adwaita, not Yaru, other
  font and colours). Ubuntu's defaults are settings overrides that apply only when
  `XDG_CURRENT_DESKTOP` contains `ubuntu` (`gsettings get org.gnome.desktop.interface
  gtk-theme` gives Yaru with it, Adwaita without). The runner now sets what Ubuntu's
  session sets: `XDG_CURRENT_DESKTOP=ubuntu:GNOME`, `XDG_SESSION_DESKTOP`,
  `DESKTOP_SESSION`, `GNOME_SHELL_SESSION_MODE`, `XDG_DATA_DIRS` (with
  `/usr/share/ubuntu`), `XDG_CONFIG_DIRS`, `XDG_MENU_PREFIX`.
- **A snap typed in the terminal failed** ("cannot track application process"). A snap
  asks systemd for a scope over the session bus; the program's private bus has no
  systemd on it. The runner puts a folder first in `PATH`
  (`$XDG_RUNTIME_DIR/topwork-apps-snapbin`) with a wrapper for `snap` and for every name
  in `/snap/bin` that sets `DBUS_SESSION_BUS_ADDRESS` to the user's bus for that command
  only. Checked: `sh -c firefox` in a private-bus session opens Firefox. A script that
  calls `/snap/bin/…` by its full path goes past the wrappers. A program started from
  the terminal is a window of the terminal's session: it shows under the terminal's Dock
  icon and ends with it.
- **A session that never ended.** With the bus change, helpers the bus starts (portals,
  accessibility) connect to the compositor and keep it alive after the program's last
  window closed. The Mac side now ends a session 10 s after its last window closed.
- **Nothing to see while waiting.** A small panel in the middle of the screen
  (`LaunchNotice`): the program's icon, "Starting Ubuntu…" while the guest is not up,
  "Opening <program>…" until its first window. It says why when the guest never answers.
- **Two windows from one click.** Icons invite a double click; the manager ignores the
  second within 1.5 s.
- **Idle shutdown.** `programsIdleMinutes` in the settings (0, the default: never). A
  machine started for its programs shuts down that long after the last program closed;
  not while the desktop's window is on screen. The setting is read again every 20 s, so
  a change in the manager applies to a running machine. Checked with 1 minute.
- **Dock.** For now the machine's Dock icon takes the icon of the program whose window
  has the keyboard, and goes back when no program is left. One Dock icon per running
  program is still to do: it needs a Mac process per program that owns its windows.

### A Dock icon per program

Wanted: with several programs open, each has its own icon in the Dock. The Dock shows one
icon per Mac process, and the windows are in the machine's process. Two ways:

1. A Mac process per program that owns its windows. The frames are IOSurfaces made in
   the machine's process; they would be handed over by Mach port, which needs a Mach
   channel between two apps that launchd did not start (or the deprecated global
   IOSurface lookup). A large change of the structure, not checkable without a screen.
2. **Chosen:** the launcher app of the program stays running and is its Dock icon. The
   windows stay in the machine's process, which has no Dock icon while it shows only
   programs (activation policy `accessory`; `regular` again when the desktop's window is
   asked for). Nothing changes on the path of the frames.

How it works:

- Every program is opened through a launcher. The manager makes one on the spot in
  `<instance>/apps/launchers/<Program>.app` and opens it; those in
  `~/Applications/Topwork` are the same thing kept by the user. Both have the same bundle
  identifier, so the Mac treats them as one app.
- The launcher (`Sources/TopworkLauncher`) is a regular app without windows. On start it
  runs `Topwork --apps <vm> launch <its pid> <command> <file>…`. When it is clicked in the
  Dock or chosen with Command-Tab it posts `raise <pid>`; when it is told to quit it posts
  `quit <pid>` (the program's windows get a close request) and waits up to 8 s.
- The machine's process keeps the launcher's pid with each program's session, brings
  that program's windows forward on `raise`, and ends the launcher (SIGTERM) when the
  last session of its program has ended, when a launch is given up, and when the machine
  stops. A launcher also leaves by itself when the machine's process has gone.
- Requests are now one file each in `<instance>/apps-requests/` (`LinuxApps.post`): the
  single request file could lose one of two written at the same moment, which launchers
  make likely. The old file is still read, for the test verbs.
- The launcher's icon is a real icon file now (`icon.icns`, written by hand: a header and
  PNG entries `ic08` and `ic09`), drawn at 82 % of its square so it sits beside Mac icons,
  and the launcher sets the same picture on itself when it runs.

Two things found when the user tried it:

- **The icon stayed for about 10 s after the program closed.** That was the wait before
  a session without windows is ended. wdcomp reports the number of Wayland clients
  (`E`); when it drops while no window is left, the program's own process has gone and
  the session ends 0.3 s later. The 10 s remain for a program that closed its window but
  is still connected. Measured: 0.3 to 0.4 s for Calculator, Terminal, Text Editor,
  Characters.
- **Most programs opened twice.** `String.write(atomically: true)` puts its temporary
  file in the same folder under a visible name; the reader of `apps-requests/` took that
  file and then the renamed one. Requests are now written under a name that starts with
  a dot, which the reader skips, and renamed. (The second session also kept the Dock
  icon alive after the first had closed.)

- **The manager's Dock menu** (`applicationDockMenu`: right click, or click and hold, on
  Topwork's icon) has an Applications entry with the programs of the machines, to open
  one without the manager's window; with several machines, one submenu each. Not seen
  on screen.
- **The list is there at once.** The manager read a machine's programs when its detail
  first appeared and then every 3 s, so a newly selected machine showed none for a
  moment. They are read with the list of machines now. A running machine without a list
  yet shows "Loading the list of programs…" with a spinner.

The launcher's icon carries a badge in the lower right corner: the penguin of Topwork's
own icon on a disc in the icon's colours (`ProgramStore.drawBadge`, the same measures as
`scripts/make-icon.swift`), so a program of a virtual machine is told apart from a Mac
app in the Dock and the Finder. The manager's grid shows the icons without it.

What this does not give, compared with a process per program: the menu bar says
"Topwork VM" while a Linux window is in front; Mission Control and Command-` treat all
Linux windows as one app's; a click on a Linux window does not move its launcher to the
front of the Command-Tab order.

Checked on check2604 (screen locked, so nothing about focus): two programs opened as the
manager does, two launchers running; quit sent to one launcher closed its program's
window and the launcher left 10 s later; closing a program's window ended its launcher.
Not checked: the icons in the Dock, raise by click (the request arrives; whether the
windows come forward needs a screen), Command-Tab.

### Desktop and programs, switched while the machine runs

A running machine can show its desktop's window or put it away, any number of times.
Nothing changes in the guest: its desktop session runs either way. What changes is on the
Mac: the window, and whether the machine's process is in the Dock (`regular`) or not
(`accessory`).

- `AppDelegate.showDesktop` / `hideDesktop` in the machine's process, asked for by the
  requests `desktop` and `hidedesktop`, by "Hide Desktop" in its Virtual Machine menu,
  and by the close button of the desktop's window when the machine also shows programs
  or was started for them (`VMWindow.onCloseRequest`). On a machine used only as a
  desktop the close button shuts it down, as before.
- The manager knows which it is from a file, `<instance>/desktop-shown`, there while the
  window is shown. Its button reads "Show Desktop" or "Hide Desktop", the status line
  "Running, desktop hidden", and Topwork's Dock menu has the same entry per running
  machine.
- With the desktop away the machine counts as running for its programs: the idle
  shutdown applies if it is set, also to a machine that was started as a desktop.
- The two are views of one machine, not one set of windows: a program opened as a Mac
  window is not on the desktop, and one started on the desktop is not a Mac window.
  They share files, settings and services. A single-instance program open in one view
  may answer a second start in the other by using the first.

Checked on check2604: started as a desktop, hidden, a program opened, desktop shown,
hidden again, program closed; the window's visibility and the file followed each step
and the machine stayed up. Not checked: the close button, the buttons and menu entries
on screen.

## Frames stay on the GPU

Until 7 December 2026 every frame of the custom GPU's display was read from the GPU into
memory (`glReadPixels`), the pointer drawn over it with Core Graphics, and the result
given to the window as a `CGImage`, which Core Animation sent back to the GPU. Every
pointer movement did the same for the whole frame.

Now (`vg_copy_resource_to_surface`, `CustomGPU.copyScanoutToSurface`) the frame is copied
on the GPU, with `glBlitFramebuffer`, into an `IOSurface` bound as a rectangle texture
(`CGLTexImageIOSurface2D`), and the window's layer shows that surface. Three surfaces are
used in turn, so the one on screen is not drawn into. The surfaces are tagged sRGB. The
guest's pointer is a layer of its own above the frame (`GuestDisplayLayers`), placed from
the cursor commands; moving it costs no frame. The 2D mode (no acceleration) is unchanged.

Measured on the GNOME desktop of `check2604` at 2560x1600, glmark2 `shading` in a window,
60 frames a second: the VM process used 71% of a processor before and 36% after. The
Linux windows of the `--apps` spike use the same copy.

Checked without a screen: `kill -USR1` writes `frame.png` (the surface, copied to memory)
and now also `frame-view.png` (the view as AppKit draws it, with the pointer layer). The
desktop is the right way up with the right colours, and a pointer moved inside the guest
with a virtual mouse (uinput) appears where the guest says it is. **Not checked: how it
looks on a real screen**, in particular tearing, since nothing waits for the copy to
finish before Core Animation shows the surface. `TOPWORK_READBACK=1` in the VM process's
environment brings the old path back, and `TOPWORK_APPS_READBACK=1` does so for the
spike's windows.

**What works** (on `check2604`, Ubuntu 26.04, unless said otherwise):

- gnome-calculator, gnome-text-editor, Firefox (snap), weston-simple-egl, glmark2, on the
  GPU path; the first two also on the CPU path. Three programs at once, each with its own
  compositor and its own windows.
- Pop-ups as borderless child windows (the calculator's menu).
- Subsurfaces: Firefox draws its page and its interface in surfaces inside the window.
  They are layers in the Mac window, placed and stacked as wdcomp says (`S`), and the
  pointer goes to the one under it.
- Resizing from the Mac, both ways. This needed a change in wdcomp: GTK 4 takes a
  configured size as an upper bound and keeps the size it remembers when that is
  smaller, so windows could shrink and never grow. wdcomp now sends the `resizing` state
  with sizes that come from the shell and drops it 300 ms after the last one, as a
  desktop does when a drag ends. (The Mac side also asked for the wrong height before:
  it used the window's layout rectangle, which leaves out the title bar strip.)
- Clipboard, text, both ways: what the program copies becomes the Mac's clipboard (`Y`
  up); the Mac's clipboard is offered to the program when one of its windows becomes the
  key window (`Y` down). Checked with the text editor: pasted a string from `pbcopy`,
  then select all and copy gave the whole 447 kB document to `pbpaste`.
- Command is sent as Ctrl, so Command-C, -V, -S and so on do what a Mac user expects. A
  key pressed with Command goes to the Linux program and not to the app's menu, so
  Command-Q closes that program's window and does not shut the VM down.
- The pointer shape the program asks for (`R`, cursor-shape-v1) as the nearest Mac
  cursor.
- `--apps <vm> list`: the programs the desktop's menu would show, from the `.desktop`
  files (25 on this VM).

**How it was checked.** With the screen locked, so not by eye. `--apps <vm> dump` writes
for each window `app-<id>.png` (the pictures composed by hand) and `app-<id>-view.png`
(the view as AppKit draws it, layers included, which is what a screen would show apart
from the window frame). Input was scripted: `click`, `key`, `combo`, `scroll`, `resize`,
`offer`, `close` (see `LinuxAppSession.script`). `TOPWORK_APPS_DEBUG=1` logs every GPU
frame.

**Known gaps and things seen.**

- Not looked at on a screen: where pop-ups land, moving a window by the program's title
  bar (`V` is wired to `performDrag`), cursor shapes, real scrolling and typing, focus
  between windows, the look of the window frame around a GTK title bar.
- Keyboard: see "Keyboard layout" below. Input methods (Chinese, Japanese, Korean) are
  not handled. Clipboard is text only. No drag and drop.
- `es2gears_wayland` (libdecor) draws only a strip 43 pixels high on both paths; not
  looked into. Programs that expect the desktop to draw their title bar get none.
- Snaps need the user's own session bus (they ask systemd for a scope), so `wdrun.py`
  uses it for them and a private bus (`dbus-run-session`) for everything else. On the
  user's bus, with a GNOME session also running, the first start waits about 25 s for a
  portal that does not answer. What a guest with no GNOME session needs is still open.
- The program draws without a seat, so the user must be in the `render` group.
- Xwayland programs were not tried on the GPU path. On 24.04 (`check2404`, kernel 6.8)
  only the setup script, gnome-calculator and Firefox were run, on the GPU path; both
  drew correctly.
- The dmabuf code takes one-plane buffers only and trusts the client's size and format.
- The wdcomp changes are a patch in this repository (`spike/apps/wdcomp-gpu.patch`);
  nothing was pushed to Finestra.
- A build problem met on the way: `codesign --timestamp` needs Apple's server, and when
  it does not answer the bundle is left half signed and the VM process is killed at start
  ("Code Signature Invalid"). Running `make build` again fixes it.

**Answers so far to the roadmap's questions.**

- Resource number for every buffer: yes on the stock kernels of 26.04 (7.0) and 24.04
  (6.8), for GTK 4, Firefox and, on 26.04, plain EGL programs.
- Title bars: GNOME programs bring their own. The Mac window has a transparent, empty
  title bar and hidden buttons, so it keeps the Mac's shadow, corners and resize edges
  while the program's bar shows.
- Finding programs: the `.desktop` files give names and commands (`list`). Icons and the
  Dock are not done: every Linux window belongs to the VM's helper app.
- Session: see the gaps above.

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

**The guest password.** The user types it in the New sheet (or gives it to `--create` with
`--password-stdin`). The app computes its SHA-512 crypt hash (`PasswordHash.swift`, since
macOS's `crypt()` has no `$6$`), writes it to `guest-password-hash` (mode 0600) and puts it
in `seed.iso` with `type: hash`. The password itself is never written. Checked on Ubuntu
26.04: the hash equals `openssl passwd -6` with the same salt, `/etc/shadow` holds it, `su`
accepts the password and refuses a wrong one, and the seed does not contain the clear text.
A VM whose password the app generated keeps it in clear text in `guest-password` and in the
seed, as before.

## Open questions

| Question | Status |
| --- | --- |
| Clipboard under GNOME Wayland or only Xorg? | Works under Wayland, through Xwayland. See milestone 3 |
| Usable without GPU acceleration at Retina resolutions? | Partly answered. There is no acceleration: the device reports `-virgl`. Idle cost is under 1% host CPU. Smoothness under load is not judged yet. The macOS 27.2 SDK has no acceleration API for Linux guests; see the virtio-gpu prototype |
| Wayland or Xorg by default? | Wayland (`loginctl`), with Xwayland running |
| Does `VZVirtualMachineView` need the VM on the main queue? | No. In a one-off experiment (not in the repo) the VM was created with `VZVirtualMachine(configuration:queue:)` on a private queue and started from it; the view, attached on the main thread, showed the console of the copied Multipass instance. Input and resize were not tried that way. The PoC itself uses the main queue |
| Disk format and location of the `applevz` driver | ASIF on macOS 26+ (confirmed on 27.0), raw before (from the source). Stored under `/var/root/Library/Application Support/multipassd/applevz/vault/instances/<name>/`, not readable without root. See milestone 5 |
| Does Ubuntu 26.04 behave the same? | Yes, after two changes to the guest setup. See "Ubuntu 26.04" |

### Two programs with one name

Ubuntu 26.04 has two terminals installed, GNOME Terminal and Ptyxis (the default one,
`x-terminal-emulator` points to it), and both menu entries are named "Terminal". The
runner kept its list by name, so one of them replaced the other and Ptyxis was missing.
The list is now kept by the name of the desktop file. Of two entries with the same name,
the one whose file is named like it keeps the name and the other gets the last part of
its file's name added: "Terminal" (`org.gnome.Terminal`) and "Terminal (Ptyxis)"
(`org.gnome.Ptyxis`). The runner also leaves out what the desktop's menu leaves out:
entries with `Hidden`, with `OnlyShowIn`/`NotShowIn` that exclude `ubuntu:GNOME`, and
with a `TryExec` that is not installed. Ptyxis, though `DBusActivatable`, opens from its
`Exec` line in the program's own session.

### Opening a program does not raise the others

All Linux programs of a machine are windows of one process. Making that process the
active app brings its key window forward, and while a program was loading the key window
was still the one used last: opening Text Editor brought Terminal up with the notice.
The process is now activated only after the new window (or, for a Dock click, the
program's own window) has been made key, and not at all for the notice, which is a
floating panel. `NSRunningApplication.activate` without `ignoringOtherApps` is not an
alternative: macOS refuses it when another app is active, and the window opens behind.

### Program support from the app itself (0.4.0)

Until now a machine got its program support from `scripts/apps-setup.sh` in a clone of
the source. The app now carries that script, the two SSH helpers and `spike/apps/` in
`Contents/Resources/programs`, laid out as in the source, and runs it for the manager's
**Set Up Programs** button and for `Topwork --programs-setup <vm>`. Checked on a machine
created for it (`reltest`, 26.04 from the base image): list of 22 programs, Text Editor
opened. A new machine restarts once about 40 seconds after its first start; a setup cut
by that is tried again (three times, 20 seconds apart), and picks up where it was.
Still as before: it needs the Mac's SSH key in the guest, the Internet, and builds in
the guest. The place for this is the base image, so that new machines have it from the
start.

### Launchers "damaged" in 0.4.0

With the 0.4.0 build, macOS refused every launcher: "“Text Editor” is damaged and can’t be
opened". A launcher is a bundle made on the user's Mac around a copy of
`TopworkLauncher`, which carries Topwork's Developer ID signature. That signature says
nothing about the bundle's `Info.plist` and icon (`codesign -v`: "code has no resources
but signature indicates they must be present"). Builds for development are signed without
a timestamp and macOS let this pass; the release build, with a timestamp and notarized,
it did not. The app now signs each launcher ad hoc (`/usr/bin/codesign --force --sign -`,
part of macOS) after making it, which is valid for an app made on the same Mac. The
release was not tried with launchers before it went out; a release check has to open a
program from the built image.

### Found by a person after 0.4.1

- **A snap installed while a terminal is open did not start from it** (`snap-store`:
  "… is not a snap cgroup for tag snap.snap-store.snap-store"). The wrappers that send a
  snap to the user's bus were made only when a program started, so a snap installed
  later had none and ran on the program's private bus.
- **A program installed in Ubuntu did not appear on the Mac** until the machine was
  started again.
  Both: the runner now looks at the application folders and `/snap/bin` every three
  seconds; on a change it makes the wrappers again and sends `{"type": "programs"}` to
  the Mac, which asks for the list again. Checked by adding and removing a desktop file:
  26 programs, then 25, within seconds.
- **Firefox's menu (the three lines) was an empty, invisible window.** Firefox draws a
  menu into a subsurface that it makes before the menu's own surface, and the compositor
  announces each at its first picture: the subsurface and its picture reached the Mac
  before the popup they belong to, and were dropped (`subsurface 4 came before its
  window 5`). The Mac now keeps a subsurface whose window it does not know, and the last
  picture of a surface it does not know, and applies them when the window is announced.
  The menu is as tall as the window allows and scrolls, because the compositor keeps
  popups inside the window; on GNOME it may reach beyond.
- **Firefox was sluggish.** At that moment the guest had 66 MB of 3.3 GB free, no swap,
  and `kswapd` at work: a GNOME session was logged in on the desktop (gnome-shell and its
  helpers) besides Ptyxis, Files, Text Editor, snapd installing and Firefox. Not a fault
  of the display path; 4 GB is little for the desktop and the programs together.

### Where the guest's memory goes

Measured on `check2604` (26.04, 4096 MiB, kernel 7.3.0-10) right after a start for its
programs, with no program open. Logged for the optimization pass; nothing was changed.

- `MemTotal` is 3,462,896 kB of 4,194,304: the kernel reserves 833 MB at boot, of which
  512 MB is the crash kernel (`/sys/kernel/kexec_crash_size` = 536870912;
  `crashkernel=…4G-32G:512M…` on the command line, from `kdump-tools`, which is enabled).
- `free`: 1870 MB used, 472 free, 1511 available. No swap, no zram.
- By cgroup (`memory.current`, anonymous part in brackets): `user@1000.service` 2050 MB
  (1094), of which `session.slice` 1154 (779), `app.slice` 829 (281); `system.slice` 521
  (270).
- The GNOME session is there because automatic login is on in this machine
  (`/etc/gdm3/custom.conf`; not set by Topwork's files). Largest: gnome-shell 207 MB PSS
  (242 MB anonymous in its service), the desktop icons extension 63, mutter-x11-frames 50,
  Xwayland 42, four evolution processes about 130, two gjs services 57, ibus about 75.
- Topwork's part: `topwork-apps.service` 76 MB anonymous (wdrun.py 51 MB PSS, wdnotify.py
  24).
- When Firefox felt sluggish, earlier the same day: 66 MB free, 487 available, `kswapd`
  busy, with the desktop session, Ptyxis, Files, Text Editor, snapd installing and Firefox.
- Not measured: the same with automatic login off (only the login screen).

### SuperTuxKart: black ground in a race

Reported by Carlos: glitches in SuperTuxKart once a race starts. Reproduced with
`supertuxkart --no-start-screen --track=lighthouse --numkarts=4 --laps=1` as a program
window: the ground near the kart and other large areas were black, and `vm.log` filled
with `Offset out of bound: 0` from virglrenderer.

The message is from `vrend_resource_copy_fallback`, the copy between two textures that
reads the source back and uploads it, used when the host has no `glCopyImageSubData`
(Apple's OpenGL 4.1 has none) and a blit will not do, as for compressed textures, which
the game uses. Its bounds check, in virglrenderer since 2023, adds the box and all slices
to the offset: `slice_offset + width * height + cube_slice * slice_size > total_size`.
For a plain 2D texture `total_size` is one slice, so the check fails for every copy and
the copy is dropped. Hosts with `glCopyImageSubData` never get here, which is why it
went unnoticed. `patches/virglrenderer-0002-copy-fallback-bounds.patch` checks what the
uploads really read: one slice per cube face or plain texture, `depth` slices for 3D and
array textures. Worth sending upstream with the other changes.
After the fix the same race draws lit ground and scenery, and the message no longer
appears in `vm.log`. Carlos confirmed it on screen.

## Roadmap detail, moved from the README on 2026-12-07

The README now lists the roadmap in one line per item. The detail it held until then
follows unchanged, including the multipassd copy procedure and the configuration switches
for development.

### Roadmap (old README)

The list is in six parts: desktop integration, Linux programs as Mac windows, what cannot
be done today, what is worth trying later, further optimizations, and smaller gaps.

#### Next: desktop integration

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

#### Linux programs as Mac windows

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

#### Not feasible right now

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

#### To explore later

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

#### Further optimizations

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

#### Smaller gaps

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

### Booting a copy of a Multipass instance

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

`gpuAcceleration: true` (macOS 27; the default for VMs created in the manager there) shows the
guest on the app's own virtio-gpu device with OpenGL acceleration through virglrenderer, and
the guest display follows the window size. The guest must have been created with it, or have
the kernel parameter `video=Virtual-1:d`, so that it ignores the framework's display, which
stays attached because the framework only forwards keyboard and pointer when it is there.
`customGPU`, `customGPUOnly` and `customGPU3D` are developer switches for the same device:
second window, main window, and acceleration. `customGPUVulkan` offers the Vulkan features to a VM
that was created without the Vulkan option; its kernel is then yours to take care of.

#### Vulkan (experimental)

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


## USB pass-through

Status on 2026-12-07: implemented up to the first attach, which requires a USB device and
a person at the Mac.

- **Entitlement.** `com.apple.developer.accessory-access.usb` is the capability "Claim USB
  Accessory" of an App ID in the developer portal. It is available without a request and is
  granted by a Developer ID provisioning profile. The profile in use is "Topwork VM
  Developer ID" for the App ID `cl.brv.topwork`; it also grants
  `com.apple.developer.networking.vmnet`, which is unused. The profile is kept outside the
  repository (`PROFILE` in the Makefile).
- **Bundle identifiers.** The profile is valid for one identifier, and the process that
  attaches devices is the VM helper. The helper is therefore `cl.brv.topwork`, the manager
  `cl.brv.topwork.manager`, and launchers `cl.brv.topwork.launcher.<vm>-<program>`. macOS
  treats the helper as a new application: microphone and notification permissions are
  requested again.
- **Build.** With a profile and a Developer ID, the profile is embedded in the helper
  (`Contents/embedded.provisionprofile`) and the helper is signed with
  `Resources/entitlements-usb.plist`. Without a profile the helper is built as before and
  the USB menu is absent.
- **Implementation.** `USBPassthrough.swift`: an XHCI controller is added to the machine;
  devices are listed with `AAUSBAccessoryManager`, attached with `VZUSBPassthroughDevice`
  on `VZUSBController`, and shown in the USB menu of the VM process, ticked when attached.
  Scripted: the request `usb` lists the devices in `vm.log`, `usb <name>` attaches or
  detaches.
- **Verified.** The helper starts with the entitlement (an ad hoc signed build with it is
  killed at launch). The listener is registered without error. The guest has the
  controller (`lspci`: two Apple USB controllers; `lsusb`: buses 3 and 4). No USB device
  was connected to the Mac, so no device has been attached yet.
- **Open.** The first attach; the consent dialogue of macOS; behaviour while the helper has
  no Dock icon (the framework documentation requires an ordinary application); devices in
  use by macOS, such as a mounted USB stick.
- **Notarization.** A disk image built with the embedded profile and the USB entitlement
  was accepted by Apple on 2026-12-08 (not published). With that build a program was
  opened through its launcher and the USB device list was read.

## Linux programs as Mac windows on Ubuntu 24.04

Tested by script on `check2404` (24.04.5, kernel 6.8, GNOME 46, 8 GB) on 2026-12-08, with
the screen unattended. A test by a person is pending.

- **Setup.** `Topwork --programs-setup check2404` completes; 24 programs are listed.
- **Fault found: 25 seconds to the first window, and no Terminal.** The desktop portal
  requests `org.freedesktop.secrets` when it starts. The service is started as
  `gnome-keyring-daemon --start`, which hands over to the keyring daemon of the login
  session (`discover_other_daemon: 1`). That daemon answers on the bus of the user, so the
  name is never taken on the private bus of the program and the request ends after 25
  seconds. On 24.04, GTK programs wait for the portal before the first window, and
  `gnome-terminal-server` exceeded the activation timeout of `gnome-terminal`. On 26.04
  the same timeout occurred but delayed only the portal.
- **Correction.** The private bus is given a data directory, first in `XDG_DATA_DIRS`,
  with a replacement `org.freedesktop.secrets.service`. The replacement ends at once when
  a keyring daemon of the login session exists (`$XDG_RUNTIME_DIR/keyring/control`) and
  starts the keyring as before otherwise. Consequence: programs in this mode have no
  secret service while a desktop session is logged in, as before the correction.
- **Result on 24.04.** Calculator, Text Editor, Terminal, Files, Settings and Firefox are
  displayed within about one second (Firefox two) and are drawn correctly with the Yaru
  theme. Text typed by script appears in Text Editor. The menu of Text Editor is displayed
  as a popup.
- **Result on 26.04.** Text Editor, Terminal, Ptyxis and Settings are displayed within
  one second; the portal timeout no longer occurs.
- **Not tested on 24.04.** Use by a person, snaps from a terminal, notifications, sound,
  opening files from the Finder, launchers in the Dock.

## Program support in the base image

Since base image version 2 (`<release>-desktop-base-2.raw`), program support is installed
while the base image is built. `Set Up Programs` remains for virtual machines created from
an earlier base image.

- **Base image.** `guest/template-user-data.yaml` writes `wdrun.py`, `wdnotify.py`,
  `wdcomp-gpu.patch` and `spike/apps/install-base.sh` to `/usr/local/lib/topwork-apps` and
  runs the script. The script installs the build packages, builds `wdcomp` from Finestra at
  the pinned commit with the patch, and enables `/etc/systemd/user/topwork-apps.service`
  for all users (`systemctl --global enable`). The unit has `ConditionGroup=render`.
- **Virtual machine.** `guest/user-data.yaml` adds the user `ubuntu` to the group `render`
  and enables lingering, so the service is started at boot without a login.
- **Order of the build.** Program support is built before the desktop is installed. With
  the reverse order, the build failed on Ubuntu 24.04: after the desktop install, host
  names were no longer resolved in the same boot ("Temporary failure resolving
  'ports.ubuntu.com'"). The desktop is installed from `runcmd` for this reason, and no
  longer from `packages`.
- **Failure of the program support build.** The result is written to the serial console
  (`TOPWORK-PROGRAMS-OK` or `TOPWORK-PROGRAMS-FAILED` with the last 20 lines of the log).
  A failure fails the base image build, so that no base image without program support
  is kept.
- **Earlier base images.** After a base image is built, base images of the same release
  with a lower version number are deleted from the cache. Disks created from them are
  independent copies.
- **Precedence.** A unit installed by `install.sh` in `~/.config/systemd/user` takes
  precedence over the unit of the base image. `Set Up Programs` therefore also serves as
  the update path for the runner.
- **Open.** The runner in the base image is as old as the base image. A virtual machine
  does not receive a newer `wdrun.py` when Topwork is updated. A version check through the
  guest channel is a possible solution.
- **Open, requested by Carlos on 2026-12-08, deferred.** Password keyring for Linux
  programs while a desktop session is logged in (see the section on Ubuntu 24.04).

Measured on 2026-12-08 with the final build order, both base images built at the same
time: Ubuntu 26.04 (`base26b`) 379 s, Calculator displayed 30 s after the base image was
ready; Ubuntu 24.04 (`base24`) 382 s, list of 24 programs answered 2 min 24 s after the
base image was ready (first boot), Calculator displayed after the restart of the first
boot, service active, user in `render`.

Measured before, with the first build order, Ubuntu 26.04 (`base26`): base image built in
381 s, 7.4 GB on disk. The list of 22 programs was answered 27 s after the base image was ready. Text
Editor was displayed 1 s after the request. After the restart of the first boot the service
was active from `/etc/systemd/user`, Calculator was displayed, lingering was enabled and
the user was in `render`.

## Stabilization for 1.0 beta (2026-12-08)

The work plan is in `Docs/1.0-beta-plan.md`. This section records what was changed for it
and how each change was verified.

### File locations and names

- `spike/apps/` is now `guest/programs/`: `programs-runner.py` (formerly `wdrun.py`),
  `programs-notify.py` (formerly `wdnotify.py`), `install.sh`, `install-base.sh`,
  `wdcomp-gpu.patch`. `scripts/apps-setup.sh` is now `scripts/programs-setup.sh`. In the
  app bundle the files are in `Contents/Resources/guest/programs` and
  `Contents/Resources/scripts`.
- Guest files `multipass-desktop-*` are now `topwork-*`, including the installed paths
  (`/usr/local/bin/topwork-agent`, `/run/topwork-agent`, `/etc/topwork/scale`). Virtual
  machines created earlier keep the former names; the app does not depend on them.
- The names `/usr/local/lib/topwork-apps` and `topwork-apps.service` are unchanged.
- Earlier sections of this file use the former names.

### Program support update from the app

- The runner answers two new requests on vsock port 5003. `version` returns a SHA-256 over
  the five files of `guest/programs` as installed. `update <size>` receives a tar archive
  of the five files and runs the installer in a transient unit (`systemd-run --user`):
  `sudo -n sh install-base.sh` for an installation in `/usr/local/lib`, `sh install.sh`
  for an installation in the home directory. The answer is `busy` while a program is open.
- `install-base.sh` builds the compositor only when the pinned commit or the patch differs
  from `built-from`, copies the files, and restarts the service of logged-in users.
- The app compares the version once after each start of a virtual machine
  (`LinuxApps.updateProgramSupport`) and sends the update when it differs and no program
  is open. The result is judged by the version that the restarted runner reports.
- A runner from 0.4.1 or earlier does not know `version` and is left unchanged; Set Up
  Programs replaces it.
- Verified on `base26` and `base24`: a line was appended to the installed
  `programs-notify.py`; after the next start the log shows "program support updated"
  within 4 s, and the file is restored. On `base26`, `built-from` was also overwritten;
  the compositor was built again (new file time) and Calculator opened afterwards.

### Shutdown detection

- Cause of the 90 second case, as recorded earlier: Ubuntu completes its shutdown, and the
  virtual machine does not report the stop. The case was not reproduced.
- Change: `guest/topwork-halting.py` is installed in `/usr/lib/systemd/system-shutdown`.
  systemd runs it as the last step of a power-off, after file systems are unmounted or
  read-only. It connects to vsock port 5000 and sends `halting`. The app then waits
  `VMWindow.stopAfterHalting` (4 s) and stops the virtual machine if it still runs.
- Verified on a new 26.04 virtual machine: "the guest is powering off" is logged in the
  same second as the stop, 4 s after the request. The faulty case itself was not produced,
  so the forced stop after the notice is untested.
- The change applies to virtual machines created from now on (the file is part of the
  seed), and to earlier ones after `guest/install-agent.sh`.

### USB pass-through as an experimental option

- New setting `usbPassthrough` in `config.json`, default off. The USB controller and the
  USB menu exist only when it is on. The manager shows the toggle "USB pass-through
  (experimental)" when the helper app carries the provisioning profile and macOS is 27.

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
- Not verified: no hang was produced. The crash message was not viewed on screen.

### Keyboard

- Verified in a program, which the earlier check with `wev` did not cover: a terminal
  window running `cat > /tmp/k.txt`, keys sent through AppKit (`type`). With
  `com.apple.keylayout.Spanish-ISO`: dead acute (key 39), `a`, `ñ` (key 41), dead acute,
  `e`. With `com.apple.keylayout.LatinAmerican`: dead acute (key 33) and the same letters.
  The file contains `áñé` twice (UTF-8 checked with `od`).
- Not verified: typing on the physical keyboard, the layout change from the menu bar,
  input methods that compose text.

### Regression suite

- Result on 2026-12-08: all nine checks passed on Ubuntu 24.04 and 26.04, shutdown in 4 s
  on both.

- `make test` runs `scripts/test.sh` for `resolute` and `noble`: create, boot, agent ping,
  program list, program launch, shared folder in both directions, port forward, shutdown.
  A passed run moves its virtual machine to the Trash; a failed run keeps it.
