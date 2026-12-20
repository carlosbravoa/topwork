# Topwork

Topwork is a macOS application for running Ubuntu virtual machines on Apple Silicon. It is
built on Apple's Virtualization framework. A virtual machine is used in one of two modes,
and a running virtual machine can be switched between them at any time:

- **Full-desktop mode.** The complete GNOME desktop of Ubuntu is displayed in a window.
  Linux apps can also be opened as Mac windows.
- **Apps-only mode.** Each Linux app is displayed in its own Mac windows, with its own
  icon in the Dock. The Ubuntu desktop has no window; the graphical apps of Ubuntu
  run as in Full-desktop mode.

On macOS 27, graphics in both modes are rendered by the GPU of the Mac.

![Linux apps as Mac windows: Ptyxis with fastfetch, GNOME Text Editor and Files next to the About window of the Mac, with their icons in the Dock](Docs/programs.png)

*Linux apps of an Ubuntu 26.04 virtual machine as Mac windows: Ptyxis, Text Editor and
Files. The Dock icons of Linux apps are marked with a penguin badge.*

![Ubuntu 26.04 desktop in a Topwork window: a terminal with fastfetch, glxinfo and vulkaninfo, and vkcube](Docs/screenshot.png)

*The desktop of an Ubuntu 26.04 virtual machine created with the Vulkan option.*

## Requirements

| Item | Requirement |
| --- | --- |
| Mac | Apple Silicon |
| macOS | 14 or later; 27 for GPU acceleration and for Linux apps as Mac windows |
| Guest | Ubuntu 24.04 LTS or 26.04 LTS (arm64), installed by Topwork |
| Network | Internet access for the first virtual machine of each Ubuntu release |

## Installation

