#!/usr/bin/python3
"""Session agent for Topwork: the part of the guest agent that runs as the logged-in user.

It takes the files that are dropped on the virtual machine's window on the Mac. The host
connects over virtio-vsock and sends, on one connection:

    put <size> <path>\\n   followed by <size> bytes. <path> is relative, percent-encoded,
                          with "/" between folders. Answered with `ok` or `error <reason>`.
    done\\n                ends the drop. Answered with `ok <count> <folder>`.

Everything lands in the user's Downloads folder. A name that is already taken there gets
a number, as file managers do, and the user gets a notification.
"""
import os
import socket
import subprocess
import sys
import threading
import unicodedata
import urllib.parse

PORT = 5002  # FileSender.guestPort in the host app
CHUNK = 1 << 20


def log(message):
    print(message, flush=True)


def downloads():
    try:
        path = subprocess.run(
            ["xdg-user-dir", "DOWNLOAD"], capture_output=True, text=True, timeout=5
        ).stdout.strip()
    except (OSError, subprocess.SubprocessError):
        path = ""
    home = os.path.expanduser("~")
    # xdg-user-dir answers with the home folder itself when there is no Downloads entry.
    if not path or os.path.normpath(path) == os.path.normpath(home):
        path = os.path.join(home, "Downloads")
    os.makedirs(path, exist_ok=True)
    return path


def free_name(folder, name):
    """`name`, or `name (2)` and so on, whichever does not exist in `folder` yet."""
    stem, extension = os.path.splitext(name)
    candidate, number = name, 1
    while os.path.lexists(os.path.join(folder, candidate)):
        number += 1
        candidate = f"{stem} ({number}){extension}"
    return candidate


def notify(count, first, folder):
    title = f"“{first}” copied from the Mac" if count == 1 else f"{count} items copied from the Mac"
    try:
        subprocess.run(
            [
                "gdbus", "call", "--session", "--dest", "org.freedesktop.Notifications",
                "--object-path", "/org/freedesktop/Notifications",
                "--method", "org.freedesktop.Notifications.Notify",
                "Topwork", "0", "folder-download", title, f"In {folder}", "[]", "{}", "5000",
            ],
            capture_output=True, timeout=5,
        )
    except (OSError, subprocess.SubprocessError) as error:
        log(f"no notification: {error}")


def read_line(connection, limit=8192):
    line = b""
    while len(line) < limit:
        byte = connection.recv(1)
        if not byte or byte == b"\n":
            break
        line += byte
    return line.decode("utf-8", "replace").strip()


def receive(connection):
    folder = downloads()
    roots = {}  # first path component as sent -> the free name it got in Downloads
    try:
        while True:
            words = read_line(connection).split(" ", 2)
            if words[0] == "done":
                names = list(roots.values())
                if names:
                    notify(len(names), names[0], folder)
                connection.sendall(f"ok {len(names)} {folder}\n".encode())
                log(f"{len(names)} item(s) received into {folder}")
                return
            if words[0] != "put" or len(words) != 3 or not words[1].isdigit():
                connection.sendall(b"error bad request\n")
                return
            size = int(words[1])
            # The Mac writes accented letters as letter plus accent; Linux expects one character.
            parts = unicodedata.normalize("NFC", urllib.parse.unquote(words[2])).split("/")
            if any(part in ("", ".", "..") or "\0" in part for part in parts):
                connection.sendall(b"error bad path\n")
                return
            if parts[0] not in roots:
                roots[parts[0]] = free_name(folder, parts[0])
            parts[0] = roots[parts[0]]
            target = os.path.join(folder, *parts)
            os.makedirs(os.path.dirname(target), exist_ok=True)
            # Not through a link that some earlier file of this drop might have been.
            with open(target, "xb") as output:
                left = size
                while left > 0:
                    data = connection.recv(min(CHUNK, left))
                    if not data:
                        raise OSError("the host closed the connection")
                    output.write(data)
                    left -= len(data)
            connection.sendall(b"ok\n")
    except OSError as error:
        log(f"receiving failed: {error}")
        try:
            connection.sendall(f"error {error}\n".encode())
        except OSError:
            pass
    finally:
        connection.close()


def main():
    # Not for the login screen's own user or other system users.
    if os.getuid() < 1000:
        return
    if not hasattr(socket, "AF_VSOCK"):
        sys.exit("This Python has no AF_VSOCK support")
    listener = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
    listener.bind((socket.VMADDR_CID_ANY, PORT))
    listener.listen(8)
    log(f"listening for files on vsock port {PORT}")
    while True:
        connection, peer = listener.accept()
        # Only the host may use this, not another process in the guest.
        if peer[0] != socket.VMADDR_CID_HOST:
            connection.close()
            continue
        threading.Thread(target=receive, args=(connection,), daemon=True).start()


if __name__ == "__main__":
    main()
