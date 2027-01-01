#!/usr/bin/env python3
"""Recover stalled *Arr torrents without deleting media files.

Only qBittorrent torrents linked to a Sonarr/Radarr queue entry are eligible.
Two failure shapes are recovered:

1. Hard-stalled: ``metaDL``/``stalledDL`` with no seeds and no speed.
2. Crawling: ``downloading`` with at most ``CRAWL_SEED_MAX`` seeds and a
   speed below ``CRAWL_SPEED_MAX`` for at least ``--crawl-min-age`` seconds.
   A 1-2 seed release trickling at a few KB/s would otherwise sit in the queue
   for weeks; it is retried like a dead torrent instead.

Active downloads, near-complete downloads, completed torrents, and unrelated
user torrents are ignored. The failed release is blocklisted (files are never
deleted) so the next *Arr search chooses another release.
"""

import argparse
import datetime as dt
import http.cookiejar
import json
import os
import urllib.error
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET
from pathlib import Path

QBIT_URL = "http://10.88.0.94:8005"
ARR = {
    "sonarr": ("http://127.0.0.1:18989", "/electronerds/ds-private/sonarr/config/config.xml"),
    "radarr": ("http://127.0.0.1:17878", "/electronerds/ds-private/radarr/config/config.xml"),
}
MIN_AGE_DEFAULT = 1800
# A "crawling" download: fewer seeds than this and slower than CRAWL_SPEED_MAX
# for CRAWL_AGE seconds is treated as effectively dead and retried.
CRAWL_SEED_MAX = 2
CRAWL_SPEED_MAX = 5120
CRAWL_AGE_DEFAULT = 3600


def arr_key(config_path):
    return ET.parse(config_path).getroot().findtext("ApiKey")


def arr_request(app, method, path, body=None):
    base, config_path = ARR[app]
    headers = {"X-Api-Key": arr_key(config_path)}
    data = None
    if body is not None:
        data = json.dumps(body).encode()
        headers["Content-Type"] = "application/json"
    request = urllib.request.Request(base + path, data=data, headers=headers, method=method)
    with urllib.request.urlopen(request, timeout=45) as response:
        return response.status, response.read()


def arr_queue(app):
    records = []
    page = 1
    while True:
        _, raw = arr_request(app, "GET", f"/api/v3/queue?page={page}&pageSize=100")
        data = json.loads(raw)
        page_records = data.get("records", [])
        records.extend(page_records)
        if len(records) >= data.get("totalRecords", 0) or not page_records:
            return records
        page += 1


def qbit_client(password_file):
    jar = http.cookiejar.CookieJar()
    opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(jar))
    password = Path(password_file).read_text().strip()
    data = urllib.parse.urlencode({"username": "admin", "password": password}).encode()
    request = urllib.request.Request(
        QBIT_URL + "/api/v2/auth/login",
        data=data,
        headers={"Content-Type": "application/x-www-form-urlencoded", "X-Requested-With": "XMLHttpRequest"},
        method="POST",
    )
    with opener.open(request, timeout=45):
        pass
    return opener


def qbit_request(opener, method, path, data=None):
    request = urllib.request.Request(
        QBIT_URL + path,
        data=data,
        headers={"Content-Type": "application/x-www-form-urlencoded", "X-Requested-With": "XMLHttpRequest"},
        method=method,
    )
    with opener.open(request, timeout=45) as response:
        return response.status, response.read()


def parse_time(value):
    if not value:
        return 0
    try:
        return dt.datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp()
    except ValueError:
        return 0


