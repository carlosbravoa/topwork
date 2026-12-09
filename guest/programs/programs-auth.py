#!/usr/bin/python3
"""Authorisation prompts of Linux programs (polkit), shown on the Mac.

A program that needs administrator rights (a snap installed from App Center, a change in
Settings) asks polkit, and polkit asks the authentication agent of the user's session to
obtain the password. On the desktop that agent is GNOME Shell. Programs in Mac windows
belong to no session, so polkit turns to the user's display session; without a desktop
login there is none, and the request failed with "no agent is available".

This is the agent for that case. It is started by programs-runner.py and registers for a
session that install-auth.sh provides (topwork-apps-session@<user>.service). A request is
sent to the host as one JSON line through the runner's event socket; the host shows a
dialogue and returns the password with the runner's `auth` request, which arrives here
through a socket in the runtime directory. The password is checked by polkit's own helper
(PAM); this process passes it on and keeps nothing.
"""
import json
import os
import pwd
import socket
import subprocess
import sys
import threading
import time

import gi

gi.require_version("Polkit", "1.0")
gi.require_version("PolkitAgent", "1.0")
from gi.repository import Gio, GLib, Polkit, PolkitAgent  # noqa: E402

RUNTIME = os.environ.get("XDG_RUNTIME_DIR", f"/run/user/{os.getuid()}")
EVENTS = os.path.join(RUNTIME, "topwork-apps-events")
ANSWERS = os.path.join(RUNTIME, "topwork-apps-auth")
USER = pwd.getpwuid(os.getuid()).pw_name
OBJECT_PATH = "/cl/brv/topwork/AuthenticationAgent"

pending = {}  # cookie -> Request


def log(text):
    print(f"auth: {text}", flush=True)


def send_event(event):
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
            client.connect(EVENTS)
            client.sendall(json.dumps(event).encode() + b"\n")
        return True
    except OSError as error:
        log(f"the host could not be told: {error}")
        return False


class Request:
    """One authentication, from polkit's call to its completion."""

    def __init__(self, invocation, action, message, cookie, identity):
        self.invocation, self.action, self.message, self.cookie = invocation, action, message, cookie
        self.identity = identity
        self.done = False
        self.attempt = 0
        self.session = None

    def name(self):
        try:
            return pwd.getpwuid(self.identity.get_uid()).pw_name
        except KeyError:
            return str(self.identity.get_uid())

    def start(self, error=""):
        self.attempt += 1
        self.session = PolkitAgent.Session.new(self.identity, self.cookie)
        self.session.connect("request", self.on_request, error)
        self.session.connect("show-error", lambda _s, text: log(f"error from polkit: {text}"))
        self.session.connect("show-info", lambda _s, text: log(f"note from polkit: {text}"))
        self.session.connect("completed", self.on_completed)
        self.session.initiate()

    def on_request(self, _session, prompt, _echo, error):
        # The helper asks for the password: the host shows the dialogue.
        sent = send_event({
            "type": "auth", "id": self.cookie, "action": self.action, "message": self.message,
            "user": self.name(), "prompt": prompt.strip(), "error": error,
        })
        if not sent:
            self.finish(cancelled=True)

    def answer(self, password):
        if self.done or self.session is None:
            return
        if password is None:
            # Finished first: cancelling the session reports "not accepted", which would
            # otherwise start a new attempt.
            self.finish(cancelled=True)
            self.session.cancel()
        else:
            self.session.response(password)

    def on_completed(self, _session, authorised):
        if self.done:
            return
        log("accepted" if authorised else "not accepted")
        if authorised:
            self.finish()
        elif self.attempt < 3:
            self.start(error="The password was not accepted.")
        else:
            self.finish(cancelled=True)

    def finish(self, cancelled=False):
        if self.done:
            return
        self.done = True
        pending.pop(self.cookie, None)
        send_event({"type": "auth-done", "id": self.cookie})
        if cancelled:
            self.invocation.return_dbus_error(
                "org.freedesktop.PolicyKit1.Error.Cancelled", "The authentication was cancelled.")
        else:
            self.invocation.return_value(None)


# The agent is this interface on the system bus. polkit's own class for it
# (PolkitAgent.Listener) is not used: through the Python binding its completion does not
# reach polkit, which then logs the authentication as failed although the password was
# accepted. PolkitAgent.Session, which runs polkit's helper for the password check, is used.
AGENT_INTERFACE = """
<node><interface name="org.freedesktop.PolicyKit1.AuthenticationAgent">
  <method name="BeginAuthentication">
    <arg type="s" name="action_id" direction="in"/><arg type="s" name="message" direction="in"/>
    <arg type="s" name="icon_name" direction="in"/><arg type="a{ss}" name="details" direction="in"/>
    <arg type="s" name="cookie" direction="in"/><arg type="a(sa{sv})" name="identities" direction="in"/>
  </method>
  <method name="CancelAuthentication"><arg type="s" name="cookie" direction="in"/></method>
</interface></node>
"""


