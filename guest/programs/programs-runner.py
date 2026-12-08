#!/usr/bin/python3
"""Starts Linux programs for the Mac, each under its own headless compositor.

Runs as the logged-in user. The host connects over virtio-vsock (port 5003) and sends
one line, `run <scale> <command>` or `rungpu <scale> <command>`. `list` answers with the
installed programs (name, command, icon, MIME types, tab-separated), `icon <name>` with a
PNG, `put <size> <name>` takes a file into ~/Topwork, and `events` stays open for
notifications (see programs-notify.py). This starts Finestra's compositor, wdcomp, with that
connection as its frame channel (fd 3) and the command as its client. From then on the
host and wdcomp talk directly: frames one way, input the other.
"""
import json
import os
import hashlib
import shlex
import shutil
import socket
import subprocess
import sys
import threading

PORT = 5003
HERE = os.path.dirname(os.path.abspath(__file__))
RUNTIME = os.environ.get("XDG_RUNTIME_DIR", f"/run/user/{os.getuid()}")
EVENTS = os.path.join(RUNTIME, "topwork-apps-events")
# Files the Mac hands over that are not in a shared folder land here.
FILES = os.path.expanduser("~/Topwork")

# Connections of the host that asked for `events`: notifications go to all of them.
listeners = []
listeners_lock = threading.Lock()
WDCOMP = os.environ.get("WDCOMP", os.path.expanduser("~/wd/compositor/build/wdcomp"))


# What Ubuntu's desktop session sets, so programs look and behave as they do there.
# Ubuntu's own defaults (the Yaru theme, the Ubuntu font, the terminal's colours) are
# settings that apply only when the desktop is named "ubuntu"; without it programs fall
# back to plain GNOME's. Settings also refuses to start outside GNOME.
DESKTOP_ENVIRONMENT = {
    "XDG_CURRENT_DESKTOP": "ubuntu:GNOME",
    "XDG_SESSION_DESKTOP": "ubuntu",
    "DESKTOP_SESSION": "ubuntu",
    "GNOME_SHELL_SESSION_MODE": "ubuntu",
    "XDG_MENU_PREFIX": "gnome-",
    "XDG_DATA_DIRS": "/usr/share/ubuntu:/usr/share/gnome:/usr/local/share/:/usr/share/:/var/lib/snapd/desktop",
    "XDG_CONFIG_DIRS": "/etc/xdg/xdg-ubuntu:/etc/xdg",
}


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
    """Name and command of every program the desktop's menu would show.

    Two programs may carry the same name: Ubuntu 26.04 has two terminals, both called
    "Terminal". The one whose file is named like it keeps the name; the other gets the
    name of its file added ("Terminal (Ptyxis)").
    """
    desktops = set(DESKTOP_ENVIRONMENT.get("XDG_CURRENT_DESKTOP", "").split(":"))
    entries = {}
    # The user's own file, read last, stands for the system's file of the same name.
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
            entries[name[: -len(".desktop")]] = entry

    shown = {}
    for identifier, entry in entries.items():
        if entry.get("Type") != "Application" or "true" in (entry.get("NoDisplay"), entry.get("Hidden")):
            continue
        if entry.get("Terminal") == "true" or not entry.get("Exec") or not entry.get("Name"):
            continue
        only = set(filter(None, entry.get("OnlyShowIn", "").split(";")))
        never = set(filter(None, entry.get("NotShowIn", "").split(";")))
        if (only and not only & desktops) or never & desktops:
            continue
        if entry.get("TryExec") and not shutil.which(entry["TryExec"]):
            continue
        shown.setdefault(entry["Name"], []).append((identifier, entry))

    programs = {}
    for name, same in shown.items():
        for identifier, entry in same:
            title = name
            last = identifier.split(".")[-1]
            if len(same) > 1 and last.lower() != name.lower():
                title = f"{name} ({last})"
            if title in programs:
                title = f"{name} ({identifier})"
            # Field codes such as %U stand for files the menu would pass; none here.
            command = " ".join(word for word in entry["Exec"].split() if "%" not in word)
            programs[title] = (command, entry.get("Icon", ""), entry.get("MimeType", ""))
    return programs


ICON_THEMES = ("Yaru", "hicolor", "Adwaita", "gnome", "Humanity")
ICON_SIZES = ("256x256", "512x512", "scalable", "128x128", "96x96", "64x64", "48x48")


