---
name: topwork
description: Build, run and look at software for Ubuntu or Linux on an Apple Silicon Mac with Topwork. Use when a task needs a real Linux system on this Mac - compiling or testing for Linux, installing apt or snap packages, running a Linux-only tool, or checking what a graphical Linux program (GTK, Qt, a browser) shows - and the Topwork MCP tools (list_vms, run_command, open_app, screenshot) or the Topwork command line are available.
---

# Topwork

Topwork runs Ubuntu virtual machines on Apple Silicon Macs. An agent uses it to work in a
real Ubuntu: shell commands are run in the virtual machine, graphical Linux programs open
as Mac windows, and a picture of a window is returned for inspection.

The functions are available as MCP tools (server `topwork`) and as command-line verbs of
the same binary. The MCP tools are preferred when they are present.

## Sequence of work

1. `list_vms` shows the virtual machines, their state and their shared folders.
2. Choose a virtual machine that shares the project folder. Its `shared_folders` give the
   path of the folder in Ubuntu, `/mnt/host` for a single shared folder. Files written
   there by the Mac are visible in Ubuntu at once, and the reverse.
3. If no virtual machine shares the project folder, ask the user before `create_vm`. The
   first virtual machine of an Ubuntu release takes 8 to 15 minutes. After `create_vm`,
   `start_vm` waits until Ubuntu is ready.
4. `run_command` installs packages, builds and tests. A stopped virtual machine is
   started by it.
5. `open_app` opens a program with a window; `screenshot` with the returned window id
   shows what it displays.
6. `forward_port` makes a server in Ubuntu reachable on the Mac at `localhost`.
7. Leave the virtual machine running during the task. Stop it with `stop_vm` only when
   the user asks or the task states it.

## Rules for commands

- Each `run_command` is a new bash shell as the user `ubuntu`. Variables and the current
  folder are lost between calls: pass `cwd`, and keep state in files.
- `sudo` needs no password. Use `sudo apt-get install -y <packages>`; run
  `sudo apt-get update` first in a new virtual machine.
- The default timeout is 120 seconds. Pass `timeout_seconds` (at most 3600) for builds and
  installations. A command that outlives its timeout is ended, and `timed_out` is true.
- A long-running server is started detached, for example
  `nohup ./server > /tmp/server.log 2>&1 &`, and its log is read with a later command.
- Output is cut to its last 200,000 characters. Write large output to a file and read
  the relevant part.
- Build in the home folder of Ubuntu when a build writes many small files; the shared
  folder is slower than the disk of the virtual machine. Copy the result back to
  `/mnt/host`.

## Graphical programs

- Programs open as Wayland windows. A program that works only with X11 does not open.
- `open_app` returns the windows that appeared. A program that ends at once returns no
  window: run it with `run_command` to read its error output.
- Take the `screenshot` after the program has drawn; repeat it after an action that
  changes the window.
- A picture of the whole Ubuntu desktop requires `start_vm` with mode `full-desktop`.
  The desktop shows the login screen until the user logs in; the password is copied in the
  Topwork manager.
- Input to windows (clicks, keys) is not available as a tool. Test behaviour through the
  command line or the program's own test interface, and use pictures to check the
  appearance.

## Limits

- Apple Silicon and macOS 27 are required, and GPU acceleration must be on for the
  virtual machine (the default).
- The architecture of Ubuntu is arm64. Software for x86-64 does not run without emulation
  inside Ubuntu.
- Only the shared folders of the Mac are visible in Ubuntu. Do not ask the user to share
  the home folder; share the project folder.
- Virtual machines are deleted by the user in the Topwork manager, not by tools.

## Command line

The binary is `/Applications/Topwork.app/Contents/MacOS/Topwork`.

| Command | Result |
| --- | --- |
| `Topwork --list` | The virtual machines as JSON |
| `Topwork --start <vm> [--desktop]` | Starts and waits until Ubuntu is ready |
| `Topwork --stop <vm>` | Shuts down |
| `Topwork --exec <vm> [--cwd=<folder>] [--timeout=<seconds>] -- <command>` | Runs the command; output, error output and exit status are those of the command (124 after a timeout) |
| `Topwork --windows <vm>` | The open Linux windows as JSON |
| `Topwork --screenshot <vm> <png> [window id]` | Writes a picture of a window, or of the desktop |
| `Topwork --mcp` | The MCP server on standard input and output |