def on_call(_connection, _sender, _path, _interface, method, parameters, invocation):
    if method == "CancelAuthentication":
        (cookie,) = parameters.unpack()
        request = pending.get(cookie)
        if request is not None:
            request.answer(None)
        invocation.return_value(None)
        return
    action, message, _icon, _details, cookie, identities = parameters.unpack()
    # The user of this session if polkit accepts it, else the first administrator.
    users = [values["uid"] for kind, values in identities if kind == "unix-user" and "uid" in values]
    if not users:
        invocation.return_dbus_error("org.freedesktop.PolicyKit1.Error.Failed", "No user to authenticate as.")
        return
    uid = os.getuid() if os.getuid() in users else users[0]
    log(f"request for {action}")
    request = Request(invocation, action, message, cookie, Polkit.UnixUser.new(uid))
    pending[cookie] = request
    request.start()


def register(bus, session):
    subject = GLib.Variant("(sa{sv})", ("unix-session", {"session-id": GLib.Variant("s", session)}))
    locale = os.environ.get("LANG", "en_US.UTF-8")
    bus.call_sync(
        "org.freedesktop.PolicyKit1", "/org/freedesktop/PolicyKit1/Authority",
        "org.freedesktop.PolicyKit1.Authority", "RegisterAuthenticationAgent",
        GLib.Variant.new_tuple(subject, GLib.Variant("s", locale), GLib.Variant("s", OBJECT_PATH)),
        None, Gio.DBusCallFlags.NONE, -1, None)


def take_answers():
    """Answers from the host, passed on by the runner: one JSON object per connection."""
    try:
        os.unlink(ANSWERS)
    except OSError:
        pass
    server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    server.bind(ANSWERS)
    os.chmod(ANSWERS, 0o600)
    server.listen(4)
    while True:
        client, _ = server.accept()
        with client:
            data = b""
            while True:
                chunk = client.recv(65536)
                if not chunk:
                    break
                data += chunk
        try:
            answer = json.loads(data)
        except ValueError:
            continue
        request = pending.get(answer.get("id"))
        if request is not None:
            GLib.idle_add(request.answer, answer.get("password"))


def session_for_prompts():
    """The session this agent answers for: the one install-auth.sh's unit holds open."""
    unit = f"topwork-apps-session@{USER}.service"
    subprocess.run(["sudo", "-n", "systemctl", "start", unit], check=False,
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    for _ in range(20):
        # The session whose PAM service is the unit's. (The columns of `list-sessions`
        # differ between systemd versions.)
        sessions = subprocess.run(
            ["loginctl", "show-user", USER, "-p", "Sessions", "--value"],
            capture_output=True, text=True, check=False).stdout.split()
        for session in sessions:
            service = subprocess.run(
                ["loginctl", "show-session", session, "-p", "Service", "--value"],
                capture_output=True, text=True, check=False).stdout.strip()
            if service == "topwork-apps":
                return session
        time.sleep(0.5)
    return None


LOGIN = ("org.freedesktop.login1", "/org/freedesktop/login1", "org.freedesktop.login1.Manager")


def desktop_sessions(bus):
    """The graphical sessions of this user: a desktop login."""
    found = []
    sessions = bus.call_sync(*LOGIN, "ListSessions", None, None, Gio.DBusCallFlags.NONE, -1, None).unpack()[0]
    for session, uid, _user, _seat, path in sessions:
        if uid != os.getuid():
            continue
        kind = bus.call_sync(
            "org.freedesktop.login1", path, "org.freedesktop.DBus.Properties", "Get",
            GLib.Variant("(ss)", ("org.freedesktop.login1.Session", "Type")),
            None, Gio.DBusCallFlags.NONE, -1, None).unpack()[0]
        if kind in ("wayland", "x11", "mir"):
            found.append(session)
    return found


def main():
    session = session_for_prompts()
    if session is None:
        log("no session to register for; authorisation prompts stay with the desktop")
        return 1
    bus = Gio.bus_get_sync(Gio.BusType.SYSTEM, None)
    node = Gio.DBusNodeInfo.new_for_xml(AGENT_INTERFACE)
    bus.register_object(OBJECT_PATH, node.interfaces[0], on_call, None, None)
    registered = set()

    def register_all():
        # The session of install-auth.sh's unit, and a desktop login when there is one:
        # that one is then the display session. Registered as soon as it exists, which is
        # before GNOME Shell starts in it, so that the requests of all programs come here
        # and none waits on a desktop that is not shown. Where GNOME Shell was first, its
        # own prompt stays.
        try:
            wanted = [session] + desktop_sessions(bus)
        except GLib.Error as error:
            log(f"sessions not listed: {error.message}")
            wanted = [session]
        for one in wanted:
            if one in registered:
                continue
            try:
                register(bus, one)
                registered.add(one)
                log(f"registered for session {one}")
            except GLib.Error as error:
                log(f"not registered for session {one}: {error.message}")

    def appeared(_connection, _name, _owner):
        # At the start, and again when polkit was restarted: it forgets its agents.
        registered.clear()
        register_all()

    def sessions_changed(_connection, _sender, _path, _interface, signal, parameters):
        if signal == "SessionRemoved":
            registered.discard(parameters.unpack()[0])
        else:
            register_all()

    Gio.bus_watch_name_on_connection(
        bus, "org.freedesktop.PolicyKit1", Gio.BusNameWatcherFlags.NONE, appeared, None)
    for signal in ("SessionNew", "SessionRemoved"):
        bus.signal_subscribe(LOGIN[0], LOGIN[2], signal, LOGIN[1], None, Gio.DBusSignalFlags.NONE, sessions_changed)
    threading.Thread(target=take_answers, daemon=True).start()
    GLib.MainLoop().run()
    return 0


if __name__ == "__main__":
    sys.exit(main())
