#!/usr/bin/python3
"""Guest agent for Topwork.

Talks to the host app over virtio-vsock, in two ways:

- It connects to the host and answers one command per line. The only command is `ping`,
  answered with `pong`. The host listens and the guest connects, so this keeps retrying
  until the host is there, and reconnects if the connection drops.
- It listens for the host's port forwarding. Each connection starts with the line
  `connect <port>`; the agent connects to that port on this machine's loopback address,
  answers `ok` (or `error <reason>` and closes), and then copies bytes both ways. That is
  how a server that only listens on localhost in Ubuntu is reached from the Mac.
"""
import socket
import sys
import threading
import time

PORT = 5000  # GuestChannel.port in the host app
FORWARD_PORT = 5001  # PortForwarder.guestPort in the host app
RETRY_SECONDS = 2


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
            elif command:
                log(f"unknown command: {command!r}")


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
