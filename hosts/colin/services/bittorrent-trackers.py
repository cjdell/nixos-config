#!/usr/bin/env python3
"""Idempotently set qBittorrent's public tracker preferences.

qBittorrent stores AdditionalTrackers as a multiline value, so this updates the
configuration without leaving stale tracker lines behind. No credentials are
read or printed.
"""

import sys


TRACKERS = [
    "udp://tracker.opentrackr.org:1337/announce",
    "udp://tracker.openbittorrent.com:6969/announce",
    "udp://exodus.desync.com:6969/announce",
    "udp://www.torrent.eu.org:451/announce",
    "udp://tracker.torrent.eu.org:451/announce",
    "udp://open.tracker.cl:1337/announce",
    "udp://explodie.org:6969/announce",
    "udp://tracker.internetwarriors.net:1337/announce",
    "udp://tracker.leechers-paradise.org:6969/announce",
    "udp://coppersurfer.tk:6969/announce",
    "udp://tracker.zer0day.to:1337/announce",
    "udp://tracker.dler.io:6969/announce",
    "udp://tracker.tiny-vps.com:6969/announce",
    "udp://open.demonii.com:1337/announce",
    "udp://tracker.ccfc.sub.org:6969/announce",
    "udp://tracker.istole.it:1337/announce",
    "udp://tracker.alethium.org:6969/announce",
    "udp://tracker.tuxis.com:6969/announce",
]


def main():
    path = sys.argv[1]
    block = [
        "Session\\AddTrackersEnabled=true",
        "Session\\AdditionalTrackers=" + TRACKERS[0],
        *TRACKERS[1:],
        "Session\\AnnounceToAllTrackers=true",
        "Session\\AnnounceToAllTiers=true",
    ]
    try:
        with open(path) as handle:
            lines = handle.read().splitlines()
    except FileNotFoundError:
        lines = []

    out = []
    skip_additional = False
    for line in lines:
        if line.startswith(
            (
                "Session\\AddTrackersEnabled=",
                "Session\\AnnounceToAllTrackers=",
                "Session\\AnnounceToAllTiers=",
            )
        ):
            continue
        if line.startswith("Session\\AdditionalTrackers="):
            skip_additional = True
            continue
        if skip_additional:
            if line.startswith(("Session\\", "[")):
                skip_additional = False
            else:
                continue
        out.append(line)

    session = next(
        (i for i, line in enumerate(out) if line.strip() == "[Session]"), None
    )
    if session is None:
        out = ["[Session]", *block, *out]
    else:
        out[session + 1 : session + 1] = block
    with open(path, "w") as handle:
        handle.write("\n".join(out) + "\n")


if __name__ == "__main__":
    main()
