#!/usr/bin/env python3
"""Reconcile Colin's Home Assistant Kanidm OIDC component and runtime secret.

Usage: homeassistant-oidc.py ARCHIVE RELEASE_ARCHIVE CONFIG_DIR SECRET_FILE UID GID

ARCHIVE is the pinned hass-oidc-auth v1.4.0 source tarball; RELEASE_ARCHIVE is
the matching release ZIP, which contains the built static/style.css omitted
from the source tarball. SECRET_FILE is a sops-rendered path, not a value. The
helper never logs the secret and never
places it in an environment variable or a Nix store file. It preserves the
existing HA configuration and integrations, changing only the managed OIDC
include, the managed component directory, and the marked secret entry.
"""

import argparse
import json
import os
from pathlib import Path
import re
import shutil
import tarfile
import tempfile
import zipfile

ARCHIVE_PREFIX = "hass-oidc-auth-1.4.0/custom_components/auth_oidc/"
COMPONENT_VERSION = "1.4.0"
CONFIG_BEGIN = "# BEGIN colin-homeassistant-oidc"
CONFIG_END = "# END colin-homeassistant-oidc"
SECRET_BEGIN = "# BEGIN colin-homeassistant-oidc-secret"
SECRET_END = "# END colin-homeassistant-oidc-secret"
SECRET_KEY = "home_assistant_oidc_client_secret"

# The reference component otherwise retains HA's local username/password and
# trusted-networks providers. Colin requires an OIDC-only runtime registry.
# Remove every non-OIDC provider while retaining AuthStore credentials so
# automatic_user_linking can reuse the existing built-in admin user.
PROVIDER_PATCH_OLD = """    providers.update(existing_auth_providers)

    _LOGGER.debug("Final auth providers: %s", list(providers.values()))
"""
PROVIDER_PATCH_NEW = """    providers.update(existing_auth_providers)

    # Colin requires Kanidm-only authentication. Keep only the OIDC provider;
    # in particular, do not leave trusted_networks as a login bypass. AuthStore
    # credentials remain available for automatic_user_linking.
    for key, existing_provider in list(providers.items()):
        if existing_provider.type != "auth_oidc":
            del providers[key]

    _LOGGER.debug("Final auth providers: %s", list(providers.values()))
"""

OIDC_YAML = """client_id: "home-assistant"
client_secret: !secret home_assistant_oidc_client_secret
discovery_url: "https://kanidm.electronerds.com/oauth2/openid/home-assistant/.well-known/openid-configuration"
id_token_signing_alg: "ES256"
claims:
  display_name: "preferred_username"
  username: "preferred_username"
  groups: "groups"
roles:
  admin: "admins@kanidm.electronerds.com"
features:
  automatic_user_linking: true
  require_existing_user: false
  include_groups_scope: true
  default_redirect: true
  force_https: true
"""


