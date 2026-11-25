#!/usr/bin/env python3
"""Supervise a fixed verifier command independently of the entrypoint."""
import os
import signal
import subprocess
import sys
import time


def supervise(command, timeout):
    process = None
    interrupted = None

    def interrupt(signum, frame):
        nonlocal interrupted
        if interrupted is None:
            interrupted = signum

    for signum in (signal.SIGINT, signal.SIGTERM):
        signal.signal(signum, interrupt)
    deadline = time.monotonic() + timeout
    try:
        process = subprocess.Popen(command, start_new_session=True)
        while interrupted is None:
            remaining = max(0, deadline - time.monotonic())
            try:
                code = process.wait(timeout=min(0.2, remaining))
            except subprocess.TimeoutExpired:
                if time.monotonic() < deadline:
                    continue
                print(f'Verification worker exceeded its {timeout:g}s timeout', file=sys.stderr, flush=True)
                return 124
            return code if code >= 0 else 128 - code
        return 128 + interrupted
    finally:
        if process is not None and process.poll() is None:
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            process.wait()


if __name__ == '__main__':
    # The inherited open file description holds the checkout lock until we exit.
    os.fstat(int(sys.argv[1]))
    sys.exit(supervise(sys.argv[3:], float(sys.argv[2])))