def icon_file(name):
    """The file of a desktop entry's icon: a path as given, or the largest one the themes have."""
    if os.path.isabs(name):
        return name if os.path.isfile(name) else None
    if not name or "/" in name or name.startswith("."):
        return None
    for root in ("/usr/share/icons", "/var/lib/snapd/desktop/icons", os.path.expanduser("~/.local/share/icons")):
        for theme in ICON_THEMES:
            for size in ICON_SIZES:
                for layout in [
                    form for kind in ("apps", "categories", "devices", "places", "status")
                    for form in (f"{theme}/{size}/{kind}", f"{theme}/{size}@2x/{kind}", f"{theme}/{kind}/{size}")
                ]:
                    for extension in ("png", "svg"):
                        path = f"{root}/{layout}/{name}.{extension}"
                        if os.path.isfile(path):
                            return path
    for extension in ("png", "svg", "xpm"):
        path = f"/usr/share/pixmaps/{name}.{extension}"
        if os.path.isfile(path):
            return path
    return None


def icon_png(name, size=256):
    """The icon as PNG bytes, or nothing. GdkPixbuf reads SVG too and needs no display."""
    path = icon_file(name)
    if not path:
        return b""
    try:
        import gi
        gi.require_version("GdkPixbuf", "2.0")
        from gi.repository import GdkPixbuf
        pixbuf = GdkPixbuf.Pixbuf.new_from_file_at_size(path, size, size)
        ok, data = pixbuf.save_to_bufferv("png", [], [])
        return bytes(data) if ok else b""
    except Exception as error:  # a broken icon must not stop the list
        print(f"icon {name}: {error}", flush=True)
        return b""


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


SNAP_SHIMS = os.path.join(RUNTIME, "topwork-apps-snapbin")


def snap_shims():
    """A folder to put first in PATH: every snap command, wrapped to use the user's own bus.

    A snap asks systemd, over the session bus, for a scope to run in, and refuses to start
    without ("cannot track application process"). Programs here have a private session bus,
    which has no systemd on it; so a snap typed in a terminal, or started by another
    program, would fail. The wrappers send just the snap to the user's bus. Made again for
    every program, so a snap installed a minute ago is there.
    """
    bus = os.path.join(RUNTIME, "bus")
    if not os.path.exists(bus) or not os.path.isdir("/snap/bin"):
        return None
    os.makedirs(SNAP_SHIMS, exist_ok=True)
    wanted = {"snap": "/usr/bin/snap"}
    for name in os.listdir("/snap/bin"):
        wanted[name] = os.path.join("/snap/bin", name)
    for name in os.listdir(SNAP_SHIMS):
        if name not in wanted:
            os.unlink(os.path.join(SNAP_SHIMS, name))
    for name, target in wanted.items():
        path = os.path.join(SNAP_SHIMS, name)
        text = f"#!/bin/sh\nDBUS_SESSION_BUS_ADDRESS=unix:path={bus} exec {shlex.quote(target)} \"$@\"\n"
        try:
            with open(path) as file:
                if file.read() == text:
                    continue
        except OSError:
            pass
        with open(path, "w") as file:
            file.write(text)
        os.chmod(path, 0o755)
    return SNAP_SHIMS


BUS_OVERRIDES = os.path.join(RUNTIME, "topwork-apps-bus")


def bus_overrides():
    """A data folder, first in the private bus's search path, that replaces one service.

    The keyring's service (`org.freedesktop.secrets`) is started as
    `gnome-keyring-daemon --start`, which hands over to the keyring daemon of the user's
    login session if there is one. That daemon answers on the user's bus, never on the
    private one, so the name is not taken and the caller waits 25 seconds. The desktop
    portal asks for it when it starts, and every GTK program waits for the portal: on
    Ubuntu 24.04 each window came 25 seconds late and the terminal not at all. Here the
    service ends at once when such a daemon exists, and is started as usual otherwise.
    """
    services = os.path.join(BUS_OVERRIDES, "dbus-1", "services")
    script = os.path.join(BUS_OVERRIDES, "secrets")
    try:
        os.makedirs(services, exist_ok=True)
        with open(script, "w") as file:
            file.write(
                "#!/bin/sh\n"
                f'[ -S "{RUNTIME}/keyring/control" ] && exit 1\n'
                "exec /usr/bin/gnome-keyring-daemon --start --foreground --components=secrets\n")
        os.chmod(script, 0o755)
        with open(os.path.join(services, "org.freedesktop.secrets.service"), "w") as file:
            file.write(f"[D-BUS Service]\nName=org.freedesktop.secrets\nExec={script}\n")
    except OSError:
        return None
    return BUS_OVERRIDES


