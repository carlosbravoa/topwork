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
import time
import signal
import hashlib
import re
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
waiting_auth = {}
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
# A data folder to put first in XDG_DATA_DIRS: the launchers of snaps, with the wrappers as
# their commands. A link opened from a program (xdg-open, the desktop portal) starts the
# browser from its launcher, whose command is an absolute path that PATH does not change.
SNAP_DATA = os.path.join(RUNTIME, "topwork-apps-snapdata")
SNAP_LAUNCHERS = "/var/lib/snapd/desktop/applications"


def snap_launchers():
    folder = os.path.join(SNAP_DATA, "applications")
    os.makedirs(folder, exist_ok=True)
    try:
        wanted = [name for name in os.listdir(SNAP_LAUNCHERS) if name.endswith(".desktop")]
    except OSError:
        wanted = []
    for name in os.listdir(folder):
        if name not in wanted:
            os.unlink(os.path.join(folder, name))
    for name in wanted:
        try:
            with open(os.path.join(SNAP_LAUNCHERS, name)) as file:
                text = file.read().replace("/snap/bin/", SNAP_SHIMS + "/")
            path = os.path.join(folder, name)
            try:
                with open(path) as file:
                    if file.read() == text:
                        continue
            except OSError:
                pass
            with open(path, "w") as file:
                file.write(text)
        except OSError:
            continue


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
    snap_launchers()
    return SNAP_SHIMS


PORTAL_UNITS = ("xdg-desktop-portal.service", "xdg-desktop-portal-gtk.service")
# Settings with which a desktop entry sends its program to an X server.
X11_SETTINGS = ("GDK_BACKEND=x11", "QT_QPA_PLATFORM=xcb", "SDL_VIDEODRIVER=x11", "CLUTTER_BACKEND=x11")


def without_x11(command):
    """The command without a leading `env` that selects X11 (Audacity: `env GDK_BACKEND=x11
    audacity`). A Mac window is a Wayland window and there is no X server: the program
    would end at once."""
    try:
        words = shlex.split(command)
    except ValueError:
        return command
    if len(words) < 3 or words[0] != "env" or not any(word in X11_SETTINGS for word in words[1:]):
        return command
    rest = [word for word in words[1:] if word not in X11_SETTINGS]
    if rest and "=" in rest[0] and not rest[0].startswith("-"):
        rest.insert(0, "env")
    return shlex.join(rest) if rest else command


PORTAL_ENVIRONMENT = ("WAYLAND_DISPLAY", "GDK_BACKEND")
lent_display = None
lent_lock = threading.Lock()


def desktop_session_runs():
    return subprocess.run(
        ["busctl", "--user", "status", "org.gnome.Shell"],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False).returncode == 0


def lend_display(socket_name):
    """Gives the desktop portal on the user's bus a display, while no desktop session has one.

    A snap uses the user's bus. Its portal services are started by systemd, which knows of
    no display before a desktop login: they fail, and the snap waits 25 seconds for each
    of several calls (App Center: 29 to over 90 seconds to its window). The display of the
    program that starts is lent to them; its dialogues (open and save a file) are then
    windows of that program. A lent display that is gone is replaced; one that still
    exists stays.
    """
    global lent_display
    with lent_lock:
        if desktop_session_runs():
            return
        if lent_display and os.path.exists(os.path.join(RUNTIME, lent_display)):
            return
        lent_display = socket_name
        subprocess.run(["systemctl", "--user", "stop", *PORTAL_UNITS], check=False)
        subprocess.run(["systemctl", "--user", "reset-failed", *PORTAL_UNITS],
                       stderr=subprocess.DEVNULL, check=False)
        subprocess.run(
            ["systemctl", "--user", "set-environment", f"WAYLAND_DISPLAY={socket_name}", "GDK_BACKEND=wayland"],
            check=False)


def take_display_back(socket_name):
    """After the program with the lent display ended: a desktop login must not find it."""
    global lent_display
    with lent_lock:
        if lent_display != socket_name:
            return
        lent_display = None
        if desktop_session_runs():
            return
        subprocess.run(["systemctl", "--user", "stop", *PORTAL_UNITS], check=False)
        subprocess.run(["systemctl", "--user", "unset-environment", *PORTAL_ENVIRONMENT], check=False)


BUS_OVERRIDES = os.path.join(RUNTIME, "topwork-apps-bus")
# The keyring of programs opened as Mac windows: its files and the key that unlocks it.
KEYRING = os.path.expanduser("~/.local/share/topwork-apps/keyring")


def keyring_key():
    """The file with the keyring's password, made on first use. None if it cannot be."""
    path = os.path.join(KEYRING, "key")
    try:
        os.makedirs(KEYRING, mode=0o700, exist_ok=True)
        if not os.path.exists(path):
            descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            with os.fdopen(descriptor, "w") as file:
                file.write(os.urandom(32).hex())
    except OSError:
        return None
    return path


KEYRING_BUS = f"unix:path={RUNTIME}/topwork-apps-keyring-bus"
KEYRING_SERVICES = os.path.join(RUNTIME, "topwork-apps-keyring-services")


