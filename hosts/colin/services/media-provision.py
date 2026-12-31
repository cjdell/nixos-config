#!/usr/bin/env python3
"""Idempotently provision Colin's Jellyfin/Seerr/*Arr/qBittorrent stack.

All credentials come from sops runtime files. No token, password, or API key is
printed or written to the Nix store. The service runs after the containers and
Kanidm so first boot needs no browser-driven account setup.
"""

import argparse
import copy
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET

ROOT = Path("/electronerds/ds-private")
KANIDM_URL = "https://kanidm.electronerds.com"
JELLYFIN = "http://127.0.0.1:8096"
SEERR = "http://127.0.0.1:18089"
QBIT = "http://10.88.0.94:8005"
ARR = {
    "radarr": ("http://127.0.0.1:17878", "/api/v3", ROOT / "radarr/config/config.xml", "podman-radarr.service"),
    "sonarr": ("http://127.0.0.1:18989", "/api/v3", ROOT / "sonarr/config/config.xml", "podman-sonarr.service"),
    "prowlarr": ("http://127.0.0.1:19696", "/api/v1", ROOT / "prowlarr/config/config.xml", "podman-prowlarr.service"),
}


def log(message):
    print("media-provision: " + message, flush=True)


def http(method, url, body=None, headers=None, timeout=30, allowed=(200, 201, 202, 204)):
    data = None if body is None else json.dumps(body).encode()
    request_headers = dict(headers or {})
    if data is not None:
        request_headers["Content-Type"] = "application/json"
    request = urllib.request.Request(url, data=data, headers=request_headers, method=method)
    try:
        with urllib.request.urlopen(request, timeout=timeout) as response:
            raw = response.read()
            if response.status not in allowed:
                raise RuntimeError(f"{method} {url} returned {response.status}")
            return response.status, raw
    except urllib.error.HTTPError as error:
        if error.code in allowed:
            return error.code, error.read()
        raise RuntimeError(f"{method} {url} returned HTTP {error.code}") from None
    except urllib.error.URLError as error:
        raise RuntimeError(f"{method} {url} is unreachable: {error.reason}") from None


def json_http(method, url, body=None, headers=None, timeout=30, allowed=(200, 201, 202, 204)):
    status, raw = http(method, url, body, headers, timeout, allowed)
    if not raw:
        return None
    try:
        return json.loads(raw)
    except json.JSONDecodeError:
        raise RuntimeError(f"{method} {url} returned non-JSON") from None


def wait_url(url, headers=None, timeout=120):
    deadline = time.time() + timeout
    last = None
    while time.time() < deadline:
        try:
            http("GET", url, headers=headers, timeout=5)
            return
        except RuntimeError as error:
            last = error
            time.sleep(2)
    raise RuntimeError(f"timed out waiting for {url}: {last}")