def take_file(connection, request):
    """`put <size> <name>` and then the bytes: saved under ~/Topwork. Answers with the path."""
    try:
        _, size, name = request.split(" ", 2)
        size = int(size)
        name = os.path.basename(name.strip()) or "file"
    except ValueError:
        return ""
    os.makedirs(FILES, exist_ok=True)
    stem, extension = os.path.splitext(name)
    path = os.path.join(FILES, name)
    number = 1
    while os.path.exists(path):
        number += 1
        path = os.path.join(FILES, f"{stem} ({number}){extension}")
    left = size
    with open(path, "wb") as file:
        while left > 0:
            data = connection.recv(min(left, 1 << 20))
            if not data:
                break
            file.write(data)
            left -= len(data)
    if left:
        os.unlink(path)
        return ""
    return path


# The files of program support, as the app carries them in guest/programs.
SUPPORT_FILES = ("install-base.sh", "install.sh", "programs-notify.py", "programs-runner.py", "wdcomp-gpu.patch")
running_programs = 0
running_lock = threading.Lock()


def support_version():
    """A hash over the installed files. The app compares it with the hash over its own."""
    digest = hashlib.sha256()
    for name in SUPPORT_FILES:
        try:
            with open(os.path.join(HERE, name), "rb") as file:
                digest.update(file.read())
        except OSError:
            pass
    return digest.hexdigest()


