#!/usr/bin/env python3
"""Apply Colin's Polyfin native OIDC settings after first-admin setup.

The administrator credentials are read from a root-only JSON file. The Kanidm
client secret is read from the sops runtime file supplied on the command line.
Neither value is written to a Nix store path, environment variable, or log.
"""

import argparse
import http.cookiejar
import json
import os
import stat
import sys
import urllib.error
import urllib.request


PUBLIC_ADDRESS = "https://polyfin.electronerds.com"
PUBLIC_HOST = "polyfin.electronerds.com"
CALLBACK = PUBLIC_ADDRESS + "/admin/api/provider/callback"
ISSUER = "https://kanidm.electronerds.com/oauth2/openid/polyfin"
ADMIN_GROUP = "admins@kanidm.electronerds.com"
REQUIRED_PROXIES = ["127.0.0.1", "10.88.0.1"]


class Refused(Exception):
    pass


class ApiError(Exception):
    def __init__(self, status):
        super().__init__(status)
        self.status = status


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


class PolyfinClient:
    def __init__(self, base_url):
        self.base_url = base_url.rstrip("/")
        self.cookies = http.cookiejar.CookieJar()
        self.opener = urllib.request.build_opener(
            urllib.request.HTTPCookieProcessor(self.cookies), NoRedirect
        )

    def call(self, method, path, payload=None):
        data = None
        if payload is not None:
            data = json.dumps(payload).encode("utf-8")
        request = urllib.request.Request(
            self.base_url + path, data=data, method=method
        )
        request.add_header("Accept", "application/json")
        if data is not None:
            request.add_header("Content-Type", "application/json")
        try:
            with self.opener.open(request, timeout=30) as response:
                raw = response.read()
                if not raw:
                    return response.status, None
                try:
                    return response.status, json.loads(raw)
                except ValueError:
                    raise Refused("Polyfin returned an invalid JSON response") from None
        except urllib.error.HTTPError as error:
            # Do not read or print an error body: it can contain request data.
            error.close()
            raise ApiError(error.code) from None
        except urllib.error.URLError:
            raise Refused("cannot reach Polyfin on the loopback published port") from None


def read_credentials(path):
    try:
        mode = stat.S_IMODE(os.stat(path).st_mode)
        if mode & 0o077:
            raise Refused("administrator credentials file must be mode 0600")
        with open(path, "r", encoding="utf-8") as stream:
            credentials = json.load(stream)
    except Refused:
        raise
    except (OSError, ValueError):
        raise Refused("cannot read the administrator credentials file") from None
    if not isinstance(credentials, dict):
        raise Refused("administrator credentials file must contain a JSON object")
    name = credentials.get("name")
    password = credentials.get("password")
    if not isinstance(name, str) or not name or not isinstance(password, str) or not password:
        raise Refused("administrator credentials require non-empty name and password")
    return name, password


def read_oidc_secret(path):
    try:
        with open(path, "rb") as stream:
            raw = stream.read()
    except OSError:
        raise Refused("cannot read the sops OIDC client secret file") from None
    # sops files commonly end in one newline. Remove only line endings; do not
    # trim spaces or otherwise alter the credential.
    if raw.endswith(b"\n"):
        raw = raw[:-1]
    if raw.endswith(b"\r"):
        raw = raw[:-1]
    if not raw or b"\n" in raw or b"\r" in raw:
        raise Refused("the sops OIDC client secret file is empty or multiline")
    try:
        return raw.decode("utf-8")
    except UnicodeDecodeError:
        raise Refused("the sops OIDC client secret is not UTF-8") from None


