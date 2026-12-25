#!/usr/bin/env python3
"""Reconcile Jellyfin's Nix-managed SSO and branding XML without losing links.

Usage: jellyfin-sso-reconcile.py DESIRED_SSO DESIRED_BRANDING TARGET_SSO TARGET_BRANDING UID [GID]

Only elements present in the desired XML are managed. In particular, the
desired files deliberately omit CanonicalLinks, NewPath, Migration and the
branding splashscreen fields: those belong to Jellyfin/the plugin or to an
administrator and must survive every container start. Other providers and
unknown future elements are retained as well. No secret is read or written by
this helper; the provider configuration names a file instead.
"""

import copy
import os
from pathlib import Path
import sys
import tempfile
import xml.etree.ElementTree as ET

XSI = "http://www.w3.org/2001/XMLSchema-instance"
XSD = "http://www.w3.org/2001/XMLSchema"
ET.register_namespace("xsi", XSI)
ET.register_namespace("xsd", XSD)

GID = 100  # users; matches the existing Jellyfin container files


def provider_name(item):
    key = item.find("key/string")
    return key.text if key is not None else None


def provider_items(root):
    configs = root.find("OidConfigs")
    if configs is None:
        return []
    return configs.findall("item")


def merge_child(existing, wanted):
    current = next((node for node in existing if node.tag == wanted.tag), None)
    replacement = copy.deepcopy(wanted)
    if current is None:
        existing.append(replacement)
        return
    index = list(existing).index(current)
    existing.remove(current)
    existing.insert(index, replacement)


def merge_children(existing, desired):
    """Replace only the children explicitly present in the desired XML."""
    for wanted in list(desired):
        merge_child(existing, wanted)


def reconcile_plugin(desired, existing):
    desired_items = provider_items(desired)
    if len(desired_items) != 1:
        raise ValueError("the desired SSO configuration must contain one provider")
    wanted_item = desired_items[0]
    name = provider_name(wanted_item)
    if not name:
        raise ValueError("the desired SSO provider has no name")

    existing_configs = existing.find("OidConfigs")
    if existing_configs is None:
        existing_configs = ET.SubElement(existing, "OidConfigs")
    matches = [
        item
        for item in existing_configs.findall("item")
        if provider_name(item) == name
    ]
    if len(matches) > 1:
        raise ValueError(f"provider {name!r} occurs more than once")
    if not matches:
        existing_configs.append(copy.deepcopy(wanted_item))
    else:
        current_item = matches[0]
        wanted_value = wanted_item.find("value/PluginConfiguration")
        current_value = current_item.find("value/PluginConfiguration")
        if wanted_value is None or current_value is None:
            raise ValueError(f"provider {name!r} has no PluginConfiguration value")
        merge_children(current_value, wanted_value)

    # Plugin-wide settings are managed; unrelated providers and future unknown
    # elements remain untouched.
    for tag in ("EnforceSsoOnly", "SsoOnlyExemptUsernames"):
        wanted = desired.find(tag)
        if wanted is not None:
            merge_child(existing, wanted)


def reconcile_branding(desired, existing):
    merge_children(existing, desired)


def write_xml(root, target, uid, gid):
    if target.is_symlink():
        raise ValueError(f"refusing to reconcile symlink {target}")
    target.parent.mkdir(parents=True, exist_ok=True)
    ET.indent(root, space="  ")
    fd, temporary = tempfile.mkstemp(prefix=target.name + ".", dir=target.parent)
    try:
        with os.fdopen(fd, "wb") as stream:
            ET.ElementTree(root).write(stream, encoding="utf-8", xml_declaration=True)
        os.chmod(temporary, 0o644)
        os.chown(temporary, uid, gid)
        os.replace(temporary, target)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def reconcile(desired_path, target_path, uid, gid, kind):
    desired = ET.parse(desired_path).getroot()
    if not target_path.exists():
        write_xml(desired, target_path, uid, gid)
        return
    if target_path.is_symlink():
        raise ValueError(f"refusing to reconcile symlink {target_path}")
    existing = ET.parse(target_path).getroot()
    before = ET.tostring(existing, encoding="utf-8")
    if kind == "plugin":
        reconcile_plugin(desired, existing)
    else:
        reconcile_branding(desired, existing)
    if ET.tostring(existing, encoding="utf-8") != before:
        write_xml(existing, target_path, uid, gid)


def main():
    if len(sys.argv) not in (6, 7):
        raise SystemExit(__doc__)
    desired_sso, desired_branding, target_sso, target_branding, uid = sys.argv[1:6]
    uid = int(uid)
    gid = int(sys.argv[6]) if len(sys.argv) == 7 else GID
    reconcile(Path(desired_sso), Path(target_sso), uid, gid, "plugin")
    reconcile(Path(desired_branding), Path(target_branding), uid, gid, "branding")


if __name__ == "__main__":
    main()
