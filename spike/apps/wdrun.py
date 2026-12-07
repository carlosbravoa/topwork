#!/usr/bin/python3
"""Spike: starts Linux programs for the Mac, each under its own headless compositor.

Runs as the logged-in user. The host connects over virtio-vsock (port 5003) and sends
one line, `run <scale> <command>` or `rungpu <scale> <command>`. This starts Finestra's compositor, wdcomp, with that
connection as its frame channel (fd 3) and the command as its client. From then on the
host and wdcomp talk directly: frames one way, input the other.
"""
import os
import socket
import subprocess
import sys
import threading

PORT = 5003
WDCOMP = os.environ.get("WDCOMP", os.path.expanduser("~/wd/compositor/build/wdcomp"))


def read_line(connection, limit=4096):
    line = b""
    while len(line) < limit:
        byte = connection.recv(1)
        if not byte or byte == b"\n":
            break
        line += byte
    return line.decode("utf-8", "replace").strip()


def serve(connection, number):
    try:
        words = read_line(connection).split(" ", 2)
        if len(words) != 3 or words[0] not in ("run", "rungpu") or words[1] not in ("1", "2", "3"):
            return
        # rungpu: the program draws on the GPU and wdcomp passes its buffers on by number.
        gpu = ["--gpu"] if words[0] == "rungpu" else []
        fd = connection.fileno()

        def channel_to_fd3():
            os.dup2(fd, 3)

        command = [
            "dbus-run-session", "--", WDCOMP, "--ipc", *gpu, "--scale", words[1],
            "--socket", f"wayland-topwork-{number}", "--", "sh", "-c", words[2],
        ]
        print(f"starting: {words[2]}", flush=True)
        # fd 3 survives the exec because dup2 clears close-on-exec on the copy.
        process = subprocess.Popen(command, preexec_fn=channel_to_fd3, pass_fds=(3,), close_fds=True)
        process.wait()
        print(f"ended ({process.returncode}): {words[2]}", flush=True)
    finally:
        connection.close()


def main():
    listener = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
    listener.bind((socket.VMADDR_CID_ANY, PORT))
    listener.listen(8)
    print(f"listening on vsock port {PORT}", flush=True)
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