def write_service(folder, script_text):
    """A D-Bus data folder whose only service is `org.freedesktop.secrets`, run as the script."""
    services = os.path.join(folder, "dbus-1", "services")
    script = os.path.join(folder, "secrets")
    os.makedirs(services, exist_ok=True)
    with open(script, "w") as file:
        file.write(script_text)
    os.chmod(script, 0o755)
    with open(os.path.join(services, "org.freedesktop.secrets.service"), "w") as file:
        file.write(f"[D-BUS Service]\nName=org.freedesktop.secrets\nExec={script}\n")


def start_keyring_bus():
    """The bus of the keyring of all programs opened as Mac windows.

    Without this, the keyring's service is started as `gnome-keyring-daemon --start` on
    each program's private bus. With a desktop session logged in, that hands over to the
    session's daemon, which never answers on the private bus: the caller waits 25 seconds
    (on Ubuntu 24.04 every window came that late, because the desktop portal asks for the
    keyring). Without a desktop session, the keyring is locked and asks for the login
    password in every program.

    Here one keyring daemon serves all programs. It has files of its own (KEYRING) and is
    unlocked with a key kept beside them, so it needs no password, whether or not a
    desktop session is logged in. It is apart from the keyring of the desktop session,
    and it protects its contents as much as the user's other files are protected, not
    more. The daemon is started on this bus when first asked for; programs-keyring.py
    stands for it on each program's bus.
    """
    key = keyring_key()
    if not key:
        return
    try:
        write_service(
            KEYRING_SERVICES,
            "#!/bin/sh\n"
            f'export XDG_DATA_HOME="{KEYRING}"\n'
            f'control="{RUNTIME}/topwork-apps-keyring"\n'
            'mkdir -p "$control" && chmod 700 "$control"\n'
            "unset GNOME_KEYRING_CONTROL\n"
            "exec /usr/bin/gnome-keyring-daemon --foreground --unlock --components=secrets "
            f'--control-directory="$control" < "{key}"\n')
        try:
            os.unlink(KEYRING_BUS.split("=", 1)[1])
        except OSError:
            pass
        environment = dict(
            os.environ, XDG_DATA_DIRS=KEYRING_SERVICES + ":/usr/local/share:/usr/share")
        for name in ("WAYLAND_DISPLAY", "DISPLAY", "DBUS_SESSION_BUS_ADDRESS"):
            environment.pop(name, None)
        subprocess.Popen(
            ["dbus-daemon", "--session", "--nofork", f"--address={KEYRING_BUS}"], env=environment)
    except OSError as error:
        print(f"no keyring for programs: {error}", flush=True)


def bus_overrides():
    """A data folder, first in a program's private bus's search path, that replaces the
    keyring's service with the stand-in for the keyring of all programs."""
    try:
        write_service(
            BUS_OVERRIDES,
            "#!/bin/sh\n"
            f'export TOPWORK_KEYRING_BUS="{KEYRING_BUS}"\n'
            f'exec /usr/bin/python3 "{os.path.join(HERE, "programs-keyring.py")}"\n')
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
SUPPORT_FILES = (
    "install-audio.sh", "install-auth.sh", "install-base.sh", "install-display.sh", "install-host.sh", "install.sh", "programs-auth.py", "programs-keyring.py", "programs-notify.py", "programs-runner.py",
    "wdcomp-gpu.patch")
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
            # Any plain file of the archive, so that a later version can add one.
            if member.isfile() and os.path.basename(member.name) == member.name and not member.name.startswith("."):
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


def pass_auth_answer(connection, request):
    """`auth <size>` and then a JSON object: the host's answer to an authorisation request,
    for programs-auth.py."""
    try:
        left = int(request.split(" ", 1)[1])
    except (IndexError, ValueError):
        return "error request"
    data = b""
    while left > 0:
        chunk = connection.recv(min(left, 65536))
        if not chunk:
            return "error incomplete"
        data += chunk
        left -= len(chunk)
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
            client.connect(os.path.join(RUNTIME, "topwork-apps-auth"))
            client.sendall(data)
    except OSError as error:
        return f"error {error}"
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
                event = json.loads(line)
            except ValueError:
                continue
            # An authorisation request waits for its answer: a host that connects later
            # (the app was restarted, or this service was) is told about it then.
            if isinstance(event, dict) and event.get("type") == "auth":
                waiting_auth[event.get("id")] = line
            elif isinstance(event, dict) and event.get("type") == "auth-done":
                waiting_auth.pop(event.get("id"), None)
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


EXEC_OUTPUT_LIMIT = 200_000


