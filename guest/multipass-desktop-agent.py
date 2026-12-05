#!/usr/bin/python3
"""Guest agent stub for the Multipass Desktop PoC.

Connects to the host app over virtio-vsock and answers one command per line. The only command
so far is `ping`, answered with `pong`. The host listens and the guest connects, so this keeps
retrying until the host is there, and reconnects if the connection drops.
"""
import socket
import sys
import time

PORT = 5000  # GuestChannel.port in the host app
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


def main():
    if not hasattr(socket, "AF_VSOCK"):
        sys.exit("This Python has no AF_VSOCK support")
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
