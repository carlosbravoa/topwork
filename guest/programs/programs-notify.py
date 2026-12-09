#!/usr/bin/python3
"""Passes desktop notifications of Linux programs on to the Mac.

Started by programs-runner.py on a session bus. If nobody there answers to
org.freedesktop.Notifications (a private bus, or no desktop session), this becomes the
notification service. If a desktop already is (GNOME), this only listens to what is sent
to it. Either way each notification goes as one JSON line to programs-runner.py, through a socket
in the runtime directory, and from there to the host.
"""
import json
import os
import socket
import subprocess
import sys
import time

RUNTIME = os.environ.get("XDG_RUNTIME_DIR", f"/run/user/{os.getuid()}")
EVENTS = os.path.join(RUNTIME, "topwork-apps-events")

INTERFACE = """
<node><interface name="org.freedesktop.Notifications">
  <method name="GetCapabilities"><arg type="as" direction="out"/></method>
  <method name="GetServerInformation">
    <arg type="s" direction="out"/><arg type="s" direction="out"/>
    <arg type="s" direction="out"/><arg type="s" direction="out"/>
  </method>
  <method name="Notify">
    <arg type="s" direction="in"/><arg type="u" direction="in"/><arg type="s" direction="in"/>
    <arg type="s" direction="in"/><arg type="s" direction="in"/><arg type="as" direction="in"/>
    <arg type="a{sv}" direction="in"/><arg type="i" direction="in"/>
    <arg type="u" direction="out"/>
  </method>
  <method name="CloseNotification"><arg type="u" direction="in"/></method>
  <signal name="NotificationClosed"><arg type="u"/><arg type="u"/></signal>
  <signal name="ActionInvoked"><arg type="u"/><arg type="s"/></signal>
</interface></node>
"""

# What GTK programs and the desktop portal use when it is there (GNOME answers to it).
GTK_INTERFACE = """
<node><interface name="org.gtk.Notifications">
  <method name="AddNotification">
    <arg type="s" direction="in"/><arg type="s" direction="in"/><arg type="a{sv}" direction="in"/>
  </method>
  <method name="RemoveNotification"><arg type="s" direction="in"/><arg type="s" direction="in"/></method>
</interface></node>
"""


last = [None, 0.0]


def forward(app, title, body, icon="", desktop=False):
    # `desktop`: a desktop session received the notification and shows it in its window.
    # A desktop's own service passes some on to itself; the same one twice in a row is one.
    now = time.monotonic()
    if last[0] == (app, title, body) and now - last[1] < 2:
        return
    last[0], last[1] = (app, title, body), now
    line = json.dumps({"type": "notification", "app": app, "title": title, "body": body, "icon": icon, "desktop": desktop})
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as channel:
            channel.connect(EVENTS)
            channel.sendall(line.encode() + b"\n")
    except OSError as error:
        print(f"notification not passed on: {error}", flush=True)


def serve():
    """Be the notification service. Returns when the name could not be had."""
    from gi.repository import Gio, GLib

    loop = GLib.MainLoop()
    count = [0]
    owned = [False]

    def called(connection, sender, path, interface, method, parameters, invocation):
        if method == "Notify":
            app, _, icon, summary, body, *_ = parameters.unpack()
            forward(app, summary, body, icon)
            count[0] += 1
            invocation.return_value(GLib.Variant("(u)", (count[0],)))
        elif method == "GetCapabilities":
            invocation.return_value(GLib.Variant("(as)", (["body"],)))
        elif method == "GetServerInformation":
            invocation.return_value(GLib.Variant("(ssss)", ("Topwork", "Topwork", "1", "1.2")))
        else:
            invocation.return_value(None)

    def connected(connection, name):
        node = Gio.DBusNodeInfo.new_for_xml(INTERFACE)
        connection.register_object("/org/freedesktop/Notifications", node.interfaces[0], called, None, None)

    def gtk_called(connection, sender, path, interface, method, parameters, invocation):
        if method == "AddNotification":
            app, _, fields = parameters.unpack()
            forward(app, str(fields.get("title", "")), str(fields.get("body", "")))
        invocation.return_value(None)

    def gtk_connected(connection, name):
        node = Gio.DBusNodeInfo.new_for_xml(GTK_INTERFACE)
        connection.register_object("/org/gtk/Notifications", node.interfaces[0], gtk_called, None, None)

    def acquired(connection, name):
        owned[0] = True
        print("notifications: answering as the service", flush=True)

    def lost(connection, name):
        loop.quit()

    Gio.bus_own_name(
        Gio.BusType.SESSION, "org.freedesktop.Notifications", Gio.BusNameOwnerFlags.DO_NOT_QUEUE,
        connected, acquired, lost)
    Gio.bus_own_name(
        Gio.BusType.SESSION, "org.gtk.Notifications", Gio.BusNameOwnerFlags.DO_NOT_QUEUE,
        gtk_connected, None, None)
    loop.run()
    return owned[0]


def listen():
    """Somebody else is the service: read what programs send to it."""
    print("notifications: a desktop answers; listening to what it gets", flush=True)
    rules = [
        "type='method_call',interface='org.freedesktop.Notifications',member='Notify'",
        "type='method_call',interface='org.gtk.Notifications',member='AddNotification'",
    ]
    command = ["busctl", "--user", "monitor", "--json=short"]
    for rule in rules:
        command += ["--match", rule]
    process = subprocess.Popen(command, stdout=subprocess.PIPE, text=True)
    for line in process.stdout:
        try:
            message = json.loads(line)
            data = message["payload"]["data"]
            if message.get("member") == "Notify":
                forward(data[0], data[3], data[4], data[2], desktop=True)
            elif message.get("member") == "AddNotification":
                fields = {key: value.get("data") for key, value in data[2].items()}
                forward(data[0], str(fields.get("title", "")), str(fields.get("body", "")), desktop=True)
        except (ValueError, KeyError, IndexError, TypeError, AttributeError):
            continue


if __name__ == "__main__":
    if not serve():
        listen()
    sys.exit(0)
