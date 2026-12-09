#!/usr/bin/python3
"""Gives a program's private session bus the keyring of all programs.

Every Linux program opened as a Mac window has a session bus of its own (see
programs-runner.py). The keyring daemon serves one bus, and several daemons on the same
files lose entries. So there is one daemon, on a bus the runner keeps for it, and this
program stands for it on a program's bus: it takes the name `org.freedesktop.secrets`
there, passes every call on to the daemon and the answer back, and repeats the daemon's
signals. Started by the program's bus when the name is first asked for.
"""
import os
import sys

import dbus
import dbus.bus
import dbus.lowlevel
import dbus.mainloop.glib
from gi.repository import GLib

NAME = "org.freedesktop.secrets"
# Long enough for a prompt of the daemon, should it ever show one.
TIMEOUT_SECONDS = 300


def copy_arguments(source, target):
    arguments = source.get_args_list(byte_arrays=True)
    if arguments:
        target.append(*arguments, signature=source.get_signature())


def main():
    address = os.environ.get("TOPWORK_KEYRING_BUS")
    if not address:
        return 1
    dbus.mainloop.glib.DBusGMainLoop(set_as_default=True)
    private = dbus.SessionBus()
    shared = dbus.bus.BusConnection(address)

    def to_daemon(connection, message):
        if not isinstance(message, dbus.lowlevel.MethodCallMessage):
            return dbus.lowlevel.HANDLER_RESULT_NOT_YET_HANDLED
        if message.get_destination() not in (NAME, private.get_unique_name()):
            return dbus.lowlevel.HANDLER_RESULT_NOT_YET_HANDLED
        forward = dbus.lowlevel.MethodCallMessage(
            NAME, message.get_path(), message.get_interface(), message.get_member())
        copy_arguments(message, forward)
        if message.get_no_reply():
            shared.send_message(forward)
            return dbus.lowlevel.HANDLER_RESULT_HANDLED

        def answered(reply):
            if isinstance(reply, dbus.lowlevel.ErrorMessage):
                text = [str(part) for part in reply.get_args_list()[:1]]
                answer = dbus.lowlevel.ErrorMessage(message, reply.get_error_name(), text[0] if text else "")
            else:
                answer = dbus.lowlevel.MethodReturnMessage(message)
                copy_arguments(reply, answer)
            private.send_message(answer)

        shared.send_message_with_reply(forward, answered, TIMEOUT_SECONDS, require_main_loop=True)
        return dbus.lowlevel.HANDLER_RESULT_HANDLED

    def from_daemon(connection, message):
        if isinstance(message, dbus.lowlevel.SignalMessage) and (message.get_path() or "").startswith(
                "/org/freedesktop/secrets"):
            repeated = dbus.lowlevel.SignalMessage(message.get_path(), message.get_interface(), message.get_member())
            copy_arguments(message, repeated)
            private.send_message(repeated)
        return dbus.lowlevel.HANDLER_RESULT_NOT_YET_HANDLED

    private.add_message_filter(to_daemon)
    shared.add_message_filter(from_daemon)
    shared.add_match_string(f"type='signal',sender='{NAME}'")
    if private.request_name(NAME, dbus.bus.NAME_FLAG_DO_NOT_QUEUE) != dbus.bus.REQUEST_NAME_REPLY_PRIMARY_OWNER:
        return 1
    # Ends with the program's bus.
    private.call_on_disconnection(lambda connection: loop.quit())
    loop = GLib.MainLoop()
    loop.run()
    return 0


if __name__ == "__main__":
    sys.exit(main())
