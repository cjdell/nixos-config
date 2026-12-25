#!/usr/bin/env python3
"""Reconcile Colin's non-native application backend credentials.

The plaintext passwords are read only from sops-rendered files. The resulting
PBKDF2/bcrypt verifiers are written to the applications' existing config files;
neither password nor verifier is interpolated into Nix configuration or a store
artifact. The nginx Basic values are rendered separately by sops.templates.

Usage:
  backend-auth-reconcile.py qbittorrent CONFIG SECRET_FILE UID GID
  backend-auth-reconcile.py adguard CONFIG SECRET_FILE UID GID MKPASSWD
"""

import argparse
import base64
import hashlib
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tempfile


class Refused(Exception):
    pass


def read_secret(path):
    try:
        raw = path.read_bytes()
    except OSError as error:
        raise Refused(f"cannot read {path}") from error
    if raw.endswith(b"\n"):
        raw = raw[:-1]
    if raw.endswith(b"\r"):
        raw = raw[:-1]
    if not raw or b"\n" in raw or b"\r" in raw:
        raise Refused(f"{path} is empty or multiline")
    try:
        return raw.decode("utf-8")
    except UnicodeDecodeError as error:
        raise Refused(f"{path} is not UTF-8") from error


def atomic_write(path, content, uid, gid):
    """Replace a regular config file without following a pre-existing symlink."""
    if path.is_symlink():
        raise Refused(f"refusing to replace symlink {path}")
    try:
        current = path.stat()
    except OSError as error:
        raise Refused(f"cannot stat {path}") from error
    if not stat.S_ISREG(current.st_mode):
        raise Refused(f"{path} is not a regular file")
    fd, temporary = tempfile.mkstemp(prefix=path.name + ".", dir=path.parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as stream:
            stream.write(content)
            stream.flush()
            os.fsync(stream.fileno())
            os.fchmod(stream.fileno(), stat.S_IMODE(current.st_mode))
        os.chown(temporary, uid, gid)
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def qbittorrent(config, secret, uid, gid):
    password = read_secret(secret)
    salt = os.urandom(16)
    derived = hashlib.pbkdf2_hmac(
        "sha512", password.encode("utf-8"), salt, 100000, dklen=64
    )
    verifier = (
        "@ByteArray("
        + base64.b64encode(salt).decode("ascii")
        + ":"
        + base64.b64encode(derived).decode("ascii")
        + ")"
    )
    updates = {
        "Password_PBKDF2": f'"{verifier}"',
        # Never use the subnet or loopback authentication bypass. nginx-sso is
        # the only external entry point and injects the Basic credential below.
        "AuthSubnetWhitelistEnabled": "false",
        "LocalHostAuth": "false",
        "ReverseProxySupportEnabled": "true",
        # Keep browser CSRF and Host-header defenses enabled. The proxy passes
        # the public X-Forwarded-Host, so Origin/Referer checks still see the
        # same public origin while the backend Host remains the loopback peer.
        "CSRFProtection": "true",
        "ClickjackingProtection": "true",
        "HostHeaderValidation": "true",
        "SecureCookie": "true",
        "ServerDomains": (
            "127.0.0.1;bittorrent.electronerds.com;"
            "bittorrent.www.electronerds.com"
        ),
        # qBittorrent parses this list with semicolons, not commas. The
        # published Port is reached through one of these exact local proxies.
        # Do not restore the previous broad 10/8 trust.
        "TrustedReverseProxiesList": "127.0.0.1/32;10.88.0.1/32",
    }
    try:
        lines = config.read_text(encoding="utf-8").splitlines(keepends=True)
    except OSError as error:
        raise Refused(f"cannot read {config}") from error

    section = None
    found = {key: 0 for key in updates}
    webui_header = None
    for index, line in enumerate(lines):
        heading = re.match(r"^\s*\[([^]]+)\]\s*(?:\r?\n)?$", line)
        if heading:
            section = heading.group(1)
            if section == "WebUI" and webui_header is None:
                webui_header = index
            continue
        if section != "WebUI":
            continue
        match = re.match(
            r"^\s*(?:WebUI\\)?([A-Za-z_][A-Za-z0-9_]*)\s*=", line
        )
        if match and match.group(1) in updates:
            key = match.group(1)
            found[key] += 1
            ending = "\r\n" if line.endswith("\r\n") else "\n" if line.endswith("\n") else ""
            indent = re.match(r"^\s*", line).group(0)
            lines[index] = f"{indent}{key}={updates[key]}{ending}"
    if any(count != 1 for count in found.values()):
        # Missing settings are inserted once, immediately after [WebUI]. An
        # existing duplicate is ambiguous and must be reviewed rather than
        # silently rewriting the application's authentication state.
        if any(count > 1 for count in found.values()):
            raise Refused("qBittorrent has duplicate managed WebUI settings")
        if webui_header is None:
            raise Refused("qBittorrent has no [WebUI] section")
        missing = [key for key, count in found.items() if count == 0]
        addition = [
            f"{key}={updates[key]}\n" for key in missing
        ]
        lines[webui_header + 1 : webui_header + 1] = addition
    atomic_write(config, "".join(lines), uid, gid)


def adguard(config, secret, uid, gid, mkpasswd):
    password = read_secret(secret)
    try:
        result = subprocess.run(
            [
                str(mkpasswd),
                "--method=bcrypt",
                "--rounds=10",
                "--password-fd=0",
            ],
            input=password,
            text=True,
            capture_output=True,
            check=True,
            timeout=30,
        )
    except (OSError, subprocess.SubprocessError) as error:
        raise Refused("could not generate the AdGuard bcrypt verifier") from error
    verifier = result.stdout.strip()
    if not re.fullmatch(r"\$2[aby]\$\d\d\$[./A-Za-z0-9]{53}", verifier):
        raise Refused("mkpasswd returned an unexpected bcrypt verifier")

    try:
        lines = config.read_text(encoding="utf-8").splitlines(keepends=True)
    except OSError as error:
        raise Refused(f"cannot read {config}") from error
    in_users = False
    matches = []
    for index, line in enumerate(lines):
        if re.match(r"^users:\s*(?:\r?\n)?$", line):
            in_users = True
            continue
        if in_users and re.match(r"^\S[^:]*:\s*(?:\r?\n)?$", line):
            in_users = False
        if in_users and re.match(r"^\s+password\s*:", line):
            matches.append(index)
    if len(matches) != 1:
        raise Refused("AdGuard config must contain exactly one managed users password")
    index = matches[0]
    ending = "\r\n" if lines[index].endswith("\r\n") else "\n" if lines[index].endswith("\n") else ""
    indent = re.match(r"^\s*", lines[index]).group(0)
    lines[index] = f"{indent}password: {verifier}{ending}"
    atomic_write(config, "".join(lines), uid, gid)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=("qbittorrent", "adguard"))
    parser.add_argument("config", type=Path)
    parser.add_argument("secret", type=Path)
    parser.add_argument("uid", type=int)
    parser.add_argument("gid", type=int)
    parser.add_argument("mkpasswd", type=Path, nargs="?")
    args = parser.parse_args()
    try:
        if args.mode == "qbittorrent":
            qbittorrent(args.config, args.secret, args.uid, args.gid)
        else:
            if args.mkpasswd is None:
                raise Refused("adguard requires the mkpasswd path")
            adguard(
                args.config, args.secret, args.uid, args.gid, args.mkpasswd
            )
    except Refused as error:
        print(f"backend-auth-reconcile: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
