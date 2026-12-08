#!/usr/bin/python3
"""Tells the host app that Ubuntu is about to power off.

systemd runs the programs in /usr/lib/systemd/system-shutdown as the last step of a
shutdown, after all services have stopped and the file systems are unmounted or read-only,
with `poweroff`, `halt`, `reboot` or `kexec` as the argument. Occasionally the virtual
machine keeps running after the kernel has powered off; with this notice the host stops it
after a few seconds instead of waiting for its long timeout. Nothing is sent for a restart.
"""
import socket
import sys
import time

PORT = 5000  # GuestChannel.port in the host app; the agent has let go of it by now

if len(sys.argv) > 1 and sys.argv[1] in ("poweroff", "halt"):
    try:
        connection = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
        connection.settimeout(2)
        connection.connect((socket.VMADDR_CID_HOST, PORT))
        connection.sendall(b"halting\n")
        time.sleep(0.2)
        connection.close()
    except OSError:
        pass