def as_int(value):
    try:
        return int(value or 0)
    except (TypeError, ValueError):
        return 0


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--min-age", type=int, default=MIN_AGE_DEFAULT)
    parser.add_argument("--crawl-min-age", type=int, default=CRAWL_AGE_DEFAULT)
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument(
        "--password-file",
        default=os.environ.get("BITTORRENT_PASSWORD_FILE", "/run/secrets/qbittorrent_webui_password"),
    )
    args = parser.parse_args()

    opener = qbit_client(args.password_file)
    _, raw = qbit_request(opener, "GET", "/api/v2/torrents/info")
    torrents = json.loads(raw)
    by_hash = {t["hash"].lower(): t for t in torrents}

    queue_by_hash = {}
    for app in ARR:
        for record in arr_queue(app):
            download_id = (record.get("downloadId") or "").lower()
            if download_id:
                queue_by_hash.setdefault(download_id, []).append((app, record))

    candidates = []
    for torrent in torrents:
        download_hash = torrent["hash"].lower()
        records = queue_by_hash.get(download_hash, [])
        if not records:
            continue
        state = torrent.get("state")
        if state in ("metaDL", "stalledDL"):
            # A queue-linked torrent with no seeds or download speed is safe to
            # retry. Partial downloads are included; metadata-only torrents must
            # still have zero downloaded bytes. Never touch active transfers.
            # Leechers alone do not make a swarm healthy: a torrent with zero
            # seeds and no speed is stalled even when it has one or more leechers.
            if as_int(torrent.get("num_seeds")):
                continue
            if as_int(torrent.get("dlspeed")):
                continue
            if state == "metaDL" and as_int(torrent.get("downloaded")):
                continue
            if as_int(torrent.get("time_active")) < args.min_age:
                continue
        elif state == "downloading":
            # Crawling download: too few seeds to make progress in reasonable
            # time. Anything with real peer counts, real speed, or almost
            # finished is left alone.
            if as_int(torrent.get("num_seeds")) > CRAWL_SEED_MAX:
                continue
            if as_int(torrent.get("dlspeed")) >= CRAWL_SPEED_MAX:
                continue
            if float(torrent.get("progress") or 0) >= 0.95:
                continue
            if as_int(torrent.get("time_active")) < args.crawl_min_age:
                continue
        else:
            continue
        candidates.append((torrent, records))

    # Clean queue-only leftovers after an earlier partial recovery. Require old
    # metadata-only queue entries so a container restart cannot cause a false positive.
    cutoff = dt.datetime.now(dt.timezone.utc).timestamp() - args.min_age
    for download_hash, records in queue_by_hash.items():
        if download_hash in by_hash:
            continue
        if not all(
            as_int(record.get("size")) == 0
            and "metadata" in (record.get("errorMessage") or "").lower()
            and parse_time(record.get("added")) <= cutoff
            for _, record in records
        ):
            continue
        candidates.append((None, records))

    print(
        f"media-download-recovery: checked_torrents={len(torrents)} "
        f"queue_entries={sum(len(records) for records in queue_by_hash.values())} "
        f"candidates={len(candidates)}"
    )
    if not candidates:
        return

    for torrent, records in candidates:
        source = torrent or records[0][1]
        download_hash = (source.get("hash") or source.get("downloadId") or "").lower()
        title = source.get("name") or source.get("title") or download_hash
        print(f"media-download-recovery: candidate {title} hash={download_hash} dry_run={args.dry_run}")
        if args.dry_run:
            continue

        search_ids = set()
        for app, record in records:
            query = urllib.parse.urlencode(
                {
                    "removeFromClient": "false",
                    "blocklist": "true",
                    "skipRedownload": "true",
                    "changeCategory": "false",
                }
            )
            try:
                # Queue entries are removed and the release blocklisted before
                # the torrent is deleted, so the client sync cannot drop them
                # underneath us. A 404 means the entry is already gone.
                arr_request(app, "DELETE", f"/api/v3/queue/{record['id']}?{query}")
            except urllib.error.HTTPError as error:
                if error.code != 404:
                    raise
                print(f"media-download-recovery: {app} queue entry {record['id']} already gone")
            if app == "sonarr" and record.get("seriesId") is not None:
                search_ids.add((app, "SeriesSearch", record["seriesId"]))
            if app == "radarr" and record.get("movieId") is not None:
                search_ids.add((app, "MovieSearch", record["movieId"]))

        if torrent is not None:
            data = urllib.parse.urlencode({"hashes": download_hash, "deleteFiles": "false"}).encode()
            qbit_request(opener, "POST", "/api/v2/torrents/delete", data)

        for app, command, item_id in sorted(search_ids):
            body = {"name": command, "seriesId" if app == "sonarr" else "movieId": item_id}
            arr_request(app, "POST", "/api/v3/command", body)
            print(f"media-download-recovery: triggered {command} for {app} item {item_id}")


if __name__ == "__main__":
    try:
        main()
    except (OSError, urllib.error.URLError, ValueError, KeyError) as error:
        # Do not include response bodies or credentials in service logs.
        print(f"media-download-recovery: {type(error).__name__}: {error}")
        raise SystemExit(1)
