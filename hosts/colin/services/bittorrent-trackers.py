#!/usr/bin/env python3
"""Idempotently set qBittorrent 5.x public tracker preferences.

qBittorrent 5.3 reads these settings from ``[BitTorrent]`` and stores
AdditionalTrackers with escaped newline separators. Remove stale values from
both that section and the legacy ``[Session]`` section so they cannot override
the generated configuration. No credentials are read or printed.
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
        "Session\\AdditionalTrackers=" + "\\n".join(TRACKERS),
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

    bittorrent = next(
        (i for i, line in enumerate(out) if line.strip() == "[BitTorrent]"), None
    )
    if bittorrent is None:
        out = ["[BitTorrent]", *block, *out]
    else:
        out[bittorrent + 1 : bittorrent + 1] = block
    with open(path, "w") as handle:
        handle.write("\n".join(out) + "\n")


if __name__ == "__main__":
    main()