def run_command(connection, request):
    """`exec <size>` and then that many bytes of JSON: {"command", "cwd", "timeout", "stdin"}.
    Runs the command with bash as the user of the desktop and answers with JSON: exit
    status, output and error output (each cut to its last 200,000 characters). For
    scripts and for agents that build and test software in Ubuntu."""
    def answer(**fields):
        return json.dumps(fields)
    try:
        left = int(request.split(" ", 1)[1])
        body = b""
        while len(body) < left:
            data = connection.recv(min(left - len(body), 1 << 20))
            if not data:
                break
            body += data
        asked = json.loads(body.decode())
        command = asked["command"]
        timeout = min(max(float(asked.get("timeout") or 120), 1), 3600)
        cwd = os.path.expanduser(asked.get("cwd") or "~")
        if not os.path.isdir(cwd):
            return answer(error=f"no such folder in Ubuntu: {cwd}")
    except (ValueError, KeyError, IndexError) as error:
        return answer(error=f"malformed request: {error}")
    environment = dict(os.environ)
    environment.setdefault("HOME", os.path.expanduser("~"))
    environment.setdefault("XDG_RUNTIME_DIR", f"/run/user/{os.getuid()}")
    environment.setdefault("LANG", "C.UTF-8")
    environment["DEBIAN_FRONTEND"] = "noninteractive"
    print(f"exec: {command[:200]}", flush=True)
    started = time.monotonic()
    try:
        process = subprocess.Popen(
            ["bash", "-lc", command], cwd=cwd, env=environment, stdin=subprocess.PIPE,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True)
    except OSError as error:
        return answer(error=str(error))
    timed_out = False
    try:
        out, err = process.communicate((asked.get("stdin") or "").encode(), timeout=timeout)
    except subprocess.TimeoutExpired:
        timed_out = True
        # The whole group: the command may have started others.
        try:
            os.killpg(process.pid, signal.SIGKILL)
        except OSError:
            pass
        out, err = process.communicate()

    def text(data):
        decoded = data.decode("utf-8", "replace")
        cut = len(decoded) > EXEC_OUTPUT_LIMIT
        return (decoded[-EXEC_OUTPUT_LIMIT:] if cut else decoded), cut
    stdout, cut_out = text(out)
    stderr, cut_err = text(err)
    return answer(
        exit=process.returncode, stdout=stdout, stderr=stderr, timed_out=timed_out,
        truncated=cut_out or cut_err, milliseconds=int((time.monotonic() - started) * 1000))


def set_time_zone(name):
    """Gives Ubuntu the time zone of the Mac, so that both clocks show the same time."""
    if not re.fullmatch(r"[A-Za-z0-9_+\-]+(/[A-Za-z0-9_+\-]+){0,2}", name) or not os.path.exists(
            os.path.join("/usr/share/zoneinfo", name)):
        return "zone unknown"
    try:
        current = os.path.realpath("/etc/localtime").replace("/usr/share/zoneinfo/", "")
        if current == name:
            return "zone same"
        done = subprocess.run(
            ["sudo", "-n", "timedatectl", "set-timezone", name], capture_output=True, text=True, timeout=15)
        print(f"time zone {name}: {done.returncode} {done.stderr.strip()}", flush=True)
        return "zone set" if done.returncode == 0 else "zone error"
    except Exception as error:
        return f"zone error {error}"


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
        if request.startswith("exec "):
            connection.sendall(run_command(connection, request).encode())
            return
        if request.startswith("zone "):
            connection.sendall(set_time_zone(request[5:].strip()).encode())
            return
        if request.startswith("update "):
            connection.sendall(update_support(connection, request).encode())
            return
        if request.startswith("auth "):
            connection.sendall(pass_auth_answer(connection, request).encode())
            return
        if request == "events":
            # Kept open: notifications are written to it until the host goes away.
            with listeners_lock:
                listeners.append(connection)
                for line in list(waiting_auth.values()):
                    try:
                        connection.sendall(line + b"\n")
                    except OSError:
                        pass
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
            lend_display(socket_name)
        else:
            # The private bus is started here, not with dbus-run-session, for two reasons.
            # Programs such as the terminal are only a messenger: the window belongs to a
            # service the bus starts, which must find the compositor (so the bus is given
            # its socket's name) and must outlive the messenger (so the bus lives as long
            # as the compositor does).
            shims = snap_shims()
            if shims:
                environment["PATH"] = shims + ":" + environment.get("PATH", "/usr/bin:/bin")
                environment["XDG_DATA_DIRS"] = (
                    SNAP_DATA + ":" + environment.get("XDG_DATA_DIRS", "/usr/local/share:/usr/share"))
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
            WDCOMP, "--ipc", *gpu, "--scale", words[1], "--socket", socket_name, "--",
            "sh", "-c", without_x11(words[2]),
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
        take_display_back(socket_name)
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
    start_keyring_bus()
    # Notifications on the user's own bus (snaps use it, and a desktop session if there is one).
    if os.path.exists(os.path.join(RUNTIME, "bus")):
        environment = dict(os.environ, DBUS_SESSION_BUS_ADDRESS=f"unix:path={RUNTIME}/bus")
        subprocess.Popen([sys.executable, os.path.join(HERE, "programs-notify.py")], env=environment)
    # Authorisation prompts of programs (polkit), shown on the Mac.
    subprocess.Popen([sys.executable, os.path.join(HERE, "programs-auth.py")])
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
