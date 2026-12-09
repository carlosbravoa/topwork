#!/usr/bin/python3
"""Guest agent for Topwork.

Talks to the host app over virtio-vsock, in two ways:

- It connects to the host and answers one command per line. The host listens and the
  guest connects, so this keeps retrying until the host is there, and reconnects if the
  connection drops. The commands:
    `ping`            answered with `pong`.
    `time <seconds>`  the host's clock, as seconds since 1970. The guest clock stops while
                      the VM is paused; this sets it right. Answered with `time ok <change>`.
    `poweroff`        shuts Ubuntu down, unless a program holds a shutdown inhibitor.
                      Answered with `poweroff ok`, which only says that it was asked for.
    `poweroff now`    shuts Ubuntu down whatever programs say.
    `desktop off`     the virtual machine is used for its programs only: the login screen
                      is stopped, unless a desktop session is logged in.
    `desktop on`      the desktop's window is shown: the login screen is started.
- It listens for the host's port forwarding. Each connection starts with the line
  `connect <port>`; the agent connects to that port on this machine's loopback address,
  answers `ok` (or `error <reason>` and closes), and then copies bytes both ways. That is
  how a server that only listens on localhost in Ubuntu is reached from the Mac.
"""
import os
import socket
import sys
import threading
import time

PORT = 5000  # GuestChannel.port in the host app
FORWARD_PORT = 5001  # PortForwarder.guestPort in the host app
RETRY_SECONDS = 2
POWEROFF_REQUEST = "/run/topwork-agent/poweroff"
DESKTOP_REQUEST = "/run/topwork-agent/desktop"
PROGRAMS_ONLY = "/run/topwork-agent/programs-only"


def log(message):
    print(message, flush=True)


def serve(connection):
    with connection, connection.makefile("rw", encoding="utf-8", newline="\n") as stream:
        for line in stream:
            command = line.strip()
            if command == "ping":
                stream.write("pong\n")
                stream.flush()
                log("ping received, pong sent")
            elif command.startswith("time "):
                stream.write(set_time(command[5:]) + "\n")
                stream.flush()
            elif command in ("poweroff", "poweroff now"):
                stream.write(power_off(command.endswith("now")) + "\n")
                stream.flush()
            elif command in ("desktop on", "desktop off"):
                stream.write(desktop(command.endswith("on")) + "\n")
                stream.flush()
            elif command:
                log(f"unknown command: {command!r}")


def set_time(text):
    """Sets the clock to the host's, unless it is already within half a second."""
    try:
        host = float(text)
        change = host - time.time()
        if abs(change) > 0.5:
            time.clock_settime(time.CLOCK_REALTIME, host)
            log(f"clock set, it was {change:+.1f} s off")
        return f"time ok {change:+.3f}"
    except (ValueError, OSError) as error:
        log(f"could not set the clock: {error}")
        return f"time error {error}"


def power_off(now):
    """Asks systemd for a shutdown through topwork-poweroff.path."""
    try:
        with open(POWEROFF_REQUEST + ("-now" if now else ""), "w"):
            pass
        log("shutdown requested by the host" + (", ignoring inhibitors" if now else ""))
        return "poweroff ok"
    except OSError as error:
        log(f"could not request the shutdown: {error}")
        return f"poweroff error {error}"


def desktop(on):
    """Asks systemd to start or stop the login screen through topwork-desktop.path."""
    try:
        with open(DESKTOP_REQUEST + ("-on" if on else "-off"), "w"):
            pass
        # Read by the polkit rule of program support: with the desktop hidden, there is
        # no place for an authorisation prompt.
        if on:
            try:
                os.unlink(PROGRAMS_ONLY)
            except FileNotFoundError:
                pass
        else:
            with open(PROGRAMS_ONLY, "w"):
                pass
        log("login screen " + ("wanted" if on else "not needed") + " by the host")
        return "desktop ok"
    except OSError as error:
        return f"desktop error {error}"


def read_line(connection, limit=200):
    """One line, read a byte at a time so nothing after it is taken from the stream."""
    line = b""
    while len(line) < limit:
        byte = connection.recv(1)
        if not byte or byte == b"\n":
            break
        line += byte
    return line.decode("ascii", "replace").strip()


def copy(source, target):
    try:
        while True:
            data = source.recv(65536)
            if not data:
                break
            target.sendall(data)
    except OSError:
        pass
    # Passes the end of this direction on, and wakes the other direction if this one
    # stopped on an error.
    for sock, how in ((target, socket.SHUT_WR), (source, socket.SHUT_RD)):
        try:
            sock.shutdown(how)
        except OSError:
            pass


def forward(host):
    local = None
    try:
        host.settimeout(10)
        words = read_line(host).split()
        if len(words) != 2 or words[0] != "connect" or not words[1].isdigit():
            host.sendall(b"error bad request\n")
            return
        port = int(words[1])
        error = None
        # A server may listen on only one of the two loopback addresses.
        for address in ("127.0.0.1", "::1"):
            try:
                local = socket.create_connection((address, port), timeout=5)
                break
            except OSError as failure:
                error = failure
        if local is None:
            host.sendall(f"error {error}\n".encode())
            return
        host.settimeout(None)
        local.settimeout(None)
        host.sendall(b"ok\n")
        back = threading.Thread(target=copy, args=(local, host), daemon=True)
        back.start()
        copy(host, local)
        back.join()
    except OSError as failure:
        log(f"forwarding error: {failure}")
    finally:
        host.close()
        if local is not None:
            local.close()


def listen_for_forwards():
    listener = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
    listener.bind((socket.VMADDR_CID_ANY, FORWARD_PORT))
    listener.listen(64)
    log(f"listening for port forwarding on vsock port {FORWARD_PORT}")
    while True:
        connection, peer = listener.accept()
        # Only the host may use this, not another process in the guest.
        if peer[0] != socket.VMADDR_CID_HOST:
            connection.close()
            continue
        threading.Thread(target=forward, args=(connection,), daemon=True).start()


def main():
    if not hasattr(socket, "AF_VSOCK"):
        sys.exit("This Python has no AF_VSOCK support")
    threading.Thread(target=listen_for_forwards, daemon=True).start()
    waiting_logged = False
    while True:
        connection = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
        try:
            connection.connect((socket.VMADDR_CID_HOST, PORT))
        except OSError as error:
            connection.close()
            if not waiting_logged:
                log(f"host not listening on vsock port {PORT} yet ({error}), retrying")
                waiting_logged = True
            time.sleep(RETRY_SECONDS)
            continue
        waiting_logged = False
        log(f"connected to the host on vsock port {PORT}")
        try:
            serve(connection)
        except OSError as error:
            log(f"connection error: {error}")
        log("disconnected")
        time.sleep(RETRY_SECONDS)


if __name__ == "__main__":
    main()
