#!/usr/bin/env python3
"""Enable Jellyfin API-token authorization without changing account login.

Jellyfin 12 disables legacy authorization by default. Seerr's Jellyfin client
uses X-Emby-Token, so set only EnableLegacyAuthorization in system.xml and
preserve every other server setting. This does not enable local password login.
"""

import os
from pathlib import Path
import sys
import tempfile
import xml.etree.ElementTree as ET


def main():
    if len(sys.argv) not in (3, 4):
        raise SystemExit("usage: jellyfin-legacy-auth.py SYSTEM_XML UID [GID]")
    target = Path(sys.argv[1])
    uid = int(sys.argv[2])
    gid = int(sys.argv[3]) if len(sys.argv) == 4 else 100
    root = ET.parse(target).getroot()
    node = root.find("EnableLegacyAuthorization")
    if node is None:
        node = ET.SubElement(root, "EnableLegacyAuthorization")
    node.text = "true"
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


if __name__ == "__main__":
    main()