def restart(unit):
    subprocess.run(["/run/current-system/sw/bin/systemctl", "restart", unit], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def stop(unit):
    subprocess.run(["/run/current-system/sw/bin/systemctl", "stop", unit], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def kanidm_token(cli, password_file):
    password = Path(password_file).read_text().strip()
    with tempfile.TemporaryDirectory(prefix="media-kanidm-") as home:
        env = os.environ.copy()
        env.update({
            "HOME": home,
            "KANIDM_URL": KANIDM_URL,
            "KANIDM_NAME": "idm_admin",
            "KANIDM_ACCEPT_INVALID_CERTS": "true",
            "KANIDM_PASSWORD": password,
        })

        def run(args, check=True):
            result = subprocess.run([cli, *args], env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            if check and result.returncode:
                raise RuntimeError("kanidm CLI operation failed: " + " ".join(args[:2]))
            return result

        run(["login", "--name", "idm_admin"])
        exists = run(["service-account", "get", "media-provision", "--name", "idm_admin"], check=False)
        if exists.returncode:
            run(["service-account", "create", "media-provision", "Media Provisioning", "idm_admin", "--name", "idm_admin"])
        run(["group", "add-members", "admins", "media-provision", "--name", "idm_admin"])
        result = run(["service-account", "api-token", "generate", "media-provision", "media-provision", "--name", "idm_admin", "--compact"])
        lines = [line.strip() for line in result.stdout.splitlines() if line.strip()]
        if not lines:
            raise RuntimeError("kanidm returned no service-account token")
        return lines[-1]


def jellyfin_bootstrap(subject_token):
    form = urllib.parse.urlencode({
        "grant_type": "urn:ietf:params:oauth:grant-type:token-exchange",
        "client_id": "jellyfin",
        "subject_token": subject_token,
        "subject_token_type": "urn:ietf:params:oauth:token-type:access_token",
        "audience": "jellyfin",
        "scope": "openid profile groups email",
    }).encode()
    request = urllib.request.Request(KANIDM_URL + "/oauth2/token", data=form)
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            tokens = json.load(response)
    except urllib.error.HTTPError as error:
        raise RuntimeError(f"Kanidm token exchange returned HTTP {error.code}") from None
    device = {
        "IdToken": tokens["id_token"],
        "DeviceID": "media-provision",
        "DeviceName": "media-provision",
        "AppName": "media-provision",
        "AppVersion": "1.0",
    }
    result = json_http("POST", JELLYFIN + "/sso/OID/DeviceAuth/jellyfin", device, {"Content-Type": "application/json"})
    headers = {"X-Emby-Token": result["AccessToken"]}
    keys = json_http("GET", JELLYFIN + "/Auth/Keys", headers=headers) or {}
    items = keys.get("Items", [])
    key = next((item.get("AccessToken") for item in items if item.get("AppName") == "Seerr"), None)
    if not key:
        http("POST", JELLYFIN + "/Auth/Keys?App=Seerr", headers=headers)
        keys = json_http("GET", JELLYFIN + "/Auth/Keys", headers=headers) or {}
        key = next((item.get("AccessToken") for item in keys.get("Items", []) if item.get("AppName") == "Seerr"), None)
    if not key:
        raise RuntimeError("Jellyfin did not return a Seerr API key")
    user = result["User"]
    return user, key


def seed_seerr(user, jellyfin_key):
    config = ROOT / "seerr/config"
    database = config / "db/db.sqlite3"
    deadline = time.time() + 120
    while time.time() < deadline:
        if database.exists():
            try:
                connection = sqlite3.connect(database, timeout=10)
                tables = connection.execute("SELECT name FROM sqlite_master WHERE type='table'").fetchall()
                if any(row[0] == "user" for row in tables):
                    connection.close()
                    break
                connection.close()
            except sqlite3.Error:
                pass
        time.sleep(2)
    else:
        raise RuntimeError("Seerr database did not initialize")

    connection = sqlite3.connect(database, timeout=30)
    try:
        columns = {row[1] for row in connection.execute('PRAGMA table_info("user")')}
        row = connection.execute('SELECT * FROM "user" WHERE id=1').fetchone()
        values = {
            "email": user["Name"],
            "jellyfinUsername": user["Name"],
            "jellyfinUserId": user["Id"],
            "jellyfinDeviceId": "BOT_seerr",
            "jellyfinAuthToken": jellyfin_key,
            "permissions": 2,
            "userType": 3,
            "avatar": "/avatarproxy/" + user["Id"],
        }
        values = {key: value for key, value in values.items() if key in columns}
        if row is None:
            values["id"] = 1
            for timestamp in ("createdAt", "updatedAt"):
                if timestamp in columns:
                    values[timestamp] = time.strftime("%Y-%m-%d %H:%M:%S", time.gmtime())
            names = list(values)
            connection.execute(
                'INSERT INTO "user" (' + ",".join('"' + name + '"' for name in names) + ") VALUES (" + ",".join("?" for _ in names) + ")",
                [values[name] for name in names],
            )
        else:
            assignments = []
            params = []
            for name, value in values.items():
                assignments.append('"' + name + '"=?')
                params.append(value)
            params.append(1)
            connection.execute('UPDATE "user" SET ' + ",".join(assignments) + " WHERE id=?", params)
        connection.commit()
    finally:
        connection.close()
    log("seeded the single Seerr administrator")


def seerr_call(method, path, body=None):
    key = (Path(os.environ["SEERR_API_KEY_FILE"])).read_text().strip()
    return json_http(method, SEERR + path, body, {"X-API-Key": key})


def arr_key(app):
    root = ET.parse(ARR[app][2]).getroot()
    node = root.find("ApiKey")
    if node is None or not node.text:
        raise RuntimeError(f"{app} has no API key")
    return node.text


def arr_call(app, method, path, body=None, api=None):
    base, prefix, _, _ = ARR[app]
    return json_http(method, base + prefix + path, body, {"X-Api-Key": arr_key(app)})


def external_auth(app):
    path = ARR[app][2]
    before = path.read_bytes()
    root = ET.parse(path).getroot()
    changed = False
    for tag, value in (("AuthenticationMethod", "External"), ("AuthenticationRequired", "Enabled")):
        node = root.find(tag)
        if node is None:
            node = ET.SubElement(root, tag)
            changed = True
        elif node.text != value:
            node.text = value
            changed = True
    if not changed:
        return
    ET.indent(root, space="  ")
    stat = path.stat()
    fd, temporary = tempfile.mkstemp(prefix=path.name + ".", dir=path.parent)
    with os.fdopen(fd, "wb") as stream:
        ET.ElementTree(root).write(stream, encoding="utf-8", xml_declaration=True)
    os.chmod(temporary, stat.st_mode & 0o777)
    os.chown(temporary, stat.st_uid, stat.st_gid)
    os.replace(temporary, path)
    restart(ARR[app][3])


def arr_ready(app):
    external_auth(app)
    wait_url(ARR[app][0] + ARR[app][1] + "/system/status", {"X-Api-Key": arr_key(app)})


def ensure_rootfolder(app, path):
    existing = arr_call(app, "GET", "/rootfolder") or []
    if not any(item.get("path") == path for item in existing):
        arr_call(app, "POST", "/rootfolder", {"path": path})


def ensure_download_client(app, password):
    schema = arr_call(app, "GET", "/downloadclient/schema") or []
    template = next((item for item in schema if item.get("implementation", "").lower() == "qbittorrent"), None)
    if template is None:
        raise RuntimeError(f"{app} has no qBittorrent download-client schema")
    payload = copy.deepcopy(template)
    payload.update({"name": "qBittorrent", "enable": True, "protocol": "torrent", "priority": 1, "removeCompletedDownloads": False, "removeFailedDownloads": False})
    category = "radarr" if app == "radarr" else "sonarr"
    for field in payload.get("fields", []):
        name = field.get("name", "")
        lower = name.lower()
        value = None
        if lower == "host":
            value = "10.88.0.94"
        elif lower == "port":
            value = 8005
        elif lower in ("usessl", "ssl"):
            value = False
        elif lower == "urlbase":
            value = ""
        elif lower in ("apikey", "api_key"):
            value = ""
        elif lower == "username":
            value = "admin"
        elif lower == "password":
            value = password
        elif lower in ("moviecategory", "tvcategory"):
            value = category if lower == "moviecategory" else "tv-sonarr"
        elif "importedcategory" in lower:
            value = ""
        if value is not None:
            field["value"] = value
    existing = arr_call(app, "GET", "/downloadclient") or []
    current = next((item for item in existing if item.get("implementation", "").lower() == "qbittorrent"), None)
    if current:
        payload["id"] = current["id"]
        arr_call(app, "PUT", f"/downloadclient/{current['id']}?forceSave=true", payload)
    else:
        arr_call(app, "POST", "/downloadclient?forceSave=true", payload)


def ensure_applications():
    schema = arr_call("prowlarr", "GET", "/applications/schema") or []
    existing = arr_call("prowlarr", "GET", "/applications") or []
    for app, address, categories in (
        ("radarr", "http://10.88.0.91:7878", [2000, 2010, 2020, 2030, 2040, 2045, 2050, 2060, 2070, 2080, 2090, 8000]),
        ("sonarr", "http://10.88.0.92:8989", [5000, 5010, 5020, 5030, 5040, 5045, 5050, 5090, 8000]),
    ):
        implementation = app.title()
        template = next((item for item in schema if item.get("implementation") == implementation), None)
        if template is None:
            raise RuntimeError(f"Prowlarr has no {implementation} application schema")
        payload = copy.deepcopy(template)
        payload.update({"name": implementation, "syncLevel": 2, "enable": True})
        for field in payload.get("fields", []):
            name = field.get("name", "")
            if name == "prowlarrUrl":
                field["value"] = "http://10.88.0.93:9696"
            elif name == "baseUrl":
                field["value"] = address
            elif name == "apiKey":
                field["value"] = arr_key(app)
            elif name == "syncCategories":
                field["value"] = categories
        current = next((item for item in existing if item.get("name") == implementation), None)
        if current:
            current_fields = {field.get("name"): field.get("value") for field in current.get("fields", [])}
            desired_fields = {field.get("name"): field.get("value") for field in payload.get("fields", [])}
            watched = ("prowlarrUrl", "baseUrl", "apiKey", "syncCategories", "animeSyncCategories")
            unchanged = current.get("syncLevel") in (2, "fullSync", "FullSync") and current.get("enable", True) and all(
                name not in desired_fields or current_fields.get(name) == desired_fields[name]
                for name in watched
            )
            if unchanged:
                continue
            arr_call("prowlarr", "PUT", f"/applications/{current['id']}?forceSave=true", payload)
        else:
            arr_call("prowlarr", "POST", "/applications?forceSave=true", payload)


def arr_profiles(app):
    profiles = arr_call(app, "GET", "/qualityprofile") or []
    if not profiles:
        raise RuntimeError(f"{app} has no initial quality profile")
    return profiles[0]


def configure_arr(app, password):
    arr_ready(app)
    ensure_rootfolder(app, "/media/Movies" if app == "radarr" else "/media/TV")
    ensure_download_client(app, password)
    return arr_profiles(app)


def configure_prowlarr():
    arr_ready("prowlarr")
    profiles = arr_call("prowlarr", "GET", "/appprofile") or []
    if profiles:
        profile = profiles[0]
    else:
        template = arr_call("prowlarr", "GET", "/appprofile/schema") or {}
        template.update({"name": "Standard", "enableRss": True, "enableAutomaticSearch": True, "enableInteractiveSearch": True, "minimumSeeders": 5})
        arr_call("prowlarr", "POST", "/appprofile", template)
        profiles = arr_call("prowlarr", "GET", "/appprofile") or []
        if not profiles:
            raise RuntimeError("Prowlarr did not create its Standard app profile")
        profile = profiles[0]

    wanted = {
        "the pirate bay",
        "limetorrents",
        "yts",
        "torrent9",
        "torrentdownload",
        "magnetdownload",
        "catorrent",
        "world-torrent",
        "kickasstorrents.ws",
    }
    templates = arr_call("prowlarr", "GET", "/indexer/schema") or []
    existing = arr_call("prowlarr", "GET", "/indexer") or []
    for template in templates:
        name = template.get("name", "")
        if name.casefold() not in wanted:
            continue
        payload = copy.deepcopy(template)
        payload.update({"enable": True, "appProfileId": profile["id"], "priority": 25})
        # Cardigann definitions all share one implementation name, so reconcile
        # by the unique indexer name rather than overwriting every definition.
        current = next((item for item in existing if item.get("name", "").casefold() == name.casefold()), None)
        if current:
            if current.get("enable") and current.get("appProfileId") == profile["id"] and current.get("priority") == 25:
                continue
            arr_call("prowlarr", "PUT", f"/indexer/{current['id']}?forceSave=true", payload)
        else:
            arr_call("prowlarr", "POST", "/indexer?forceSave=true", payload)
            existing = arr_call("prowlarr", "GET", "/indexer") or []
        log(f"enabled public indexer {name}")
    # Creating or changing an application/indexer triggers Prowlarr's sync
    # automatically. Avoid a second command here: concurrent create + command
    # syncs can otherwise submit duplicate remote indexer names.
    ensure_applications()


def configure_seerr(jellyfin_key, radarr_profile, sonarr_profile):
    seerr_call("POST", "/api/v1/settings/main", {
        "mediaServerType": 2, "localLogin": False,
        "mediaServerLogin": False, "newPlexLogin": False,
    })
    seerr_call("POST", "/api/v1/settings/initialize", {})
    desired = {
        "ip": "10.88.0.1", "port": 8096, "useSsl": False, "urlBase": "",
        "externalHostname": "https://tv.electronerds.com", "apiKey": jellyfin_key,
    }
    current = seerr_call("GET", "/api/v1/settings/jellyfin") or {}
    if any(current.get(key) != value for key, value in desired.items()):
        # Avoid testing the connection on every activation when the settings are
        # already correct. A container restart can make that test transiently fail.
        wait_url(JELLYFIN + "/System/Info/Public")
        seerr_call("POST", "/api/v1/settings/jellyfin", desired)
    seerr_call("POST", "/api/v1/settings/jellyfin/library/sync", {})
    libraries = seerr_call("GET", "/api/v1/settings/jellyfin/library") or []
    for library in libraries:
        if library.get("type") in ("movie", "show"):
            seerr_call("PUT", "/api/v1/settings/jellyfin/library/" + str(library["id"]), {"enabled": True})

    for app, profile, root, external in (
        ("radarr", radarr_profile, "/media/Movies", "https://radarr.electronerds.com"),
        ("sonarr", sonarr_profile, "/media/TV", "https://sonarr.electronerds.com"),
    ):
        payload = {
            "name": app.title(), "hostname": "10.88.0.91" if app == "radarr" else "10.88.0.92",
            "port": 7878 if app == "radarr" else 8989, "apiKey": arr_key(app),
            "useSsl": False, "baseUrl": "", "activeProfileId": profile["id"],
            "activeProfileName": profile.get("name", ""), "activeDirectory": root,
            "tags": [], "is4k": False, "isDefault": True, "externalUrl": external,
            "syncEnabled": True, "preventSearch": False, "tagRequests": False, "overrideRule": [],
        }
        if app == "radarr":
            payload["minimumAvailability"] = "released"
        else:
            payload.update({"seriesType": "standard", "animeSeriesType": "standard", "enableSeasonFolders": True, "monitorNewItems": "all"})
        existing = seerr_call("GET", "/api/v1/settings/" + app) or []
        current = next((item for item in existing if item.get("hostname") == payload["hostname"]), None)
        if current:
            # Seerr's OpenAPI schema marks id read-only; it belongs in the URL,
            # not in the JSON body.
            seerr_call("PUT", f"/api/v1/settings/{app}/{current['id']}", payload)
        else:
            seerr_call("POST", "/api/v1/settings/" + app, payload)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--kanidm-cli", required=True)
    parser.add_argument("--kanidm-password-file", required=True)
    parser.add_argument("--seerr-api-key-file", required=True)
    parser.add_argument("--qbit-password-file", required=True)
    args = parser.parse_args()
    os.environ["SEERR_API_KEY_FILE"] = args.seerr_api_key_file

    subject = kanidm_token(args.kanidm_cli, args.kanidm_password_file)
    user, jellyfin_key = jellyfin_bootstrap(subject)
    log("obtained a Jellyfin administrator session and Seerr API key")

    wait_url(SEERR + "/api/v1/status")
    stop("podman-seerr.service")
    try:
        seed_seerr(user, jellyfin_key)
    finally:
        restart("podman-seerr.service")
    wait_url(SEERR + "/api/v1/status")
    seerr_call("GET", "/api/v1/auth/me")

    password = Path(args.qbit_password_file).read_text().strip()
    radarr_profile = configure_arr("radarr", password)
    sonarr_profile = configure_arr("sonarr", password)
    configure_prowlarr()
    configure_seerr(jellyfin_key, radarr_profile, sonarr_profile)

    # Verify the qBittorrent login without logging its password.
    form = urllib.parse.urlencode({"username": "admin", "password": password}).encode()
    request = urllib.request.Request(QBIT + "/api/v2/auth/login", data=form, headers={"Content-Type": "application/x-www-form-urlencoded", "X-Requested-With": "XMLHttpRequest"})
    with urllib.request.urlopen(request, timeout=30):
        pass
    log("provisioning complete")


if __name__ == "__main__":
    main()