1. Download `Topwork.dmg` from the
   [latest release](https://github.com/carlosbravoa/topwork/releases/latest).
2. Open the disk image and drag Topwork to Applications.
3. Open Topwork. The application is signed with a Developer ID and notarized by Apple.

All required libraries are included in the application bundle. Ubuntu images are downloaded
when the first virtual machine of a release is created.

## Virtual machines

Virtual machines are created and managed in the Topwork manager window. Each virtual
machine is run in a separate process, so the manager can be closed while virtual machines
are running. The functions of the manager are listed below.

| Function | Description |
| --- | --- |
| New (+) | Name, Ubuntu release, password, CPUs, memory, disk size, Retina display, GPU acceleration, Vulkan and the sharing with the Mac are selected. |
| Start in Full-desktop Mode, Start in Apps-only Mode, Shut Down | The virtual machine is started in one of the two modes. A virtual machine without GPU acceleration has one button, Start. The status reads "Starting…" until Ubuntu answers, then "Ready, Full-desktop mode" or "Ready, Apps-only mode". A shutdown is requested from Ubuntu. If Ubuntu has not stopped after 90 seconds, the virtual machine is stopped by force. |
| Switch to Full-desktop Mode, Switch to Apps-only Mode | The mode of a running virtual machine is changed: the desktop window is opened or closed. Linux apps stay open as Mac windows in both modes. |
| Apps | The Linux apps of the virtual machine are listed and opened. See [Apps-only mode](#apps-only-mode-linux-apps-as-mac-windows). |
| Resources | CPUs, memory and disk size. Changes are applied at the next start. The disk can only be enlarged. |
| Sharing with the Mac | Selects what of the Mac is available in Ubuntu under `/mnt/host` and `~/Host`: nothing, selected folders, or the Mac user folders (Desktop, Documents, Downloads, Pictures, Music, Movies). Each selected folder and the set of Mac user folders are read-write or read-only. Changes are applied at the next start. |
| Port Forwarding | A port of Ubuntu is made reachable on the Mac. See [Port forwarding](#port-forwarding). |
| Access | The Ubuntu user is `ubuntu`. A chosen password is stored only as a hash. A generated password is stored in the file `guest-password` and can be copied to the clipboard. |
| Delete | The files of the virtual machine are moved to the Trash. |

### Creation time

The first virtual machine of an Ubuntu release requires 8 to 15 minutes. During this time
the Ubuntu cloud image is downloaded (600 to 900 MB, checksum verified) and the desktop and
app support are installed into a base image. Later virtual machines of the same release are created as
copies of the base image and reach the login screen in about 30 seconds. Base images are
stored in `~/Library/Caches/Topwork`. For a base image of 30 days or older, the New sheet
offers "Build a new base image first", so that new virtual machines start with current
packages.

A base image contains compressed swap in memory (zram). In Apps-only mode the login
screen of Ubuntu is stopped, which saves about 900 MB;
Switch to Full-desktop Mode starts it again.

### Files, sound and clock

- **Files.** Files and folders dropped on the desktop window are copied to the Downloads
  folder of Ubuntu. The command `Topwork --send <vm> <file>…` has the same effect. A user
  must be logged in to Ubuntu.
- **Sound.** Audio output of Ubuntu is played by the Mac. The microphone of the Mac is
  available to Ubuntu after permission is granted in macOS, and can be disabled for each
  virtual machine.
- **Clock.** The clock of Ubuntu is corrected after a pause and after the Mac wakes from
  sleep.

## Use by scripts and coding agents

Topwork has command-line verbs and an MCP server (Model Context Protocol). They are
intended for scripts and for coding agents that build, run and inspect software for
Ubuntu on the Mac: commands are run in Ubuntu, Linux programs are opened as Mac windows,
and a picture of a window is returned. Both use the same functions of the binary
`Topwork.app/Contents/MacOS/Topwork`. Commands in Ubuntu require GPU acceleration for the
virtual machine and macOS 27.

### MCP server

`Topwork --mcp` is an MCP server on standard input and output. It is registered in
Claude Code with:

```bash
claude mcp add topwork -- /Applications/Topwork.app/Contents/MacOS/Topwork --mcp
```

In the Claude app for the Mac, the configuration file is opened with Settings > Developer >
Edit Config. The entry below is added to it, and the app is restarted. Other MCP clients
take the same entry:

```json
{ "mcpServers": { "topwork": { "command": "/Applications/Topwork.app/Contents/MacOS/Topwork", "args": ["--mcp"] } } }
```

| Tool | Function |
| --- | --- |
| `list_vms` | Virtual machines with state, mode and shared folders |
| `create_vm` | A new virtual machine, started in Apps-only mode, with one shared folder or none |
| `start_vm`, `stop_vm` | Start in Apps-only or Full-desktop mode and wait until Ubuntu is ready; shut down |
| `run_command` | A bash command in Ubuntu: exit status, output, error output |
| `open_app` | A Linux program as a Mac window; returns the new windows |
| `list_windows`, `screenshot` | The open Linux windows; a picture of one window or of the desktop |
| `forward_port` | A port of Ubuntu at `localhost` on the Mac |

A virtual machine is deleted in the manager only. A virtual machine created by
`create_vm` sees the one folder named in the request, or none.

The skill [skills/topwork/SKILL.md](skills/topwork/SKILL.md) describes the sequence of
work and the rules for an agent. For Claude Code it is copied to
`~/.claude/skills/topwork/`.

### Command line

| Command | Result |
| --- | --- |
| `Topwork --list` | The virtual machines as JSON |
| `Topwork --start <vm> [--desktop]` | Starts and waits until Ubuntu is ready |
| `Topwork --stop <vm>` | Shuts down |
| `Topwork --exec <vm> [--cwd=<folder>] [--timeout=<seconds>] -- <command>` | Runs a command in Ubuntu with its output, error output and exit status (124 after the timeout) |
| `Topwork --windows <vm>` | The open Linux windows as JSON |
| `Topwork --screenshot <vm> <png> [window id]` | A picture of a window, or of the desktop |

## Apps-only mode: Linux apps as Mac windows

Apps-only mode is used to work with Linux apps beside Mac applications without the window
of the Ubuntu desktop. It was introduced in version 0.4.0 and requires version 0.4.1 or later, GPU
acceleration and macOS 27.

### Use

- **Opening an app.** Apps are opened from the Apps list of the manager, from
  the Dock menu of Topwork (apps of the running virtual machines), or from a launcher. A stopped virtual machine is started
  in Apps-only mode and is kept running for subsequent apps. An idle timeout
  can be set under "Shut down when no app is open"; the default is Never.
- **Dock.** Each open app has a Dock icon marked with a penguin badge.
- **Launchers.** "Show the apps in the Applications folder of the Mac" is a setting of each
  virtual machine and is off by default. When it is on, every app of the virtual machine has a
  launcher application in `~/Applications/Topwork`. "Add to Applications" in the context
  menu of an app creates the launcher of that app only. Launchers are found by Spotlight and Launchpad. A launcher belongs to
  one virtual machine and carries its name, for example "Text Editor (work)"; opening it
  starts that virtual machine.
- **Open With.** "Offer the apps under Open With in the Finder" is a setting of each
  virtual machine and is off by default. When it is on, the Finder offers the Linux apps
  for their file types. The file is opened in that virtual machine, which is started if it
  is stopped.
- **Keyboard.** The keyboard layout of the Mac is applied to Linux apps, including
  after a change of input source. In the desktop window, the keyboard setting of Ubuntu
  applies instead.
- **Clipboard and notifications.** Text can be copied between Mac and Linux apps.
  Notifications of Linux apps are shown as Mac notifications after notifications are
  allowed for Topwork in System Settings.
- **Administrator requests.** A request of a Linux app for administrator rights (for
  example an installation from App Center) is shown as a dialogue on the Mac. The dialogue
  asks for the password of the Ubuntu user, which Ubuntu checks. Requests of apps
  inside the desktop window are shown in the same dialogue.
- **Links, files and printing.** A link opened in a Linux app opens in the browser of
  Ubuntu as a Mac window. The dialogues of Ubuntu for opening and saving files and for
  printing are shown as Mac windows. Requests for the camera, a screenshot, screen sharing
  and the location are refused in Linux apps opened as Mac windows.
- **Passwords.** A keyring is available to Linux apps for stored passwords. It is
  unlocked without a password prompt and is separate from the keyring of the desktop
  session. Its content is protected by the file permissions of the Ubuntu user.
- **Installed apps.** Apps installed or removed in Ubuntu are added to or removed
  from the list within a few seconds. Snap packages are supported, including when started
  from a Linux terminal.

### Setup

App support is part of the base image. A virtual machine created with this version of
Topwork lists its apps after its first start, without further steps. When Topwork is
updated, the app support of such a virtual machine is compared with the files of
Topwork at each start and replaced when it differs, unless an app is open.

A virtual machine created with Topwork 0.4.1 or earlier receives app support through
**Set Up Apps** in the manager, or through the command `Topwork --programs-setup <vm>`,
while it is running. This setup requires an SSH key of the Mac in `~/.ssh` that existed
when the virtual machine was created, and Internet access. It takes a few minutes.

### Design

A headless Wayland compositor is run in Ubuntu for each app: `wdcomp` from
[Finestra](https://github.com/carlosbravoa/finestra), with the patch in
`guest/programs/wdcomp-gpu.patch`. Each Linux window is displayed in an `NSWindow`. Window
contents are passed as virtio-gpu resource numbers and are displayed from the GPU without a
copy, so OpenGL remains available to apps. A service in Ubuntu
(`guest/programs/programs-runner.py`) is used to list and start apps and to forward
notifications.

## Port forwarding

Port forwarding is used to reach a server in Ubuntu from the Mac, for example a web
application under development. A forwarded port consists of a port on the Mac and a port in
Ubuntu. Changes are applied immediately, also while the virtual machine is running.

- Servers that listen only on `localhost` in Ubuntu are reachable.
- By default, connections are accepted from the Mac only. With "Let other computers on the
  network connect", connections are accepted on all addresses of the Mac.
- Ports below 1024 on the Mac require that option.
- Only TCP is supported.

From a terminal: `Topwork --forward <vm> <ubuntu port> [mac port]`.

## Graphics acceleration

With GPU acceleration, the virtual machine is given a virtio-gpu device implemented by
Topwork. Rendering commands are translated by virglrenderer and executed by the GPU of the
Mac.

| API | Version | Notes |
| --- | --- | --- |
| OpenGL | 4.1 core and compatibility | The limit of OpenGL on macOS. Apps that require 4.2 or later, such as Blender, cannot be run. |
| OpenGL ES | 3.0 | |
| Vulkan | 1.4, experimental | Selected when the virtual machine is created. Ubuntu 26.04 only. A kernel from `resolute-proposed` is installed, because Linux 7.2 or later is required. Tested with `vulkaninfo` and `vkcube` only. |

## Command line

The commands below are options of the executable `Topwork.app/Contents/MacOS/Topwork`.

| Command | Effect |
| --- | --- |
| `--create <name> [--release=noble\|resolute] [--vulkan] [--password-stdin] [folder]` | A virtual machine is created and started. Without `--password-stdin`, a password is generated. |
| `--send <name> <file>…` | Files are copied to the Downloads folder of Ubuntu. |
| `--forward <name> <ubuntu port> [mac port]` | A port is forwarded. |
| `--programs-setup <name>` | App support is installed in a running virtual machine. |
| `--apps <name> list` | The Linux apps of a running virtual machine are listed. |
| `--apps <name> start <program name>` | An app is opened. The virtual machine is started if required. |
| `--apps <name> desktop\|hidedesktop` | The desktop window is shown or hidden. |
| `--apps <name> applications on\|off` | The launchers of all apps in `~/Applications/Topwork` are switched on or off. |
| `--apps <name> openwith on\|off` | The apps under Open With in the Finder are switched on or off. |
| `--snapshot manager\|new\|<name> <png>` | A manager screen is rendered to a file. |

## Files of a virtual machine

Each virtual machine is stored in `~/Library/Application Support/Topwork/<name>/`.

| File | Content |
| --- | --- |
| `config.json` | Settings |
| `disk.raw` | Disk image, sparse |
| `efivars`, `machine-id` | EFI variable store and machine identifier |
| `seed.iso` | cloud-init seed |
| `guest-password-hash` or `guest-password` | Password hash, or the generated password in clear text |
| `apps/` | App list, icons and launchers |
| `vm.pid`, `vm.log` | Process identifier and log of the running virtual machine |

The main keys of `config.json`:

```json
{
  "cpus": 4,
  "memoryMiB": 8192,
  "diskGiB": 40,
  "release": "resolute",
  "sharing": "folders",
  "sharedFolders": ["~/Projects", "~/Reference"],
  "readOnlyFolders": ["~/Reference"],
  "portForwards": [{ "hostPort": 8080, "guestPort": 80, "anyAddress": false }],
  "retina": true,
  "gpuAcceleration": true,
  "vulkan": false,
  "microphone": true,
  "programsIdleMinutes": 0,
  "appsInApplications": false,
  "appsInOpenWith": false
}
```

`diskGiB`, `release`, `retina` and `vulkan` are applied only when the virtual machine is
created.

## Building from source

Requirements:

- Swift from the Command Line Tools (`xcode-select --install`). Xcode is optional.
- `brew install libepoxy meson ninja pkgconf vulkan-headers vulkan-loader molten-vk`

The first build downloads virglrenderer, applies the patches in `patches/` and builds it
into `vendor/`.

```sh
make build      # build/Topwork.app, signed with a Developer ID if available, otherwise ad hoc
make open       # build and open the manager
make test       # regression test on Ubuntu 26.04 and 24.04 (creates and removes virtual machines)
make dist       # build/Topwork.dmg
make notarize   # disk image notarized by Apple (requires stored notarytool credentials)
make ssh INSTANCE=<name>   # shell in a running virtual machine
```

## Source layout

| Path | Content |
| --- | --- |
| `Sources/Topwork/` | The application: manager, virtual machine process, virtio-gpu device, Linux apps as Mac windows |
| `Sources/TopworkLauncher/` | The launcher application used as the Dock icon of a Linux app |
| `Sources/CVirgl/` | C layer between the virtio-gpu device, virglrenderer and OpenGL on macOS |
| `guest/` | cloud-init template and the guest agent installed in Ubuntu |
| `guest/programs/` | App support installed in Ubuntu: service, notification forwarder, `wdcomp` patch |
| `patches/` | Changes to virglrenderer required on macOS |
| `scripts/` | Build and maintenance scripts |
| `NOTES.md` | Engineering notes: measurements, findings and test records |

## Tested configurations

All tests were performed on one Mac.

| Item | Tested |
| --- | --- |
| Mac | Apple M5, 16 GB memory, macOS 27.0 |
| Guests | Ubuntu 24.04.5 (kernel 6.8, GNOME 46) and Ubuntu 26.04.1 (kernel 7.0, GNOME 50) |
| OpenGL | glmark2, Firefox with WebGL 2, GTK 4 apps, SuperTuxKart, Stellarium; 7,334 of 9,196 piglit tests for OpenGL 3.0 to 4.1 pass |
| Linux apps as Mac windows | Ubuntu 26.04, by a person: Ptyxis, Text Editor, Files, Firefox, SuperTuxKart, with a US keyboard layout. Ubuntu 24.04, by script: Calculator, Text Editor, Terminal, Files, Settings and Firefox opened, text typed, a menu opened |
| Build | Swift 6.4.2, Command Line Tools without Xcode |

## Known limitations

- Other Macs and other macOS versions are untested. The notarized disk image has been
  opened only on the Mac that built it.
- Linux apps as Mac windows: on Ubuntu 24.04 the mode was tested by script only. All Linux windows of a virtual
  machine belong to one macOS process, so the menu bar shows "Topwork VM" and Mission
  Control groups them. Drag and drop between Mac and Linux windows and input methods that
  compose text are unsupported. Keyboard layouts other than US, opening files from the
  Finder and notifications were tested by script only.
- Menus of a Linux app are limited to the area of its window. A long menu, such as
  the Firefox menu in a small window, is shortened and scrolls.
- Virtual machines created with Topwork 0.4.2 or earlier keep the crash-dump reservation
  of Ubuntu 26.04 (512 MB) and keep the login screen running while only apps are used.
- Virtual machines created with Topwork 0.4.1 or earlier: a virtual machine that has shut
  down is occasionally detected as stopped only after 90 seconds.
- GPU commands of the guest are executed inside the Topwork process. This is not a security
  boundary.

## Roadmap

1. Each Linux app presented to macOS as a separate application.
2. Drag and drop between Mac and Linux windows.
3. USB pass-through (`VZUSBPassthroughDevice`): available as an experimental option of a
   virtual machine. A device is assigned in the menu bar item "Virtual Machine
   Accessories" of macOS with "Use with Topwork VM"; confirmed with one USB stick.
4. Rendering in a separate process, to contain faults of OpenGL on macOS.
5. Contribution of the virglrenderer patches upstream, after the first stable release.

## Licence

Topwork is free software under the [GNU General Public License, version 3](LICENSE), and is
provided without warranty.

The application bundle contains virglrenderer and libepoxy (MIT) and MoltenVK (Apache 2.0);
see [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md).

Topwork is an independent project and is not affiliated with or endorsed by Canonical or
Apple. Ubuntu is a trademark of Canonical Ltd. Mac and macOS are trademarks of Apple Inc.
