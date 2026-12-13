#!/usr/bin/env python3
"""Gracefully pause a running fah-client, then report that folding stopped.

The peak-hours pause window (common/folding-at-home-native.nix) used to just
`systemctl stop fah-client.service`, and v8.5.6's SIGINT path wedged: the
FahCore children caught the signal, said "Exiting, please wait. . ." and never
exited, while the client spammed `Core did not shutdown gracefully, killing
process` at ~4 lines/s for the full TimeoutStopSec=120 until systemd SIGKILLed
it (haswellatx-nixos, 2026-12-12 10:00:03 -> 10:02:03, result 'timeout'). The
SIGKILL left the three in-flight WUs in the client DB in a state every later
reload loaded but never advanced: zero `Completed ... steps` lines from the
Dec 12 14:00 restart through the reboot 26 hours later, while the unit burned
`2d 9h` CPU. Pausing through the same websocket API the Web Control uses
(the `Machine state pause` path) shuts the slots down under the client's own
control, so the later `systemctl stop` finds an idle client and exits cleanly.

Usage: fah-pause [HOST:PORT]   (default 127.0.0.1:7396)
Exits 0 once the client reports a state other than "fold", 1 when the client
was unreachable or never left "fold" within the budget — the caller stops the
unit either way, so 1 is "stop the hard way", not a failure to act.
"""

import json
import sys
import time

import websocket


def pause(addr, connect_secs=10, pause_secs=90):
    """Send the default group's pause and wait until the client stops folding."""
    deadline = time.time() + connect_secs
    while True:
        try:
            ws = websocket.create_connection(f"ws://{addr}/api/websocket", timeout=10)
            break
        except (OSError, websocket.WebSocketException):
            if time.time() >= deadline:
                raise
            # Normal at a window edge if the unit is mid-start; keep trying
            # for the short budget, then let main() report and the caller
            # stop anyway (an inactive unit needs no pause at all).
            time.sleep(2)

    # Same shape as fah-provision's config frame: empty group key = the
    # default resource group. True = paused, the inverse of its False.
    ws.send(
        json.dumps(
            {
                "cmd": "config",
                "config": {"groups": {"": {"paused": True}}},
            }
        )
    )

    # The connection pushes the full client state, then updates as it
    # changes; "fold" -> "pause" is the log's `Machine state pause`.
    stop_by = time.time() + pause_secs
    while True:
        try:
            state = json.loads(ws.recv()).get("state", "")
        except websocket.WebSocketException:
            state = ""
        if state and state != "fold":
            ws.close()
            return state
        if time.time() >= stop_by:
            ws.close()
            raise TimeoutError(f"still {state or 'folding'} after {pause_secs}s")


def main():
    addr = sys.argv[1] if len(sys.argv) > 1 else "127.0.0.1:7396"
    try:
        state = pause(addr)
    except (OSError, TimeoutError, websocket.WebSocketException) as err:
        print(f"could not pause fah-client on {addr}: {err}", file=sys.stderr)
        return 1
    print(f"fah-client state: {state}")


if __name__ == "__main__":
    sys.exit(main())
