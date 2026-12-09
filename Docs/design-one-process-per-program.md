# Design proposal: one macOS process per Linux program

This document describes how each Linux program can be presented to macOS as a separate
application, and recommends when to implement it. It covers the present structure, the
proposed structure, the work packages, the risks and the recommendation. It belongs to
item 9 of [1.0-beta-plan.md](1.0-beta-plan.md).

## Present structure

- The process of a virtual machine (`TopworkVM.app`) contains the virtual machine, the
  virtio-gpu device with virglrenderer, and every `NSWindow` of every Linux program.
- A launcher app exists for each Linux program. The launcher process provides the Dock
  icon, receives files from the Finder, and sends the requests `launch`, `raise` and
  `quit` to the process of the virtual machine through files in the instance directory.
- Consequences for the user: the menu bar shows "Topwork VM" for every Linux program;
  Mission Control and Command-` treat all Linux windows of a virtual machine as one
  application; a click on a Dock icon raises windows through a request instead of
  through macOS.

## Proposed structure

The launcher process owns the windows of its program. The process of the virtual machine
keeps the virtual machine and the GPU device.

| Part | Process of the virtual machine | Launcher process |
| --- | --- | --- |
| Virtual machine, GPU device, virglrenderer | Yes | No |
| Connection to the compositor of the program (vsock) | Yes | No |
| `NSWindow`, menus, title, resize, close | No | Yes |
| Display of frames | Sends `IOSurface` handles | Sets the `IOSurface` as layer contents |
| Keyboard, pointer, clipboard, drag and drop | Forwards to the compositor | Captures and sends |

The two processes are connected by one XPC connection (or a Unix domain socket with Mach
port transfer) per program. Frames are passed as `IOSurface` references
(`IOSurfaceCreateXPCObject`), so that no pixel data is copied. Window and input messages
use the same message set that `LinuxAppSession` exchanges with the compositor today.

## Work packages

1. **Window code as a library.** `LinuxWindow`, `LinuxSurfaceView`, popup handling,
   keymap and clipboard code are moved from `AppWindows.swift` into a module that both
   executables link.
2. **Protocol between the processes.** Messages for window creation, title, size, frames,
   popups, cursor, input, clipboard and close. The process of the virtual machine
   translates between this protocol and the compositor protocol.
3. **Frame transfer.** Each frame is an `IOSurface` that the GPU device already produces.
   The reference is sent once per surface and reused; a message announces each new frame.
4. **Launcher executable.** The launcher grows from a request sender into the window
   owner. Its code is kept in `Topwork.app` and each launcher bundle starts it, so that
   an update of Topwork updates all launchers.
5. **Life cycle.** Start order, a crash of either process, a virtual machine that shuts
   down, several windows of one program, programs started from a Linux terminal (these
   have no launcher today).
6. **Tests.** The request file used by the scripts (`dump`, `click`, `type`) is moved to
   the launcher process. The regression suite is extended to cover it.

## Risks

- **Input latency and frame pacing.** One more process boundary is added to each frame
  and each event. The display link and the acknowledgement of frames have to be designed
  across the boundary.
- **Regression of working behaviour.** Window activation, popups of Firefox, the keyboard
  layout and the clipboard were corrected over several iterations in the present
  structure. Each has to be verified again.
- **Programs without a launcher.** A program started from a Linux terminal needs a
  generic launcher process that is created on demand.
- **Size.** `AppWindows.swift` has about 1,650 lines; most of them are affected.

## Recommendation

The change is implemented after 1.0. In 1.0 the present structure is kept, and the menu
bar name and the grouping in Mission Control are listed as known limitations.

Reasons: the change affects the code that was stabilized for 1.0, its benefit is
presentation and not function, and the separate renderer process planned after 1.0
requires the same kind of protocol and frame transfer. Both changes are designed
together, so that the process of the virtual machine, the renderer and the launchers use
one mechanism for frames.

A decision by Carlos is required only if the change is wanted in 1.0.
