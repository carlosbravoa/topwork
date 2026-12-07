#!/usr/bin/python3
"""Spike: starts Linux programs for the Mac, each under its own headless compositor.

Runs as the logged-in user. The host connects over virtio-vsock (port 5003) and sends
one line, `run <scale> <command>` or `rungpu <scale> <command>`. `list` answers with the
installed programs, one `name<TAB>command` per line. This starts Finestra's compositor, wdcomp, with that
connection as its frame channel (fd 3) and the command as its client. From then on the
host and wdcomp talk directly: frames one way, input the other.
"""
import os
import shlex
import shutil
import socket
import subprocess
import sys
import threading

PORT = 5003
WDCOMP = os.environ.get("WDCOMP", os.path.expanduser("~/wd/compositor/build/wdcomp"))


def read_line(connection, limit=4096):
    line = b""
    while len(line) < limit:
        byte = connection.recv(1)
        if not byte or byte == b"\n":
            break
        line += byte
    return line.decode("utf-8", "replace").strip()


APPLICATION_DIRS = (
    "/usr/share/applications",
    "/var/lib/snapd/desktop/applications",
    os.path.expanduser("~/.local/share/applications"),
)


def installed_programs():
    """Name and command of every program the desktop's menu would show."""
    programs = {}
    for directory in APPLICATION_DIRS:
        try:
            names = sorted(os.listdir(directory))
        except OSError:
            continue
        for name in names:
            if not name.endswith(".desktop"):
                continue
            entry = {}
            try:
                with open(os.path.join(directory, name), encoding="utf-8", errors="replace") as file:
                    section = ""
                    for line in file:
                        line = line.strip()
                        if line.startswith("["):
                            section = line
                        elif section == "[Desktop Entry]" and "=" in line:
                            key, value = line.split("=", 1)
                            entry.setdefault(key.strip(), value.strip())
            except OSError:
                continue
            if entry.get("Type") != "Application" or entry.get("NoDisplay") == "true":
                continue
            if entry.get("Terminal") == "true" or not entry.get("Exec") or not entry.get("Name"):
                continue
            # Field codes such as %U stand for files the menu would pass; none here.
            command = " ".join(word for word in entry["Exec"].split() if "%" not in word)
            programs[entry["Name"]] = command
    return programs


def runs_a_snap(command):
    """Whether the command's program is a snap, or Ubuntu's small script that starts one."""
    try:
        program = shutil.which(shlex.split(command)[0])
    except (ValueError, IndexError):
        return False
    if not program:
        return False
    if os.path.realpath(program) == "/usr/bin/snap" or program.startswith("/snap/"):
        return True
    try:
        with open(program, "rb") as file:
            start = file.read(4096)
    except OSError:
        return False
    return start.startswith(b"#!") and b"/snap/bin/" in start


def serve(connection, number):
    try:
        request = read_line(connection)
        if request == "list":
            lines = [f"{name}\t{command}\n" for name, command in sorted(installed_programs().items())]
            connection.sendall("".join(lines).encode())
            return
        words = request.split(" ", 2)
        if len(words) != 3 or words[0] not in ("run", "rungpu") or words[1] not in ("1", "2", "3"):
            return
        # rungpu: the program draws on the GPU and wdcomp passes its buffers on by number.
        gpu = ["--gpu"] if words[0] == "rungpu" else []
        fd = connection.fileno()

        def channel_to_fd3():
            os.dup2(fd, 3)

        # The socket is named wayland-<number>: the only form a snap is allowed to open.
        # A private session bus keeps the program apart from a desktop session that may be
        # running (its portals, its single-instance programs). Snaps (Firefox) are the
        # exception: they ask systemd for a scope through the user's own bus and refuse to
        # start without it.
        bus = f"/run/user/{os.getuid()}/bus"
        environment = dict(os.environ)
        is_snap = runs_a_snap(words[2])
        if is_snap and os.path.exists(bus):
            environment["DBUS_SESSION_BUS_ADDRESS"] = f"unix:path={bus}"
            environment.setdefault("XDG_RUNTIME_DIR", f"/run/user/{os.getuid()}")
            wrapper = []
        else:
            wrapper = ["dbus-run-session", "--"]
        command = [
            *wrapper, WDCOMP, "--ipc", *gpu, "--scale", words[1],
            "--socket", f"wayland-{100 + number}", "--", "sh", "-c", words[2],
        ]
        print(f"starting: {words[2]}", flush=True)
        # fd 3 survives the exec because dup2 clears close-on-exec on the copy.
        process = subprocess.Popen(
            command, preexec_fn=channel_to_fd3, pass_fds=(3,), close_fds=True, env=environment)
        process.wait()
        print(f"ended ({process.returncode}): {words[2]}", flush=True)
    finally:
        connection.close()


def main():
    listener = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
    listener.bind((socket.VMADDR_CID_ANY, PORT))
    listener.listen(8)
    print(f"listening on vsock port {PORT}", flush=True)
    number = 0
    while True:
        connection, peer = listener.accept()
        if peer[0] != socket.VMADDR_CID_HOST:
            connection.close()
            continue
        number += 1
        threading.Thread(target=serve, args=(connection, number), daemon=True).start()


if __name__ == "__main__":
    sys.exit(main())
