#!/usr/bin/env python3
"""Reconcile Seerr's non-secret runtime settings before each start.

The API key is read from the sops secret file only at runtime. Seerr's browser
login remains disabled; nginx-sso and the API-key bridge are the access boundary.
"""

import json
from pathlib import Path
import sys


def main():
    path = Path(sys.argv[1])
    with path.open() as handle:
        settings = json.load(handle)

    jobs = settings.setdefault("jobs", {})
    jobs.setdefault("availability-sync", {})["schedule"] = "0 */5 * * * *"

    main_settings = settings.setdefault("main", {})
    main_settings["mediaServerType"] = 2  # Jellyfin
    main_settings["localLogin"] = False
    main_settings["mediaServerLogin"] = False
    main_settings["newPlexLogin"] = False
    if len(sys.argv) > 2:
        main_settings["apiKey"] = Path(sys.argv[2]).read_text().strip()
    settings.setdefault("public", {})["initialized"] = True

    jellyfin = settings.setdefault("jellyfin", {})
    jellyfin["ip"] = "10.88.0.1"
    jellyfin["port"] = 8096
    jellyfin["useSsl"] = False
    jellyfin["urlBase"] = ""
    jellyfin["externalHostname"] = "https://tv.electronerds.com"

    with path.open("w") as handle:
        json.dump(settings, handle, indent=2)
        handle.write("\n")


if __name__ == "__main__":
    main()