def merged_list(current, required, label):
    if current is None:
        current = []
    if not isinstance(current, list) or not all(isinstance(item, str) for item in current):
        raise Refused(label + " is not a list of strings")
    result = list(current)
    for item in required:
        if item not in result:
            result.append(item)
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base-url", required=True)
    parser.add_argument("--credentials-file", required=True)
    parser.add_argument("--oidc-secret-file", required=True)
    args = parser.parse_args()

    try:
        name, password = read_credentials(args.credentials_file)
        client_secret = read_oidc_secret(args.oidc_secret_file)
        client = PolyfinClient(args.base_url)

        _, status = client.call("GET", "/admin/api/status")
        if not isinstance(status, dict) or status.get("database") != "ready":
            raise Refused("Polyfin's embedded database is not ready")
        if status.get("setupRequired"):
            raise Refused(
                "first-run administrator setup is required; use the browser runbook "
                "instead of creating an account here"
            )

        try:
            _, session = client.call(
                "POST", "/admin/api/session", {"name": name, "password": password}
            )
        except ApiError as error:
            if error.status in (401, 403):
                raise Refused(
                    "password sign-in was refused; do not reset or disable "
                    "providerOnly automatically"
                ) from None
            raise
        if isinstance(session, dict) and session.get("twoStep"):
            raise Refused(
                "the administrator requires two-step sign-in; complete that "
                "interactively before applying provider settings"
            )

        _, current = client.call("GET", "/admin/api/settings")
        if not isinstance(current, dict):
            raise Refused("Polyfin returned invalid settings")

        desired = {
            "publicAddress": PUBLIC_ADDRESS,
            "providerIssuer": ISSUER,
            "providerName": "Kanidm",
            "providerClientId": "polyfin",
            "providerAllowHttp": False,
            "providerUserClaim": "preferred_username",
            # Colin's client is scoped to admins only. The reference host's
            # universal-creation mode needs a separate polyfin_users group.
            "providerCreateAccounts": False,
            "providerAdminClaim": "groups",
            "providerAdminValue": ADMIN_GROUP,
        }
        for key in (
            "publicAddress",
            "providerIssuer",
            "providerName",
            "providerClientId",
            "providerUserClaim",
            "providerAdminClaim",
            "providerAdminValue",
        ):
            existing = current.get(key) or ""
            if existing and existing != desired[key]:
                raise Refused(
                    "existing " + key + " differs; refusing to replace it without review"
                )
        if current.get("providerAllowHttp"):
            raise Refused("providerAllowHttp is already enabled; refusing to change it")
        if current.get("providerCreateAccounts"):
            raise Refused(
                "providerCreateAccounts is already enabled; review the Kanidm "
                "authorization group before changing it"
            )

        # Polyfin's updateSettings copies these four non-pointer fields
        # directly from the request. Preserve the values returned by GET
        # instead of accidentally clearing them with an omitted/empty payload.
        updates = {}
        for key, expected_type in (
            ("serverName", str),
            ("quickConnectEnabled", bool),
            ("legacyAuthorization", bool),
            ("language", str),
        ):
            value = current.get(key)
            if not isinstance(value, expected_type) or (
                expected_type is str and not value
            ):
                raise Refused(
                    "Polyfin settings response has an invalid or missing " + key
                )
            updates[key] = value
        updates.update(desired)
        updates["providerClientSecret"] = client_secret
        updates["serverNames"] = merged_list(
            current.get("serverNames"), [PUBLIC_HOST], "serverNames"
        )
        updates["knownProxies"] = merged_list(
            current.get("knownProxies"), REQUIRED_PROXIES, "knownProxies"
        )
        # providerRedirectUri is read-only and is deliberately not sent.
        client.call("PUT", "/admin/api/settings", updates)

        _, verified = client.call("GET", "/admin/api/settings")
        if not isinstance(verified, dict):
            raise Refused("could not verify the saved Polyfin settings")
        for key, expected in desired.items():
            if verified.get(key) != expected:
                raise Refused("verification failed for non-secret setting " + key)
        if not verified.get("providerClientSecretSet"):
            raise Refused("Polyfin did not retain the OIDC client secret")
        if verified.get("providerRedirectUri") != CALLBACK:
            raise Refused("Polyfin's provider callback did not match the Kanidm client")
        if PUBLIC_HOST not in (verified.get("serverNames") or []):
            raise Refused("verification failed for serverNames")
        for item in REQUIRED_PROXIES:
            if item not in (verified.get("knownProxies") or []):
                raise Refused("verification failed for knownProxies")

        print(
            "Polyfin native OIDC settings verified. Account linking and "
            "providerOnly remain interactive first-run steps."
        )
    except Refused as error:
        print("polyfin-oidc: " + str(error), file=sys.stderr)
        return 1
    except ApiError as error:
        print(
            "polyfin-oidc: Polyfin returned HTTP "
            + str(error.status)
            + "; inspect the admin app without logging credentials",
            file=sys.stderr,
        )
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
