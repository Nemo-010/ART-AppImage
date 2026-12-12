#!/usr/bin/env python3
"""Minimal stand-in for Android's logd, just enough to read ART's log.

A device build of ART sends every LOG(ERROR) to /dev/socket/logdw and nowhere
else, so without a logd an abort is completely silent. A normal user cannot
create /dev/socket/logdw, so the AppRun (or a private mount namespace) has to
point that path at this socket.

    ./fakelogd.py /path/to/logdw &
"""

import os
import socket
import sys

path = sys.argv[1]
kind = {"dgram": socket.SOCK_DGRAM, "stream": socket.SOCK_STREAM}[
    sys.argv[2] if len(sys.argv) > 2 else "dgram"]

try:
    os.unlink(path)
except FileNotFoundError:
    pass

srv = socket.socket(socket.AF_UNIX, kind)
srv.bind(path)
os.chmod(path, 0o666)
print(f"fakelogd: listening on {path}", flush=True)


def emit(data):
    text = "".join(chr(b) if 32 <= b < 127 or b in (9, 10) else " " for b in data)
    text = " ".join(text.split())
    if text:
        print(text, flush=True)


if kind == socket.SOCK_DGRAM:
    while True:
        emit(srv.recv(65536))
else:
    srv.listen(8)
    while True:
        conn, _ = srv.accept()
        while True:
            try:
                data = conn.recv(65536)
            except OSError:
                break
            if not data:
                break
            emit(data)
        conn.close()