def atomic_write(path, content, uid, gid, mode):
    """Atomically replace a file without following a pre-existing symlink."""
    if path.is_symlink():
        raise ValueError(f"refusing to replace symlink {path}")
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, temporary = tempfile.mkstemp(prefix=path.name + ".", dir=path.parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as stream:
            stream.write(content)
            stream.flush()
            os.fsync(stream.fileno())
            os.fchmod(stream.fileno(), mode)
        os.chown(temporary, uid, gid)
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def chown_tree(path, uid, gid):
    """Set ownership on a managed directory without following symlinks."""
    for root, directories, files in os.walk(path):
        for name in directories + files:
            os.chown(os.path.join(root, name), uid, gid, follow_symlinks=False)
    os.chown(path, uid, gid, follow_symlinks=False)


def extract_component(archive, staging):
    """Extract only auth_oidc from the pinned archive into a fresh directory."""
    staging.mkdir(parents=True)
    with tarfile.open(archive, "r:gz") as bundle:
        for member in bundle:
            if not member.name.startswith(ARCHIVE_PREFIX):
                continue
            relative = member.name[len(ARCHIVE_PREFIX) :]
            if not relative:
                continue
            relative_path = Path(relative)
            if relative_path.is_absolute() or ".." in relative_path.parts:
                raise ValueError("unsafe path in OIDC source archive")
            destination = staging / relative_path
            if member.isdir():
                destination.mkdir(parents=True, exist_ok=True)
                continue
            if not member.isfile():
                raise ValueError("non-regular file in OIDC source archive")
            destination.parent.mkdir(parents=True, exist_ok=True)
            source = bundle.extractfile(member)
            if source is None:
                raise ValueError("unreadable file in OIDC source archive")
            with source, open(destination, "wb") as output:
                shutil.copyfileobj(source, output)
            os.chmod(destination, member.mode & 0o777)

    manifest = json.loads((staging / "manifest.json").read_text(encoding="utf-8"))
    if manifest.get("version") != COMPONENT_VERSION:
        raise ValueError("OIDC archive is not the pinned v1.4.0 component")


def extract_built_static(archive, staging):
    """Copy the release-built stylesheet into the source extraction."""
    target = staging / "static/style.css"
    with zipfile.ZipFile(archive) as bundle:
        try:
            member = bundle.getinfo("static/style.css")
        except KeyError:
            raise ValueError("release archive does not contain static/style.css") from None
        target.parent.mkdir(parents=True, exist_ok=True)
        with bundle.open(member) as source, open(target, "wb") as output:
            shutil.copyfileobj(source, output)
    os.chmod(target, 0o644)


def apply_provider_patch(staging):
    """Apply the narrow local-provider removal patch, or recognize it already applied."""
    init_path = staging / "__init__.py"
    source = init_path.read_text(encoding="utf-8")
    if PROVIDER_PATCH_NEW in source:
        return
    if PROVIDER_PATCH_OLD not in source:
        raise ValueError("OIDC component provider registration does not match v1.4.0")
    init_path.write_text(source.replace(PROVIDER_PATCH_OLD, PROVIDER_PATCH_NEW, 1), encoding="utf-8")


def install_component(archive, release_archive, config_dir, uid, gid):
    """Install a complete staged component, retaining the old one until success."""
    custom_components = config_dir / "custom_components"
    custom_components.mkdir(parents=True, exist_ok=True)
    target = custom_components / "auth_oidc"
    staging = custom_components / ".auth_oidc.new"
    backup = custom_components / ".auth_oidc.backup"
    if staging.is_symlink() or backup.is_symlink():
        raise ValueError("refusing to replace a symlinked OIDC staging path")
    if staging.exists():
        shutil.rmtree(staging)
    if backup.exists():
        raise ValueError("an earlier OIDC backup needs manual inspection")
    try:
        extract_component(archive, staging)
        extract_built_static(release_archive, staging)
        apply_provider_patch(staging)
        chown_tree(staging, uid, gid)
        if target.exists() or target.is_symlink():
            if target.is_symlink() or not target.is_dir():
                raise ValueError("refusing to replace a non-directory OIDC target")
            os.replace(target, backup)
        try:
            os.replace(staging, target)
        except Exception:
            if backup.exists() and not target.exists():
                os.replace(backup, target)
            raise
        if backup.exists():
            shutil.rmtree(backup)
    finally:
        if staging.exists():
            shutil.rmtree(staging)


def reconcile_configuration(config_dir, uid, gid):
    """Add one managed include without rewriting any existing HA YAML."""
    config_path = config_dir / "configuration.yaml"
    include_path = config_dir / "auth_oidc.yaml"
    atomic_write(include_path, OIDC_YAML, uid, gid, 0o644)

    existing = config_path.read_text(encoding="utf-8") if config_path.exists() else ""
    managed = f"{CONFIG_BEGIN}\nauth_oidc: !include auth_oidc.yaml\n{CONFIG_END}\n"
    if re.search(r"(?m)^auth_oidc\s*:", existing) and managed not in existing:
        raise ValueError("configuration.yaml already has an unmanaged auth_oidc key")
    if managed not in existing:
        existing = existing.rstrip() + "\n\n" + managed
        if config_path.exists():
            stat = config_path.stat()
            atomic_write(config_path, existing, stat.st_uid, stat.st_gid, stat.st_mode & 0o777)
        else:
            atomic_write(config_path, existing, uid, gid, 0o644)


def reconcile_secret(secret_file, config_dir, uid, gid):
    """Write only the marked sops-backed secret entry; never print its value."""
    # Remove only the sops file's line ending; preserve any meaningful spaces
    # in the client secret itself.
    secret = secret_file.read_text(encoding="utf-8").rstrip("\r\n")
    if not secret:
        raise ValueError("the sops OIDC client secret file is empty")
    secrets_path = config_dir / "secrets.yaml"
    existing = secrets_path.read_text(encoding="utf-8") if secrets_path.exists() else ""
    encoded = json.dumps(secret, ensure_ascii=True)
    block = f"{SECRET_BEGIN}\n{SECRET_KEY}: {encoded}\n{SECRET_END}\n"
    pattern = re.compile(
        re.escape(SECRET_BEGIN) + r"\n.*?" + re.escape(SECRET_END) + r"\n?",
        re.DOTALL,
    )
    outside = pattern.sub("", existing)
    if re.search(rf"(?m)^{re.escape(SECRET_KEY)}\s*:", outside):
        raise ValueError("secrets.yaml has an unmanaged OIDC client secret key")
    if pattern.search(existing):
        # Use a callable replacement so JSON/YAML backslash escapes in the
        # encoded secret are not interpreted by re.sub.
        existing = pattern.sub(lambda _match: block, existing, count=1)
    else:
        existing = existing.rstrip() + "\n\n" + block
    atomic_write(secrets_path, existing, uid, gid, 0o600)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("release_archive", type=Path)
    parser.add_argument("config_dir", type=Path)
    parser.add_argument("secret_file", type=Path)
    parser.add_argument("uid", type=int)
    parser.add_argument("gid", type=int)
    args = parser.parse_args()

    args.config_dir.mkdir(parents=True, exist_ok=True)
    install_component(
        args.archive, args.release_archive, args.config_dir, args.uid, args.gid
    )
    reconcile_configuration(args.config_dir, args.uid, args.gid)
    reconcile_secret(args.secret_file, args.config_dir, args.uid, args.gid)


if __name__ == "__main__":
    main()
