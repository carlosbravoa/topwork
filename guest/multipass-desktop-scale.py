#!/usr/bin/python3
"""Keeps the GNOME display scale at the value in /etc/multipass-desktop/scale.

The host resizes the virtual display whenever its window changes size. The display reports no
physical size, so Mutter cannot detect a Retina panel and falls back to 100% on every change.
This helper re-applies the wanted scale each time the monitor configuration changes.

It runs in the user session and in the GDM greeter (see the .desktop file next to it).
"""
from gi.repository import Gio, GLib

SCALE_FILE = "/etc/multipass-desktop/scale"
NAME = "org.gnome.Mutter.DisplayConfig"
PATH = "/org/gnome/Mutter/DisplayConfig"
TEMPORARY = 1


def wanted_scale():
    try:
        with open(SCALE_FILE) as f:
            return float(f.read().strip())
    except (OSError, ValueError):
        return 1.0


def apply_scale(proxy):
    serial, monitors, logical, _ = proxy.call_sync(
        "GetCurrentState", None, Gio.DBusCallFlags.NONE, -1, None
    ).unpack()
    if len(monitors) != 1 or len(logical) != 1:
        return
    (connector, _, _, _), modes, _ = monitors[0]
    current = next((m for m in modes if m[6].get("is-current")), None)
    if current is None:
        return

    wanted = wanted_scale()
    # Mutter only accepts the scales it lists for the mode. Pick the closest one.
    scale = min(current[5], key=lambda s: abs(s - wanted), default=1.0)
    if abs(scale - wanted) > 0.01 or abs(logical[0][2] - scale) < 0.01:
        return

    config = [(0, 0, scale, 0, True, [(connector, current[0], {})])]
    proxy.call_sync(
        "ApplyMonitorsConfig",
        GLib.Variant("(uua(iiduba(ssa{sv}))a{sv})", (serial, TEMPORARY, config, {})),
        Gio.DBusCallFlags.NONE, -1, None,
    )


def safely_apply(proxy):
    try:
        apply_scale(proxy)
    except GLib.Error as error:
        print(f"multipass-desktop-scale: {error.message}", flush=True)
    return GLib.SOURCE_REMOVE


def main():
    bus = Gio.bus_get_sync(Gio.BusType.SESSION)
    proxy = Gio.DBusProxy.new_sync(bus, Gio.DBusProxyFlags.NONE, None, NAME, PATH, NAME, None)

    def on_signal(_proxy, _sender, signal, _params):
        if signal == "MonitorsChanged":
            # Let Mutter settle on the new mode before changing it again.
            GLib.timeout_add(150, safely_apply, proxy)

    proxy.connect("g-signal", on_signal)
    safely_apply(proxy)
    GLib.MainLoop().run()


if __name__ == "__main__":
    main()