def update_support(connection, request):
    """`update <size>` and then a tar archive of the app's guest/programs: installs it.

    Answers `ok`, `busy` (a program is open; the app asks again at the next start) or
    `error <reason>`. The installer restarts this service, so the answer is sent first
    when nothing has to be built.
    """
    import tarfile
    import tempfile
    with running_lock:
        if running_programs:
            return "busy"
    try:
        left = int(request.split(" ", 1)[1])
    except (IndexError, ValueError):
        return "error request"
    folder = tempfile.mkdtemp(prefix="topwork-update-")
    archive = os.path.join(folder, "files.tar")
    with open(archive, "wb") as file:
        while left > 0:
            data = connection.recv(min(left, 1 << 20))
            if not data:
                return "error incomplete"
            file.write(data)
            left -= len(data)
    with tarfile.open(archive) as tar:
        for member in tar.getmembers():
            if member.isfile() and member.name in SUPPORT_FILES:
                with tar.extractfile(member) as source, open(os.path.join(folder, member.name), "wb") as target:
                    target.write(source.read())
    # Installed for all users (base image): as root, which the user of a Topwork virtual
    # machine may become without a password. Installed in the home: as the user.
    if HERE.startswith("/usr/"):
        command = ["sudo", "-n", "sh", os.path.join(folder, "install-base.sh")]
    else:
        command = ["sh", os.path.join(folder, "install.sh")]
    # Its own session: the installer restarts this service and must outlive it.
    result = subprocess.run(
        ["systemd-run", "--user", "--collect", "--wait", "--quiet", *command],
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    if result.returncode != 0:
        return "error " + " ".join(result.stdout.split()[-30:])
    return "ok"


def pass_events():
    """Takes lines from programs-notify.py and writes them to every host connection that listens."""
    try:
        os.unlink(EVENTS)
    except OSError:
        pass
    server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    server.bind(EVENTS)
    os.chmod(EVENTS, 0o600)
    server.listen(8)
    while True:
        client, _ = server.accept()
        with client:
            data = b""
            while True:
                chunk = client.recv(65536)
                if not chunk:
                    break
                data += chunk
        for line in data.splitlines():
            try:
                json.loads(line)
            except ValueError:
                continue
            with listeners_lock:
                for listener in list(listeners):
                    try:
                        listener.sendall(line + b"\n")
                    except OSError:
                        pass


def watch_programs():
    """Notices a program installed or removed while the machine runs.

    The snap wrappers are made again, so that a snap installed a minute ago starts from a
    terminal that was already open, and the host is told to ask for the list again.
    """
    import time

    def state():
        found = []
        for directory in APPLICATION_DIRS + ("/snap/bin",):
            try:
                found.append((directory, os.stat(directory).st_mtime_ns, tuple(sorted(os.listdir(directory)))))
            except OSError:
                found.append((directory, 0, ()))
        return found

    last = state()
    while True:
        time.sleep(3)
        now = state()
        if now == last:
            continue
        last = now
        try:
            snap_shims()
        except OSError:
            pass
        with listeners_lock:
            for listener in list(listeners):
                try:
                    listener.sendall(b'{"type": "programs"}\n')
                except OSError:
                    pass


def serve(connection, number):
    try:
        request = read_line(connection)
        if request == "list":
            lines = [
                f"{name}\t{command}\t{icon}\t{types}\n"
                for name, (command, icon, types) in sorted(installed_programs().items())
            ]
            connection.sendall("".join(lines).encode())
            return
        if request.startswith("icon "):
            connection.sendall(icon_png(request[5:].strip()))
            return
        if request.startswith("put "):
            connection.sendall(take_file(connection, request).encode())
            return
        if request == "version":
            connection.sendall(support_version().encode())
            return
        if request.startswith("update "):
            connection.sendall(update_support(connection, request).encode())
            return
        if request == "events":
            # Kept open: notifications are written to it until the host goes away.
            with listeners_lock:
                listeners.append(connection)
            try:
                while connection.recv(64):
                    pass
            finally:
                with listeners_lock:
                    listeners.remove(connection)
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
        environment.update(DESKTOP_ENVIRONMENT)
        socket_name = f"wayland-{100 + number}"
        helpers = []
        if runs_a_snap(words[2]) and os.path.exists(bus):
            environment["DBUS_SESSION_BUS_ADDRESS"] = f"unix:path={bus}"
            environment.setdefault("XDG_RUNTIME_DIR", f"/run/user/{os.getuid()}")
        else:
            # The private bus is started here, not with dbus-run-session, for two reasons.
            # Programs such as the terminal are only a messenger: the window belongs to a
            # service the bus starts, which must find the compositor (so the bus is given
            # its socket's name) and must outlive the messenger (so the bus lives as long
            # as the compositor does).
            shims = snap_shims()
            if shims:
                environment["PATH"] = shims + ":" + environment.get("PATH", "/usr/bin:/bin")
            bus_environment = dict(
                environment, WAYLAND_DISPLAY=socket_name, GDK_BACKEND="wayland", XDG_SESSION_TYPE="wayland")
            bus_environment.pop("DISPLAY", None)
            overrides = bus_overrides()
            if overrides:
                bus_environment["XDG_DATA_DIRS"] = (
                    overrides + ":" + bus_environment.get("XDG_DATA_DIRS", "/usr/local/share:/usr/share"))
            daemon = subprocess.Popen(
                ["dbus-daemon", "--session", "--nofork", "--print-address=1"],
                stdout=subprocess.PIPE, env=bus_environment, text=True)
            helpers.append(daemon)
            address = daemon.stdout.readline().strip()
            if address:
                environment["DBUS_SESSION_BUS_ADDRESS"] = address
                # That bus has no notification service; this one passes them to the Mac.
                helpers.append(subprocess.Popen(
                    [sys.executable, os.path.join(HERE, "programs-notify.py")], env=environment))
        command = [
            WDCOMP, "--ipc", *gpu, "--scale", words[1], "--socket", socket_name, "--", "sh", "-c", words[2],
        ]
        print(f"starting: {words[2]}", flush=True)
        # fd 3 survives the exec because dup2 clears close-on-exec on the copy.
        global running_programs
        with running_lock:
            running_programs += 1
        try:
            process = subprocess.Popen(
                command, preexec_fn=channel_to_fd3, pass_fds=(3,), close_fds=True, env=environment)
            process.wait()
        finally:
            with running_lock:
                running_programs -= 1
        print(f"ended ({process.returncode}): {words[2]}", flush=True)
        for helper in reversed(helpers):
            helper.terminate()
    finally:
        connection.close()


def main():
    listener = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
    listener.bind((socket.VMADDR_CID_ANY, PORT))
    listener.listen(8)
    print(f"listening on vsock port {PORT}", flush=True)
    threading.Thread(target=pass_events, daemon=True).start()
    threading.Thread(target=watch_programs, daemon=True).start()
    # Notifications on the user's own bus (snaps use it, and a desktop session if there is one).
    if os.path.exists(os.path.join(RUNTIME, "bus")):
        environment = dict(os.environ, DBUS_SESSION_BUS_ADDRESS=f"unix:path={RUNTIME}/bus")
        subprocess.Popen([sys.executable, os.path.join(HERE, "programs-notify.py")], env=environment)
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
