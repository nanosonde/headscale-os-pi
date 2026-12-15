#!/usr/bin/env python3
"""Drive a QEMU serial console over its unix socket (smoketest helper).

    serial-console.py <socket> STEP...

Steps, run in order:
    send:TEXT          send TEXT; "\\r" in TEXT is a carriage return (Enter)
    expect:REGEX       wait up to 60 s until REGEX appears in new output
    absent:SEC:REGEX   fail if REGEX appears in new output within SEC seconds

ANSI escape sequences are removed before matching. Exit status 0 if every step
passed; otherwise 1, with the step and the end of the transcript on stderr.
"""
import re
import select
import socket
import sys
import time

EXPECT_TIMEOUT = 60
ANSI = re.compile(rb"\x1b\[[0-9;?]*[A-Za-z]")


def main() -> int:
    if len(sys.argv) < 3:
        print(__doc__, file=sys.stderr)
        return 2
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    sock.connect(sys.argv[1])
    sock.setblocking(False)
    buf = b""   # all output, escape sequences removed
    pos = 0     # matching starts here (after the previous match / send)

    def read_for(seconds: float) -> None:
        nonlocal buf
        end = time.monotonic() + seconds
        while True:
            left = end - time.monotonic()
            if left <= 0:
                return
            ready, _, _ = select.select([sock], [], [], min(left, 0.5))
            if ready:
                data = sock.recv(65536)
                if not data:
                    return
                buf += ANSI.sub(b"", data)
                return

    def fail(step: str) -> int:
        tail = buf[-1500:].decode("utf-8", "replace")
        print(f"serial-console: step failed: {step}\n--- transcript (end) ---\n{tail}\n---", file=sys.stderr)
        return 1

    for step in sys.argv[2:]:
        kind, _, arg = step.partition(":")
        if kind == "send":
            read_for(0.2)
            pos = len(buf)
            sock.sendall(arg.replace("\\r", "\r").encode())
        elif kind == "expect":
            rx = re.compile(arg.encode())
            end = time.monotonic() + EXPECT_TIMEOUT
            while True:
                m = rx.search(buf, pos)
                if m:
                    pos = m.end()
                    break
                if time.monotonic() > end:
                    return fail(step)
                read_for(end - time.monotonic())
        elif kind == "absent":
            sec, _, rxs = arg.partition(":")
            rx = re.compile(rxs.encode())
            end = time.monotonic() + float(sec)
            while time.monotonic() < end:
                read_for(end - time.monotonic())
            if rx.search(buf, pos):
                return fail(step)
        else:
            print(f"serial-console: unknown step {step}", file=sys.stderr)
            return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
