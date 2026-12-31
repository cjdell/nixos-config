#!/usr/bin/env python3
"""Set a *Arr instance to external (nginx-sso) authentication.

The API key remains in the instance's config.xml. This changes only the two
authentication fields and preserves all other local settings.
"""

import os
from pathlib import Path
import sys
import tempfile
import xml.etree.ElementTree as ET


def main():
    if len(sys.argv) != 2:
        raise SystemExit("usage: arr-config.py CONFIG_XML")
    target = Path(sys.argv[1])
    root = ET.parse(target).getroot()
    for tag, value in (("AuthenticationMethod", "External"), ("AuthenticationRequired", "Enabled")):
        node = root.find(tag)
        if node is None:
            node = ET.SubElement(root, tag)
        node.text = value
    ET.indent(root, space="  ")
    stat = target.stat()
    fd, temporary = tempfile.mkstemp(prefix=target.name + ".", dir=target.parent)
    try:
        with os.fdopen(fd, "wb") as stream:
            ET.ElementTree(root).write(stream, encoding="utf-8", xml_declaration=True)
        os.chmod(temporary, stat.st_mode & 0o777)
        os.chown(temporary, stat.st_uid, stat.st_gid)
        os.replace(temporary, target)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


if __name__ == "__main__":
    main()
