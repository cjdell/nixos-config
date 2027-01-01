#!/usr/bin/env python3
"""Periodically request missing, monitored Sonarr episodes.

Sonarr's series-wide search can reject valid releases as "wrong season" or
"episode wasn't requested". This job uses EpisodeSearch for missing monitored
episodes that are not already queued, so automatic downloads can make progress
without manual intervention. It never grabs releases or changes indexers.
"""

import argparse
import datetime as dt
import json
import urllib.request
import xml.etree.ElementTree as ET

SONARR_URL = "http://127.0.0.1:18989"
CONFIG_PATH = "/electronerds/ds-private/sonarr/config/config.xml"
MIN_SEARCH_AGE_SECONDS = 900


def api_key():
    return ET.parse(CONFIG_PATH).getroot().findtext("ApiKey")


def request(method, path, body=None):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(
        SONARR_URL + path,
        data=data,
        method=method,
        headers={"X-Api-Key": api_key(), "Content-Type": "application/json"},
    )
    with urllib.request.urlopen(req, timeout=30) as response:
        raw = response.read()
        return json.loads(raw) if raw else None


def parse_time(value):
    if not value:
        return 0
    try:
        return dt.datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp()
    except ValueError:
        return 0


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--series-id", type=int)
    args = parser.parse_args()

    now = dt.datetime.now(dt.timezone.utc).timestamp()
    series = request("GET", "/api/v3/series")
    if args.series_id is not None:
        series = [s for s in series if s.get("id") == args.series_id]
    queue = request("GET", "/api/v3/queue").get("records", [])
    queued_episodes = {
        q.get("episodeId") for q in queue if q.get("seriesId") is not None
    }

    for item in series:
        if not item.get("monitored"):
            continue
        episodes = request("GET", f"/api/v3/episode?seriesId={item['id']}")
        eligible = []
        for episode in episodes:
            if not episode.get("monitored") or episode.get("hasFile"):
                continue
            if episode.get("id") in queued_episodes:
                continue
            air_date = parse_time(episode.get("airDateUtc"))
            if air_date and air_date > now:
                continue
            last_search = parse_time(episode.get("lastSearchTime"))
            if now - last_search < MIN_SEARCH_AGE_SECONDS:
                continue
            eligible.append(episode["id"])
        if not eligible:
            continue
        if args.dry_run:
            print(f"dry-run: series {item['id']} ({item.get('title')}) episodes {eligible}")
            continue
        request(
            "POST",
            "/api/v3/command",
            {"name": "EpisodeSearch", "seriesId": item["id"], "episodeIds": eligible},
        )
        print(f"Triggered EpisodeSearch for series {item['id']} episodes {eligible}")


if __name__ == "__main__":
    main()
